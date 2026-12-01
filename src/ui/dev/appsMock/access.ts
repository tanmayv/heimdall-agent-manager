/** Who may open an app, and which page a visitor gets. Pure; tested in tests/ui_apps_mock_test.ts. */
import type { App, Grant, SecretLink, Session, ViewerId, VisitPage } from './types.ts';

export const DIRECTORY: Array<{ id: ViewerId; name: string; email: string }> = [
  { id: 'asha', name: 'Asha', email: 'asha@example.com' },
  { id: 'ben', name: 'Ben', email: 'ben@example.com' },
];

export const VIEWER_LABEL: Record<ViewerId, string> = {
  owner: 'Owner (you)',
  asha: 'Asha',
  ben: 'Ben',
  'signed-out': 'Signed-out visitor',
};

export type LinkState = 'active' | 'expired' | 'revoked';

export function linkState(link: SecretLink, now: number): LinkState {
  if (link.revokedAt !== undefined) return 'revoked';
  if (link.expiresAt !== null && link.expiresAt <= now) return 'expired';
  return 'active';
}

export function grantFor(app: App, viewer: string): Grant | undefined {
  return app.share.grants.find((g) => g.userId === viewer);
}

export type AccessResult =
  | { ok: true; via: 'owner' | 'public' | 'grant' | 'link' }
  | { ok: false; page: 'sign-in' | 'no-access' | 'link-expired' | 'link-revoked' };

/** Access only; says nothing about whether the app is up. */
export function checkAccess(app: App, viewer: string, linkToken: string | undefined, now: number): AccessResult {
  if (viewer === 'owner') return { ok: true, via: 'owner' };
  const denied: AccessResult = { ok: false, page: viewer === 'signed-out' ? 'sign-in' : 'no-access' };
  // Scripts have no page to open, so nothing about them is shared.
  if (app.kind === 'script') return denied;
  const { mode } = app.share;
  if (mode === 'public') return { ok: true, via: 'public' };
  // Named people keep their access while a link is on; private pauses everyone.
  if (mode !== 'private' && grantFor(app, viewer)) return { ok: true, via: 'grant' };
  if (linkToken) {
    const link = app.share.links.find((l) => l.token === linkToken);
    const state = link ? linkState(link, now) : 'revoked';
    if (state === 'expired') return { ok: false, page: 'link-expired' };
    if (state === 'revoked' || mode !== 'link') return { ok: false, page: 'link-revoked' };
    return { ok: true, via: 'link' };
  }
  return denied;
}

/** The app's URL answers: the exposed process is up. */
export function isOpenable(app: App): boolean {
  return (app.status === 'running' || app.status === 'degraded')
    && app.processes.some((p) => p.exposed && p.state === 'running');
}

export function latestSession(app: App, viewer: string): Session | undefined {
  return app.sessions.filter((s) => s.viewer === viewer).pop();
}

/** The page a visitor gets. Access is checked first, so a stranger never learns whether it runs. */
export function resolveVisit(app: App, viewer: ViewerId, linkToken: string | undefined, now: number): VisitPage {
  const access = checkAccess(app, viewer, linkToken, now);
  if (access.ok === false) return access.page;
  if (app.kind === 'script') return 'no-page';
  if (latestSession(app, viewer)?.ended === 'owner') return 'session-ended';
  return isOpenable(app) ? 'opened' : 'stopped';
}

/** Apps granted to this person by name. Public apps are not "shared with me". */
export function sharedWith(apps: App[], viewer: ViewerId): App[] {
  return apps.filter((a) => a.kind === 'app' && a.share.mode !== 'private' && Boolean(grantFor(a, viewer)));
}

export const SHARE_MODE_LABEL: Record<App['share']['mode'], string> = {
  private: 'Private',
  users: 'Specific people',
  link: 'Anyone with the link',
  public: 'Public',
};

export function shareBadge(app: App, now: number): string {
  if (app.kind === 'script') return 'Private';
  const people = app.share.grants.length;
  if (app.share.mode === 'users') return people === 1 ? 'Shared with 1 person' : `Shared with ${people} people`;
  if (app.share.mode === 'link') {
    return app.share.links.some((l) => linkState(l, now) === 'active') ? 'Anyone with the link' : 'Link sharing, no active link';
  }
  return SHARE_MODE_LABEL[app.share.mode];
}

export function isEmail(value: string): boolean {
  return /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(value.trim());
}
