/*
 * Source buttons (GitHub / Google) and prompt-field decisions for the flow UI.
 *
 * Why a separate file: what a button may navigate to, and which prompt fields this page can
 * render instead of handing over to the stock UI, are the lockout- and redirect-sensitive
 * rules. Kept pure so they are node-testable (flow-sources.test.mjs).
 *
 * Shapes (Authentik 2025.12.4):
 *   identification challenge `sources`: [{ name, icon_url, promoted, challenge }], where an
 *     OAuth source's challenge is { component: 'xak-flow-redirect', to: '/source/oauth/login/<slug>/' }
 *     (sources/oauth/types/registry.py `login_challenge`). Other source types (Plex, ...)
 *     carry their own components; those are left to the stock UI.
 *   prompt field `choices` for radio-button-group / dropdown: [{ value, label }] or null
 *     (stages/prompt/stage.py `clean_choices`).
 */

const SOURCE_LOGIN = /^\/source\/oauth\/login\/([a-z0-9_-]+)\/$/i;

/** Brands we draw our own mark for, matched on the OAuth source slug. */
export const BRANDS = ['github', 'google'];

/**
 * `to` as a relative URL (path + query) when it is a root-relative path or an absolute URL on
 * `origin`, else null. Rejects anything that leaves the origin: foreign URLs, protocol-relative
 * `//host`, backslash tricks that browsers normalise to `//`, control characters, other schemes.
 */
export function sameOriginPath(to, origin) {
  if (typeof to !== 'string') return null;
  if (!(to.startsWith('/') || to.startsWith(`${origin}/`)) || to.startsWith('//')) return null;
  if (/[\\\u0000-\u001f\u007f]/.test(to)) return null;
  let u;
  try { u = new URL(to, origin); } catch { return null; }
  if (u.origin !== origin) return null;
  return u.pathname + u.search;
}

/**
 * Turn challenge.sources into buttons this page can drive.
 * @returns {{ buttons: {name: string, href: string, brand: string|null}[], unsupported: number }}
 *   `unsupported` counts sources we cannot drive here; the caller offers the stock page for them.
 */
export function sourceButtons(sources, origin) {
  const buttons = [];
  let unsupported = 0;
  for (const s of Array.isArray(sources) ? sources : []) {
    const ch = s && s.challenge;
    const href = ch && ch.component === 'xak-flow-redirect' ? sameOriginPath(ch.to, origin) : null;
    if (!href || typeof s.name !== 'string' || !s.name) { unsupported += 1; continue; }
    const slug = (href.split('?')[0].match(SOURCE_LOGIN) || [])[1]?.toLowerCase();
    buttons.push({ name: s.name, href, brand: BRANDS.includes(slug) ? slug : null });
  }
  return { buttons, unsupported };
}

/** Prompt field types the page renders itself. Anything else goes to the stock UI. */
export const RENDERABLE_FIELD_TYPES = new Set([
  'text', 'text_read_only', 'username', 'email', 'password', 'number',
  'checkbox', 'static', 'hidden', 'radio-button-group', 'dropdown',
]);

/** Field types in `fields` this page cannot render (empty when it can render them all). */
export function unrenderableFieldTypes(fields) {
  return [...new Set((fields || []).map((f) => f && f.type).filter((t) => !RENDERABLE_FIELD_TYPES.has(t)))];
}

/** Normalised [{value, label}] for a choice field; tolerates bare strings. */
export function promptChoices(field) {
  return (field && Array.isArray(field.choices) ? field.choices : [])
    .map((c) => (c !== null && typeof c === 'object'
      ? { value: String(c.value ?? ''), label: String(c.label ?? c.value ?? '') }
      : { value: String(c), label: String(c) }));
}

/** The choice selected at first render: initial_value when it is a valid choice, else the first. */
export function initialChoice(field) {
  const choices = promptChoices(field);
  const hit = choices.find((c) => c.value === field.initial_value);
  return hit ? hit.value : (choices[0]?.value ?? '');
}
