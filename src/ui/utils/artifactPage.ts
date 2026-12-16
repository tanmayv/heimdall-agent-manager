import { buildRouteHash, getRoutePathname, getRouteSearch } from './appLocation';
import { artifactPageRoute, artifactVersionFromSearch, type ArtifactRef } from './artifactRef';

const ARTIFACT_PAGE_PREFIX = '/library/artifacts/';

export function artifactIdFromPath(path: string): string {
  const encoded = path.startsWith(ARTIFACT_PAGE_PREFIX) ? path.slice(ARTIFACT_PAGE_PREFIX.length).replace(/\/$/, '') : '';
  try {
    return decodeURIComponent(encoded);
  } catch {
    return '';
  }
}

/**
 * The artifact page's artifact and pinned version (`/library/artifacts/:id?v=N`,
 * REQ-ART-V5). No `v` (or an invalid one) is the latest version.
 */
export function artifactRefFromRoute(path: string, search: string): ArtifactRef | null {
  const artifactId = artifactIdFromPath(path);
  return artifactId ? { artifactId, versionNo: artifactVersionFromSearch(search) } : null;
}

/** A ticket attempt's plan, opened full page like an artifact. */
export type PlanPageRef = { chainId: string; taskId: string; attemptNo: number };
const PLAN_PAGE_PREFIX = '/library/plans/';

export function planRefFromPath(path: string): PlanPageRef | null {
  if (!path.startsWith(PLAN_PAGE_PREFIX)) return null;
  const [chainId, taskId, attempt] = path.slice(PLAN_PAGE_PREFIX.length).replace(/\/$/, '').split('/').map((part) => {
    try { return decodeURIComponent(part); } catch { return ''; }
  });
  const attemptNo = Number(attempt);
  return chainId && taskId && Number.isInteger(attemptNo) && attemptNo >= 0 ? { chainId, taskId, attemptNo } : null;
}

export function openPlanPage(ref: PlanPageRef): void {
  const path = PLAN_PAGE_PREFIX + [ref.chainId, ref.taskId, String(ref.attemptNo)].map(encodeURIComponent).join('/');
  if (getRoutePathname() === path) return;
  updateArtifactLocation('pushState', buildRouteHash(path, ''), { artifactPageBack: true });
}

function updateArtifactLocation(method: 'pushState' | 'replaceState', href: string, state: object | null): void {
  window.history[method](state, '', href);
  // pushState and replaceState don't emit a location event. Feed the same
  // route listener that handles actual browser back and forward traversals.
  window.dispatchEvent(new window.PopStateEvent('popstate', { state }));
}

function isCurrentArtifactPage(ref: ArtifactRef): boolean {
  const current = artifactRefFromRoute(getRoutePathname(), getRouteSearch());
  return current?.artifactId === ref.artifactId && current.versionNo === ref.versionNo;
}

/** Opens the artifact page; `versionNo` pins it to that version (`?v=N`), null = latest. */
export function openArtifactPage(artifactId: string, versionNo: number | null = null): void {
  const ref = { artifactId, versionNo: versionNo ?? null };
  if (!artifactId || isCurrentArtifactPage(ref)) return;
  const { path, search } = artifactPageRoute(ref);
  updateArtifactLocation('pushState', buildRouteHash(path, search), { artifactPageBack: true });
}

/**
 * Switches the open artifact page to another version in place (the version switcher):
 * replaces the history entry so Back still leaves the page, and keeps its back marker.
 */
export function replaceArtifactPageVersion(artifactId: string, versionNo: number | null): void {
  const ref = { artifactId, versionNo };
  if (!artifactId || isCurrentArtifactPage(ref)) return;
  const { path, search } = artifactPageRoute(ref);
  const state = window.history.state?.artifactPageBack === true ? { artifactPageBack: true } : null;
  updateArtifactLocation('replaceState', buildRouteHash(path, search), state);
}

export function closeArtifactPage(): void {
  if (window.history.state?.artifactPageBack === true) {
    window.history.back();
  } else {
    // A pasted or externally opened URL has no known in-app predecessor.
    updateArtifactLocation('replaceState', buildRouteHash('/library', ''), null);
  }
}

export function handleArtifactPageLink(event: MouseEvent): void {
  if (event.defaultPrevented || event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
  const link = event.target instanceof window.Element ? event.target.closest<HTMLAnchorElement>('a[href]') : null;
  if (!link || (link.target && link.target !== '_self') || link.hasAttribute('download')) return;
  const href = link.getAttribute('href');
  if (!href?.startsWith('#')) return;
  const route = href.slice(1);
  const q = route.indexOf('?');
  const ref = artifactRefFromRoute(q >= 0 ? route.slice(0, q) : route, q >= 0 ? route.slice(q) : '');
  if (!ref) return;
  event.preventDefault();
  openArtifactPage(ref.artifactId, ref.versionNo);
}
