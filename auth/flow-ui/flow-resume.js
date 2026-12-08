/*
 * Decides where the page goes when the flow ends on `xak-flow-redirect`, and which `next` the
 * page hands Authentik.
 *
 * Why (add-account): when user B signs in over user A's Authentik session, Django's login()
 * flushes the session, so the flow's saved `next` is lost and the flow ends on the root
 * redirect, which lands the user on Authentik's own /if/user/. We still have the original
 * query in our own URL, so resume the OIDC authorize request from there — without
 * `prompt=login`, which would demand a second login.
 *
 * Why (landing): a sign-in that no app started (no `next`) must end on the Ninjy home page,
 * not on /if/user/. Authentik picks that final page itself, from the `next` it saved in the
 * session when the page first called the executor, and it does so in flows this page never
 * sees: a GitHub/Google sign-in ends in the stock /if/flow/default-source-authentication/,
 * whose default is "authentik_core:if-user" (core/sources/flow_manager.py `_prepare_flow`);
 * a password login ends on "authentik_core:root-redirect" -> /if/user/. So when the page has
 * no `next`, it gives Authentik LANDING_NEXT, a path on this origin that bounces to
 * LANDING_URL. It must be relative: the executor refuses an absolute `next` at the end of a
 * flow ("Invalid next URL").
 *
 * Pure so it is node-testable (flow-resume.test.mjs) and so the open-redirect rules live in
 * one place.
 */

/** Where a sign-in no app started ends. A constant: never derived from any input. */
export const LANDING_URL = 'https://www.ninjy.ai/';
/** The `next` this page gives Authentik when it has none. Loading it bounces to LANDING_URL. */
export const LANDING_NEXT = '/heimdall-login/?landing=1';

const AUTHORIZE_PREFIX = '/application/o/authorize/';

function isRootRedirect(to, origin) {
  if (to === undefined || to === null || to === '' || to === '/' || to === '/if/user/') return true;
  let u;
  try { u = new URL(String(to), origin); } catch { return false; }
  return u.origin === origin && (u.pathname === '/' || u.pathname === '/if/user/') && !u.search;
}

/** Return a safe relative authorize URL (prompt=login removed), or null if `next` is not one. */
export function resumeAuthorizeUrl(next, origin) {
  if (typeof next !== 'string' || !next.startsWith(AUTHORIZE_PREFIX)) return null;
  // Control characters and backslashes are stripped or reinterpreted by browsers.
  if (/[\\\u0000-\u001f\u007f]/.test(next)) return null;
  let u;
  try { u = new URL(next, origin); } catch { return null; }
  if (u.origin !== origin || !u.pathname.startsWith(AUTHORIZE_PREFIX)) return null;
  // Drop only the `login` token: consent / select_account are still wanted.
  const rest = (u.searchParams.get('prompt') || '').split(/\s+/).filter((p) => p && p !== 'login');
  if (rest.length) u.searchParams.set('prompt', rest.join(' ')); else u.searchParams.delete('prompt');
  return u.pathname + u.search;
}

function isLandingRedirect(to, origin) {
  if (typeof to !== 'string' || /[\\\u0000-\u001f\u007f]/.test(to)) return false;
  let u;
  try { u = new URL(to, origin); } catch { return false; }
  return u.origin === origin && u.pathname === '/heimdall-login/' && u.searchParams.has('landing');
}

/**
 * The query string for the flow executor: the page's own query minus its `flow` marker, which
 * Authentik needs verbatim (`next` for forward-auth and OIDC, `itoken` for invites), plus
 * LANDING_NEXT when there is no `next`.
 * @param {string} search  location.search of the login page
 */
export function executorQuery(search) {
  const q = new URLSearchParams(search);
  q.delete('flow');
  if (!q.get('next')) q.set('next', LANDING_NEXT);
  return q.toString();
}

/** True when this page load is the LANDING_NEXT bounce rather than a sign-in. */
export function isLandingVisit(search) {
  return new URLSearchParams(search).has('landing');
}

/**
 * @param {string|undefined} to        challenge.to from xak-flow-redirect
 * @param {string} search              location.search of the login page
 * @param {string} origin              location.origin
 * @returns {string} URL to navigate to
 */
export function flowRedirectTarget(to, search, origin) {
  if (isLandingRedirect(to, origin)) return LANDING_URL;
  const fallback = to || '/';
  if (!isRootRedirect(to, origin)) return fallback;
  const next = new URLSearchParams(search).get('next');
  const resumed = resumeAuthorizeUrl(next, origin);
  if (resumed) return resumed;
  // An app's own `next` (e.g. /if/admin/, /if/user/) is honoured as before; only a sign-in
  // no app started trades the root redirect for the landing page.
  return next ? fallback : LANDING_URL;
}
