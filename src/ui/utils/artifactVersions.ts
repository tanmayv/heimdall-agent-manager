/**
 * Artifact version metadata as the UI uses it (REQ-ART-V1/V3, REQ-ART-U2).
 *
 * The Hub lists versions newest first with a vault-sealed `change_summary`; this
 * module turns a wire row into a typed record, decides which preview kinds can be
 * compared line by line, and formats the switcher's labels. Pure (no React/Redux).
 */
import { isVaultArmored } from './vaultContent';
import { parseArtifactVersion } from './artifactRef';

export type ArtifactVersion = {
  artifactId: string;
  versionNo: number;
  /** `artifact://<id>@vN`. */
  link: string;
  sizeBytes: number;
  sha256: string;
  mime: string;
  contentType: string;
  ext: string;
  /**
   * The decrypted change summary, or the stored value when it is not sealed. Empty
   * when the summary is sealed and this device cannot open it (see `summaryLocked`).
   */
  changeSummary: string;
  /** The stored summary is sealed and could not be decrypted (vault locked / other vault). */
  summaryLocked: boolean;
  authorKind: string;
  authorId: string;
  authorInstanceId: string;
  createdAt: string;
  /** The version this one restored (rollback), or 0. */
  rollbackOf: number;
};

function text(row: any, ...keys: string[]): string {
  for (const key of keys) {
    const value = row?.[key];
    if (value != null && String(value).trim()) return String(value);
  }
  return '';
}

function int(row: any, ...keys: string[]): number {
  for (const key of keys) {
    const value = Number(row?.[key]);
    if (Number.isFinite(value) && value >= 0) return Math.trunc(value);
  }
  return 0;
}

/**
 * A wire version row (snake_case from the Hub) as an ArtifactVersion; null when it has
 * no artifact id or a valid version number. `changeSummary` is the stored value as-is:
 * decrypt with `openVersionSummary` before showing it.
 */
export function normalizeArtifactVersion(row: any, fallbackArtifactId = ''): ArtifactVersion | null {
  if (!row || typeof row !== 'object') return null;
  const artifactId = text(row, 'artifact_id', 'artifactId') || fallbackArtifactId;
  const versionNo = parseArtifactVersion(row.version_no ?? row.versionNo);
  if (!artifactId || versionNo == null) return null;
  const stored = text(row, 'change_summary', 'changeSummary');
  return {
    artifactId,
    versionNo,
    link: text(row, 'link') || `artifact://${artifactId}@v${versionNo}`,
    sizeBytes: int(row, 'size_bytes', 'sizeBytes'),
    sha256: text(row, 'sha256'),
    mime: text(row, 'mime'),
    contentType: text(row, 'content_type', 'contentType'),
    ext: text(row, 'ext'),
    changeSummary: stored,
    summaryLocked: false,
    authorKind: text(row, 'author_kind', 'authorKind'),
    authorId: text(row, 'author_id', 'authorId'),
    authorInstanceId: text(row, 'author_instance_id', 'authorInstanceId'),
    createdAt: text(row, 'created_at', 'createdAt'),
    rollbackOf: int(row, 'rollback_of', 'rollbackOf'),
  };
}

/**
 * Decrypts a version's sealed change summary. A summary that cannot be opened is never
 * shown as ciphertext: it becomes '' with `summaryLocked` set.
 */
export async function openVersionSummary(version: ArtifactVersion, decrypt: ((armored: string) => Promise<string>) | null): Promise<ArtifactVersion> {
  const stored = version.changeSummary;
  if (!stored || !isVaultArmored(stored)) return version;
  if (decrypt) {
    try {
      const opened = await decrypt(stored);
      if (opened && !isVaultArmored(opened)) return { ...version, changeSummary: opened, summaryLocked: false };
    } catch {
      // fall through: report locked, never the ciphertext
    }
  }
  return { ...version, changeSummary: '', summaryLocked: true };
}

/** Newest first, one row per version number (later pages never duplicate earlier ones). */
export function sortVersionsNewestFirst(rows: ArtifactVersion[]): ArtifactVersion[] {
  const byNo = new Map<number, ArtifactVersion>();
  for (const row of rows) if (!byNo.has(row.versionNo)) byNo.set(row.versionNo, row);
  return [...byNo.values()].sort((a, b) => b.versionNo - a.versionNo);
}

/** Preview kinds whose versions can be compared as text (REQ-ART-U2). */
export const COMPARABLE_PREVIEW_KINDS = ['markdown', 'text', 'json', 'diff'] as const;

export function isComparablePreviewKind(kind: string): boolean {
  return (COMPARABLE_PREVIEW_KINDS as readonly string[]).includes(kind);
}

/** "Dec 16, 2026, 11:20" in the user's locale; '' for a missing or invalid time. */
export function formatVersionTime(createdAt: string, locale?: string): string {
  const ms = Date.parse(createdAt);
  if (!Number.isFinite(ms)) return '';
  return new Date(ms).toLocaleString(locale, { month: 'short', day: 'numeric', year: 'numeric', hour: '2-digit', minute: '2-digit' });
}

/** The switcher's one-line description of a version (summary, else what it restored). */
export function versionSummaryText(version: ArtifactVersion): string {
  if (version.changeSummary) return version.changeSummary;
  if (version.summaryLocked) return 'Summary is encrypted. Unlock the vault to read it.';
  if (version.rollbackOf > 0) return `Restored from v${version.rollbackOf}`;
  return version.versionNo === 1 ? 'First version' : '';
}

/** The summary stored with a restore (sealed by the caller before it is sent). */
export function restoreSummary(targetVersion: number): string {
  return `Restored from v${targetVersion}`;
}

/** 409 version_conflict from a versioned write: the head moved; `current` is the new head when the Hub said so. */
export function versionConflictOf(error: unknown): { current: number | null } | null {
  const e = error as any;
  const code = String(e?.code || e?.data?.error?.code || '');
  // httpStatus: the RTK query error (heimdallApi queryError); status: the raw thrown error.
  const status = typeof e?.httpStatus === 'number' ? e.httpStatus : e?.status;
  if (status !== 409 && code !== 'version_conflict') return null;
  if (code && code !== 'version_conflict') return null;
  const details = e?.details ?? e?.data?.error?.details;
  let current: unknown = details?.current_version;
  if (current == null && typeof details === 'string') {
    try { current = JSON.parse(details)?.current_version; } catch { current = null; }
  }
  return { current: parseArtifactVersion(current) };
}
