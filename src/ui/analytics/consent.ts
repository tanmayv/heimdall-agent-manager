// Product analytics consent (REQ-TEL): PostHog is opt-in, off by default, and only the
// Settings → Telemetry page changes it. docs/analytics.md.
//
// - Per user: a Hub flag in the per-user flag store (`/api/v1/me/experiments/product_analytics`;
//   absent = off). It is not one of the Experimental panel's flags.
// - Desktop, per install and per user: Electron also needs this install's own local flag for
//   the signed-in user, so opting in on the web (or on another machine, or as another user of
//   this install) never makes a desktop install send, and a desktop app connected to a
//   self-hosted Hub sends nothing until that user opted in on that install. The gate clears
//   the flag whenever it sees the user's Hub flag loaded and off, so turning analytics off on
//   the web and on again later does not resume this install either.
//
// Until the user flag has loaded (and before sign-in) consent is off: nothing is fetched,
// initialised or stored.

import type { ExperimentFlag } from '../api/endpoints/settings';
import type { AnalyticsPlatform } from './analytics';

export const PRODUCT_ANALYTICS_FLAG_KEY = 'product_analytics';
// Deliberately NOT an app-owned prefix (utils/clientPersistence.ts): each user's choice for
// this install survives sign-out and account switches.
export const INSTALL_CONSENT_PREFIX = 'ninjy-analytics.consent.install.';

export function installConsentKey(userId: string): string {
  return `${INSTALL_CONSENT_PREFIX}${userId}`;
}

interface StorageLike {
  getItem(key: string): string | null;
  setItem(key: string, value: string): void;
  removeItem(key: string): void;
}

/** The user's Hub flag: true only for a loaded, well-formed `enabled: true` entry. */
export function userAnalyticsFlag(flags: readonly ExperimentFlag[] | undefined): boolean {
  if (!Array.isArray(flags)) return false;
  const matches = flags.filter((flag) => flag != null && flag.key === PRODUCT_ANALYTICS_FLAG_KEY);
  return matches.length === 1 && matches[0].enabled === true;
}

export function readInstallConsent(storage: StorageLike | null | undefined, userId: string): boolean {
  if (!userId) return false;
  try { return storage?.getItem(installConsentKey(userId)) === '1'; } catch { return false; }
}

export function writeInstallConsent(storage: StorageLike | null | undefined, userId: string, enabled: boolean): void {
  if (!userId) return;
  try {
    if (enabled) storage?.setItem(installConsentKey(userId), '1');
    else storage?.removeItem(installConsentKey(userId));
  } catch { /* storage unavailable: the install stays opted out */ }
}

/** Analytics may run only with a signed-in user who opted in (and, on desktop, this install too). */
export function analyticsConsented(input: { userId: string; userFlag: boolean; platform: AnalyticsPlatform; installFlag: boolean }): boolean {
  if (!input.userId || !input.userFlag) return false;
  return input.platform !== 'electron' || input.installFlag;
}

// posthog-js stores its device/distinct ids and consent under `ph_…` / `__ph_…` keys and
// `ph_…` cookies (persistence `localStorage+cookie`, the default). Removing the consent key
// (`__ph_opt_in_out_<token>`) cannot resume capture: the client is initialised with
// `opt_out_capturing_by_default` (analytics.ts posthogInitOptions), so a missing consent
// record reads as opted out, and only Analytics.init opts it in.
function isPosthogKey(key: string): boolean {
  return key.startsWith('ph_') || key.startsWith('__ph_') || key.includes('_posthog');
}

interface DocumentLike { cookie: string }

/** Removes every PostHog key from local/session storage and expires PostHog cookies. */
export function clearPosthogStorage(target: {
  localStorage?: (StorageLike & { length: number; key(i: number): string | null }) | null;
  sessionStorage?: (StorageLike & { length: number; key(i: number): string | null }) | null;
  document?: DocumentLike | null;
  hostname?: string;
} = defaultTargets()): void {
  for (const storage of [target.localStorage, target.sessionStorage]) {
    if (!storage) continue;
    try {
      const keys: string[] = [];
      for (let i = 0; i < storage.length; i += 1) {
        const key = storage.key(i);
        if (key && isPosthogKey(key)) keys.push(key);
      }
      for (const key of keys) storage.removeItem(key);
    } catch { /* storage unavailable */ }
  }
  const doc = target.document;
  if (!doc) return;
  try {
    const names = doc.cookie.split(';').map((part) => part.split('=')[0].trim()).filter((name) => name && isPosthogKey(name));
    const host = target.hostname || '';
    // posthog-js sets cross-subdomain cookies on the registrable domain; expire on both.
    const domains = ['', ...(host.includes('.') ? [`; domain=.${host.split('.').slice(-2).join('.')}`] : [])];
    for (const name of names) {
      for (const domain of domains) doc.cookie = `${name}=; expires=Thu, 01 Jan 1970 00:00:00 GMT; path=/${domain}`;
    }
  } catch { /* cookies unavailable */ }
}

function defaultTargets() {
  if (typeof window === 'undefined') return {};
  const safe = <T,>(read: () => T): T | null => { try { return read(); } catch { return null; } };
  return {
    localStorage: safe(() => window.localStorage),
    sessionStorage: safe(() => window.sessionStorage),
    document: typeof document === 'undefined' ? null : document,
    hostname: safe(() => window.location.hostname) || '',
  };
}
