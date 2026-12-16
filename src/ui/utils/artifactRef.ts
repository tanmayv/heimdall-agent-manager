/**
 * Artifact references with an optional pinned version (REQ-ART-V5).
 *
 *   artifact://<id>          the latest version (whatever is current when opened)
 *   artifact://<id>@vN       exactly version N, forever
 *   #/library/artifacts/<id>?v=N   the artifact page, pinned to N
 *
 * Pure (no React / DOM) so link parsing and routing share one rule and tests can
 * import it directly.
 */

export type ArtifactRef = {
  artifactId: string;
  /** The pinned version, or null for "latest". */
  versionNo: number | null;
};

/** Version numbers are positive integers. Bounded so a crafted link cannot overflow. */
export const ARTIFACT_VERSION_MAX = 999_999_999;

/** `@v3` / `@V3` suffix on an artifact URI or bare ID. No leading zeros, at most 9 digits. */
export const ARTIFACT_VERSION_SUFFIX_PATTERN = '@[vV]([1-9][0-9]{0,8})';

/**
 * Parses a version number from a link or query value (`3`, `v3`, `V3`). Anything else
 * (empty, `0`, negative, fractional, leading zeros, too large) is null, which callers
 * treat as "latest", never as an error.
 */
export function parseArtifactVersion(value: unknown): number | null {
  if (typeof value === 'number') {
    return Number.isInteger(value) && value >= 1 && value <= ARTIFACT_VERSION_MAX ? value : null;
  }
  const raw = String(value ?? '').trim();
  const match = /^[vV]?([1-9][0-9]{0,8})$/.exec(raw);
  return match ? Number(match[1]) : null;
}

/** The `v` query value of a route search (`?v=3`, `v=3&x=1`), or null. */
export function artifactVersionFromSearch(search: string): number | null {
  const raw = String(search || '');
  const query = raw.startsWith('?') ? raw.slice(1) : raw;
  if (!query) return null;
  try {
    return parseArtifactVersion(new URLSearchParams(query).get('v'));
  } catch {
    return null;
  }
}

/** `artifact://<id>` or `artifact://<id>@vN`. */
export function artifactUri(ref: ArtifactRef): string {
  return ref.versionNo != null ? `artifact://${ref.artifactId}@v${ref.versionNo}` : `artifact://${ref.artifactId}`;
}

/** The page route path (without `#`): `/library/artifacts/<id>` plus `?v=N` when pinned. */
export function artifactPageRoute(ref: ArtifactRef): { path: string; search: string } {
  return {
    path: `/library/artifacts/${encodeURIComponent(ref.artifactId)}`,
    search: ref.versionNo != null ? `?v=${ref.versionNo}` : '',
  };
}

/** The page hash (`#/library/artifacts/<id>?v=N`), as used for link hrefs. */
export function artifactPageHash(ref: ArtifactRef): string {
  const { path, search } = artifactPageRoute(ref);
  return `#${path}${search}`;
}
