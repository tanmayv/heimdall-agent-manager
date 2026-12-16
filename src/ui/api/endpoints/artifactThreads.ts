// Anchored artifact comment threads in the UI (REQ-ART-U3/U4 over REQ-ART-C1..C4).
//
// Vault (hub-blind, vault:v2): comment bodies and anchor quote fields are sealed on
// this device before any request; a locked vault refuses the write (no request at all)
// rather than send prose in plaintext. mentions[] ids, anchor structure and statuses
// are plaintext routing metadata. Reads open what this device can and report the rest
// as locked, never as ciphertext.
import * as daemonApi from '../daemonApi';
import { heimdallApi, withSessionQuery } from '../heimdallApi';
import { artifactRequestAuth } from './artifacts';
import { decryptVaultBytes, encryptVaultText, getActiveVaultKey, isVaultArmored } from '../../utils/vaultContent';
import {
  anchorFromWire,
  anchorToWire,
  type ArtifactAnchor,
  type ArtifactMention,
} from '../../utils/artifactAnnotations';

export type ArtifactThreadStatus = 'open' | 'resolved';

export type ArtifactComment = {
  commentId: string;
  threadId: string;
  artifactVersion: number;
  /** Opened body ('' when `bodyLocked`). */
  body: string;
  bodyLocked: boolean;
  authorKind: string;
  authorId: string;
  authorInstanceId: string;
  batchId: string;
  mentions: ArtifactMention[];
  createdAt: string;
};

export type ArtifactThread = {
  threadId: string;
  artifactId: string;
  /** The version the thread was opened on. */
  artifactVersion: number;
  status: ArtifactThreadStatus;
  anchor: ArtifactAnchor;
  /** A sealed quote could not be opened here (the structure is still usable). */
  anchorLocked: boolean;
  resolvedInVersion: number;
  resolvedBy: string;
  createdByKind: string;
  createdById: string;
  createdAt: string;
  updatedAt: string;
  comments: ArtifactComment[];
};

export type ArtifactThreadsResult = { artifactId: string; threads: ArtifactThread[]; openCount: number };

/** One comment staged for a batched review (or posted at once). Plaintext until sent. */
export type ArtifactCommentDraft =
  | { kind: 'thread'; draftId: string; artifactVersion: number; anchor: ArtifactAnchor; body: string; mentions: ArtifactMention[] }
  | { kind: 'reply'; draftId: string; artifactVersion: number; threadId: string; body: string; mentions: ArtifactMention[] };

type AuthArgs = { daemonUrl?: string; clientToken?: string };

export const ARTIFACT_COMMENTS_LOCKED_MESSAGE = 'Unlock the vault to comment: comments are encrypted on this device before they are sent.';

/** The tag a thread list carries (and every write, plus WS `artifact_thread`, invalidates). */
export function artifactThreadsTag(artifactId: string) {
  return { type: 'ArtifactAnnotations' as const, id: artifactId };
}

function vaultKey(state: any) {
  return state?.vault?.isUnlocked ? getActiveVaultKey() : null;
}

function requireKey(state: any) {
  const key = vaultKey(state);
  if (!key) throw Object.assign(new Error(ARTIFACT_COMMENTS_LOCKED_MESSAGE), { code: 'vault_locked' });
  return key;
}

/** Opens a sealed field: plaintext passes through; null when this device cannot open it. */
export async function openSealedText(value: string, key: any): Promise<string | null> {
  if (!isVaultArmored(value)) return value;
  if (!key) return null;
  const opened = await decryptVaultBytes(value, key);
  if (opened.status !== 'ok') return null;
  try {
    return new TextDecoder().decode(opened.bytes);
  } finally {
    opened.bytes.fill(0);
  }
}

/**
 * Drafts are always user plaintext, so every body and quote is sealed, even text that
 * happens to look like armor (passing it through would send it to the Hub as typed).
 */
function sealWith(key: any) {
  return async (plain: string) => encryptVaultText(plain, key);
}

function bodyOf(data: any) {
  return data?.data && typeof data.data === 'object' && !Array.isArray(data.data) ? data.data : data;
}

function mentionsOf(raw: any): ArtifactMention[] {
  if (!Array.isArray(raw)) return [];
  return raw
    .map((m: any) => ({ kind: String(m?.kind || ''), id: String(m?.id || '') }))
    .filter((m): m is ArtifactMention => (m.kind === 'instance' || m.kind === 'agent' || m.kind === 'user') && Boolean(m.id));
}

async function normalizeComment(raw: any, key: any): Promise<ArtifactComment> {
  const sealed = String(raw?.body || '');
  const body = await openSealedText(sealed, key);
  return {
    commentId: String(raw?.comment_id || ''),
    threadId: String(raw?.thread_id || ''),
    artifactVersion: Number(raw?.artifact_version) || 0,
    body: body ?? '',
    bodyLocked: body == null,
    authorKind: String(raw?.author_kind || ''),
    authorId: String(raw?.author_id || ''),
    authorInstanceId: String(raw?.author_instance_id || ''),
    batchId: String(raw?.batch_id || ''),
    mentions: mentionsOf(raw?.mentions),
    createdAt: String(raw?.created_at || ''),
  };
}

export async function normalizeThread(raw: any, key: any): Promise<ArtifactThread | null> {
  const threadId = String(raw?.thread_id || '');
  if (!threadId) return null;
  const { anchor, locked } = await anchorFromWire(String(raw?.anchor_kind || 'general'), raw?.anchor, (v) => openSealedText(v, key));
  const comments = await Promise.all((Array.isArray(raw?.comments) ? raw.comments : []).map((c: any) => normalizeComment(c, key)));
  return {
    threadId,
    artifactId: String(raw?.artifact_id || ''),
    artifactVersion: Number(raw?.artifact_version) || 0,
    status: raw?.status === 'resolved' ? 'resolved' : 'open',
    anchor,
    anchorLocked: locked,
    resolvedInVersion: Number(raw?.resolved_in_version) || 0,
    resolvedBy: String(raw?.resolved_by || ''),
    createdByKind: String(raw?.created_by_kind || ''),
    createdById: String(raw?.created_by_id || ''),
    createdAt: String(raw?.created_at || ''),
    updatedAt: String(raw?.updated_at || ''),
    comments,
  };
}

/** Oldest first, so pin numbers stay stable as threads are added. */
export function sortThreads(threads: ArtifactThread[]): ArtifactThread[] {
  return [...threads].sort((a, b) => (a.createdAt < b.createdAt ? -1 : a.createdAt > b.createdAt ? 1 : a.threadId.localeCompare(b.threadId)));
}

/** The wire form of a new thread: sealed body and quotes, plaintext structure + mentions. */
export async function threadToWire(draft: Extract<ArtifactCommentDraft, { kind: 'thread' }>, key: any) {
  const seal = sealWith(key);
  const anchor = await anchorToWire(draft.anchor, seal);
  const wire: Record<string, unknown> = {
    artifact_version: draft.artifactVersion,
    anchor_kind: draft.anchor.kind,
    body: await seal(draft.body),
    mentions: draft.mentions.map((m) => ({ kind: m.kind, id: m.id })),
  };
  if (anchor) wire.anchor = anchor;
  return wire;
}

export async function replyToWire(draft: Extract<ArtifactCommentDraft, { kind: 'reply' }>, key: any) {
  return {
    thread_id: draft.threadId,
    artifact_version: draft.artifactVersion,
    body: await sealWith(key)(draft.body),
    mentions: draft.mentions.map((m) => ({ kind: m.kind, id: m.id })),
  };
}

function writeResult(data: any) {
  const body = bodyOf(data);
  return {
    batchId: String(body?.batch_id || ''),
    commentIds: Array.isArray(body?.comment_ids) ? body.comment_ids.map(String) : [],
    wakes: Number(body?.wakes) || 0,
    deliveries: Array.isArray(body?.deliveries) ? body.deliveries : [],
  };
}

export const artifactThreadsApi = heimdallApi.injectEndpoints({
  endpoints: (build) => ({
    // `vaultState` is only a cache key: a list decrypted while locked is refetched on unlock.
    listArtifactThreads: build.query<ArtifactThreadsResult, AuthArgs & { artifactId: string; vaultState?: 'locked' | 'unlocked' }>({
      queryFn: withSessionQuery(async ({ artifactId }, { session, state }) => {
        if (!artifactId) return { artifactId, threads: [], openCount: 0 };
        const key = vaultKey(state);
        const data = bodyOf(await daemonApi.listArtifactThreads({ ...artifactRequestAuth(session), artifactId }));
        const rows = Array.isArray(data?.threads) ? data.threads : [];
        const threads = (await Promise.all(rows.map((row: any) => normalizeThread(row, key)))).filter(Boolean) as ArtifactThread[];
        return { artifactId, threads: sortThreads(threads), openCount: threads.filter((t) => t.status === 'open').length };
      }),
      providesTags: (_result, _error, { artifactId }) => [artifactThreadsTag(artifactId)],
    }),
    // One comment posted at once (batch mode off): a new thread or a reply.
    postArtifactComment: build.mutation<ReturnType<typeof writeResult>, AuthArgs & { artifactId: string; draft: ArtifactCommentDraft }>({
      queryFn: withSessionQuery(async ({ artifactId, draft }, { session, state }) => {
        const key = requireKey(state);
        const a = artifactRequestAuth(session);
        if (draft.kind === 'reply') {
          const reply = await replyToWire(draft, key);
          return writeResult(await daemonApi.replyArtifactThread({ ...a, artifactId, threadId: draft.threadId, reply }));
        }
        return writeResult(await daemonApi.createArtifactThread({ ...a, artifactId, thread: await threadToWire(draft, key) }));
      }),
      invalidatesTags: (_result, error, { artifactId }) => (error ? [] : [artifactThreadsTag(artifactId)]),
    }),
    // Batched review (REQ-ART-U4): every staged comment in ONE request, so each mentioned
    // agent gets one coalesced wake for the whole review.
    submitArtifactReview: build.mutation<ReturnType<typeof writeResult>, AuthArgs & { artifactId: string; drafts: ArtifactCommentDraft[] }>({
      queryFn: withSessionQuery(async ({ artifactId, drafts }, { session, state }) => {
        const key = requireKey(state);
        if (drafts.length === 0) throw new Error('Nothing to send.');
        const threads = [];
        const replies = [];
        for (const draft of drafts) {
          if (draft.kind === 'thread') threads.push(await threadToWire(draft, key));
          else replies.push(await replyToWire(draft, key));
        }
        return writeResult(await daemonApi.submitArtifactReviewBatch({ ...artifactRequestAuth(session), artifactId, threads, replies }));
      }),
      invalidatesTags: (_result, error, { artifactId }) => (error ? [] : [artifactThreadsTag(artifactId)]),
    }),
    setArtifactThreadStatus: build.mutation<any, AuthArgs & { artifactId: string; threadId: string; status: ArtifactThreadStatus; resolvedInVersion?: number | null }>({
      queryFn: withSessionQuery(async ({ artifactId, threadId, status, resolvedInVersion }, { session }) =>
        bodyOf(await daemonApi.setArtifactThreadStatus({ ...artifactRequestAuth(session), artifactId, threadId, status, resolvedInVersion }))),
      invalidatesTags: (_result, error, { artifactId }) => (error ? [] : [artifactThreadsTag(artifactId)]),
    }),
  }),
});

export const {
  useListArtifactThreadsQuery,
  usePostArtifactCommentMutation,
  useSubmitArtifactReviewMutation,
  useSetArtifactThreadStatusMutation,
} = artifactThreadsApi;
