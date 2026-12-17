// Unsent artifact comments, kept per artifact for this page session (REQ-ART-U4).
//
// Batched review is the default, so most writing sits in staged drafts until "Send N
// comments". Closing the viewer or switching artifacts must not throw it away, so the
// viewer keeps it here and restores it when the artifact opens again.
//
// Memory only, never storage: drafts are plaintext prose and quotes, which must not
// rest unsealed in localStorage/sessionStorage. The viewer clears every session when
// the vault locks, as it drops other decrypted content. Bounded (LRU) by artifact count.
import type { ArtifactCommentDraft } from '../api/endpoints/artifactThreads';
import type { ArtifactAnchor } from './artifactAnnotations';

export type ArtifactCommentSession = {
  drafts: ArtifactCommentDraft[];
  /** The comment being written for a fresh anchor, with the version it was made on. */
  pending: { anchor: ArtifactAnchor; versionNo: number; body: string } | null;
  /** The general comment being written in the drawer. */
  general: string;
};

export const COMMENT_SESSIONS_MAX = 50;

const sessions = new Map<string, ArtifactCommentSession>();

export const EMPTY_COMMENT_SESSION: ArtifactCommentSession = { drafts: [], pending: null, general: '' };

export function isEmptyCommentSession(s: ArtifactCommentSession) {
  return s.drafts.length === 0 && !s.pending && !s.general.trim();
}

export function readCommentSession(artifactId: string): ArtifactCommentSession {
  return sessions.get(artifactId) || EMPTY_COMMENT_SESSION;
}

export function writeCommentSession(artifactId: string, session: ArtifactCommentSession) {
  if (!artifactId) return;
  sessions.delete(artifactId); // re-insert: Map order is the LRU order
  if (isEmptyCommentSession(session)) return;
  sessions.set(artifactId, session);
  while (sessions.size > COMMENT_SESSIONS_MAX) {
    const oldest = sessions.keys().next().value as string;
    sessions.delete(oldest);
  }
}

/** Drops every unsent comment (vault lock, sign-out). */
export function clearCommentSessions() {
  sessions.clear();
}

export function commentSessionCount() {
  return sessions.size;
}
