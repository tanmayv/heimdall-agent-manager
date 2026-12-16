/**
 * ArtifactThreadDrawer — the artifact viewer's comments panel (REQ-ART-U3/U4).
 *
 * Lists every thread with Open / Resolved / Unanchored filters, keeps comments whose
 * anchor no longer matches the version on screen under "Unanchored (from vN)" with a
 * one-click jump to vN, and carries replies, resolve/reopen, general comments and the
 * batched review ("Send N comments": one request, one coalesced wake per mentioned
 * agent). The composer reuses the chat AtMentionPopup for `@agent` / `@user`.
 *
 * Layout: a 360px side column beside the content, or a bottom sheet when the viewer is
 * narrow (`compact`), so a 360px viewport never scrolls sideways. Neutral surfaces,
 * 1px borders, gold only for the primary action and focus.
 */
import React, { useEffect, useId, useMemo, useRef, useState } from 'react';
import { Button, IconButton, StatusPill, Textarea, Toggle } from '@ui';
import AtMentionPopup, { mentionOptionId, type MentionEntity } from '../chat/AtMentionPopup';
import {
  activeMentionQuery,
  anchorLabel,
  extractMentions,
  insertMention,
  type ArtifactAnchor,
  type ArtifactMention,
  type MentionTarget,
} from '../../utils/artifactAnnotations';
import type { ArtifactCommentDraft, ArtifactThread } from '../../api/endpoints/artifactThreads';

export type ThreadView = ArtifactThread & {
  /** Pin number (stable: creation order). */
  n: number;
  /** Does the anchor still match the version on screen? null = not known here. */
  anchored: boolean | null;
};

export type ThreadFilter = 'open' | 'resolved' | 'unanchored';

export function isUnanchored(thread: ThreadView) {
  return thread.anchor.kind !== 'general' && thread.anchored === false;
}

/** The threads a filter shows. Unanchored open threads live only under Unanchored. */
export function filterThreads(threads: ThreadView[], filter: ThreadFilter): ThreadView[] {
  switch (filter) {
    case 'open': return threads.filter((t) => t.status === 'open' && !isUnanchored(t));
    case 'resolved': return threads.filter((t) => t.status === 'resolved');
    case 'unanchored': return threads.filter((t) => t.status === 'open' && isUnanchored(t));
  }
}

/** Mention targets for the composer: agents by instance id, people by user id. */
export function mentionTargetsOf(entities: MentionEntity[]): MentionTarget[] {
  return entities
    .filter((e) => e.type === 'agent' || e.type === 'user')
    .map((e) => ({ kind: e.type === 'user' ? 'user' : 'instance', id: e.id, token: e.id }));
}

function preview(text: string, max = 120) {
  const flat = text.replace(/\s+/g, ' ').trim();
  return flat.length > max ? `${flat.slice(0, max - 1)}…` : flat;
}

function formatWhen(iso: string) {
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return '';
  return d.toLocaleString(undefined, { month: 'short', day: 'numeric', hour: '2-digit', minute: '2-digit' });
}

// ---- Composer with @mentions --------------------------------------------------------

export function ArtifactMentionComposer({ value, onChange, onSubmit, entities, label, placeholder, disabled = false, debugId, autoFocus = false, rows = 3 }: {
  value: string;
  onChange: (value: string) => void;
  /** Ctrl/Cmd+Enter. */
  onSubmit?: () => void;
  entities: MentionEntity[];
  label: string;
  placeholder?: string;
  disabled?: boolean;
  debugId: string;
  autoFocus?: boolean;
  rows?: number;
}) {
  const ref = useRef<HTMLTextAreaElement | null>(null);
  const listId = useId().replace(/:/g, '');
  const [query, setQuery] = useState<string | null>(null);
  const [activeIndex, setActiveIndex] = useState(0);

  useEffect(() => { if (autoFocus) ref.current?.focus(); }, [autoFocus]);

  const matches = useMemo(() => {
    if (query == null) return [] as MentionEntity[];
    const q = query.toLowerCase();
    return entities.filter((e) => !q || e.label.toLowerCase().includes(q) || e.id.toLowerCase().includes(q)).slice(0, 8);
  }, [entities, query]);

  function sync(next: string) {
    onChange(next);
    const caret = ref.current?.selectionStart ?? next.length;
    const q = activeMentionQuery(next, caret);
    setQuery(q);
    setActiveIndex(0);
  }

  function choose(entity: MentionEntity) {
    const caret = ref.current?.selectionStart ?? value.length;
    const next = insertMention(value, caret, entity.id);
    onChange(next.text);
    setQuery(null);
    window.setTimeout(() => {
      ref.current?.focus();
      ref.current?.setSelectionRange(next.caret, next.caret);
    }, 0);
  }

  function handleKeyDown(event: React.KeyboardEvent<HTMLTextAreaElement>) {
    if (query != null && matches.length > 0) {
      if (event.key === 'ArrowDown') { event.preventDefault(); setActiveIndex((i) => (i + 1) % matches.length); return; }
      if (event.key === 'ArrowUp') { event.preventDefault(); setActiveIndex((i) => (i - 1 + matches.length) % matches.length); return; }
      if (event.key === 'Enter' || event.key === 'Tab') { event.preventDefault(); choose(matches[activeIndex]); return; }
    }
    if (query != null && event.key === 'Escape') { event.preventDefault(); event.stopPropagation(); setQuery(null); return; }
    if (event.key === 'Enter' && (event.metaKey || event.ctrlKey)) { event.preventDefault(); onSubmit?.(); }
  }

  const open = query != null && !disabled;
  return (
    <div className="relative">
      {open ? (
        <AtMentionPopup
          id={listId}
          query={query || ''}
          entities={matches}
          activeIndex={activeIndex}
          onSelect={choose}
          onClose={() => setQuery(null)}
          debugPrefix={`${debugId}-mention`}
          label="Mention an agent or person"
        />
      ) : null}
      <Textarea
        ref={ref}
        data-debug-id={debugId}
        aria-label={label}
        placeholder={placeholder}
        value={value}
        onChange={sync}
        onKeyDown={handleKeyDown}
        onClick={() => sync(value)}
        disabled={disabled}
        rows={rows}
        size="sm"
        width="full"
        role="combobox"
        aria-autocomplete="list"
        aria-expanded={open && matches.length > 0}
        aria-controls={open ? listId : undefined}
        aria-activedescendant={open && matches[activeIndex] ? mentionOptionId(listId, matches[activeIndex]) : undefined}
      />
    </div>
  );
}

/** Body text with known `@id` mentions shown by name. Text only (never HTML). */
function CommentBody({ body, mentions, nameOf }: { body: string; mentions: ArtifactMention[]; nameOf: (id: string) => string }) {
  const ids = new Set(mentions.map((m) => m.id));
  const parts = body.split(/(@[A-Za-z0-9_:-][A-Za-z0-9_:@-]*)/g);
  return (
    <p className="whitespace-pre-wrap break-words text-body-sm text-primary">
      {parts.map((part, i) => {
        const id = part.startsWith('@') ? part.slice(1).replace(/[:@-]+$/, '') : '';
        return id && ids.has(id)
          ? <span key={i} className="rounded-[var(--radius-sm)] bg-neutral-soft px-1 font-medium text-primary">@{nameOf(id)}</span>
          : <React.Fragment key={i}>{part}</React.Fragment>;
      })}
    </p>
  );
}

// ---- New anchored comment (after a selection, box or node pick) ---------------------

/**
 * The comment being written for a fresh selection, box or node. Its text is owned by the
 * viewer (kept per artifact for the session), and discarding written text asks first.
 */
export function PendingCommentCard({ anchor, quote, body, onBodyChange, entities, batchMode, locked, busy, error, onSubmit, confirmingDiscard, onRequestDiscard, onConfirmDiscard, onKeepEditing, compact }: {
  anchor: ArtifactAnchor;
  quote: string;
  body: string;
  onBodyChange: (body: string) => void;
  entities: MentionEntity[];
  batchMode: boolean;
  locked: boolean;
  busy: boolean;
  error: string;
  onSubmit: (body: string, mentions: ArtifactMention[]) => void;
  /** Written text would be lost: the card asks "Discard this comment?". */
  confirmingDiscard: boolean;
  /** Cancel / close / Escape: discards at once when nothing was written, else asks. */
  onRequestDiscard: () => void;
  onConfirmDiscard: () => void;
  onKeepEditing: () => void;
  compact: boolean;
}) {
  const targets = useMemo(() => mentionTargetsOf(entities), [entities]);
  const keepRef = useRef<HTMLButtonElement | null>(null);
  const canSubmit = body.trim().length > 0 && !locked && !busy;
  const submit = () => { if (canSubmit) onSubmit(body.trim(), extractMentions(body, targets)); };
  useEffect(() => { if (confirmingDiscard) keepRef.current?.focus(); }, [confirmingDiscard]);
  return (
    <section
      data-debug-id="artifact-pending-comment"
      role="dialog"
      aria-label="New comment"
      onKeyDown={(event) => {
        if (event.key !== 'Escape') return;
        event.stopPropagation();
        event.preventDefault();
        if (confirmingDiscard) onKeepEditing(); else onRequestDiscard();
      }}
      className={`absolute z-dropdown flex flex-col gap-2 border border-strong bg-surface-raised p-3 shadow-overlay ${compact ? 'inset-x-2 bottom-2 rounded-[var(--radius-lg)]' : 'bottom-3 right-3 w-80 rounded-[var(--radius-lg)]'}`}
    >
      <div className="flex items-start justify-between gap-2">
        <div className="min-w-0">
          <div className="text-label text-muted">{anchorLabel(anchor)}</div>
          {quote ? <blockquote className="mt-1 line-clamp-3 break-words border-l-2 border-strong pl-2 text-body-sm text-muted">{preview(quote, 240)}</blockquote> : null}
        </div>
        <IconButton data-debug-id="artifact-pending-comment-cancel-btn" icon="close" label="Discard this comment" onClick={onRequestDiscard} />
      </div>
      {locked ? (
        <p data-debug-id="artifact-pending-comment-locked" role="status" className="text-body-sm text-warning">Unlock the vault to comment: comments are encrypted on this device.</p>
      ) : null}
      <ArtifactMentionComposer
        value={body}
        onChange={onBodyChange}
        onSubmit={submit}
        entities={entities}
        label="Comment"
        placeholder="Add a comment. Type @ to mention an agent."
        disabled={locked || confirmingDiscard}
        debugId="artifact-pending-comment-input"
        autoFocus
      />
      {error ? <p role="alert" data-debug-id="artifact-pending-comment-error" className="text-body-sm text-danger">{error}</p> : null}
      {confirmingDiscard ? (
        <div data-debug-id="artifact-pending-comment-confirm" role="alertdialog" aria-label="Discard this comment?" className="flex flex-col gap-2 rounded-[var(--radius-md)] border border-subtle bg-surface p-2">
          <p className="text-body-sm text-primary">Discard this comment? What you wrote will be lost.</p>
          <div className="flex justify-end gap-2">
            <Button ref={keepRef} data-debug-id="artifact-pending-comment-keep-btn" variant="secondary" size="md" className="min-h-11" onClick={onKeepEditing}>Keep editing</Button>
            <Button data-debug-id="artifact-pending-comment-confirm-discard-btn" variant="danger" size="md" className="min-h-11" onClick={onConfirmDiscard}>Discard</Button>
          </div>
        </div>
      ) : (
        <div className="flex justify-end gap-2">
          <Button data-debug-id="artifact-pending-comment-discard-btn" variant="ghost" size="md" className="min-h-11" onClick={onRequestDiscard}>Cancel</Button>
          <Button data-debug-id="artifact-pending-comment-submit-btn" variant="primary" size="md" className="min-h-11" disabled={!canSubmit} loading={busy} onClick={submit}>
            {batchMode ? 'Add to review' : 'Comment'}
          </Button>
        </div>
      )}
    </section>
  );
}

// ---- One thread ---------------------------------------------------------------------

function ThreadCard({ thread, active, shownNo, latestNo, entities, nameOf, batchMode, locked, busy, onSelect, onJumpToVersion, onReply, onSetStatus }: {
  thread: ThreadView;
  active: boolean;
  shownNo: number | null;
  latestNo: number | null;
  entities: MentionEntity[];
  nameOf: (id: string) => string;
  batchMode: boolean;
  locked: boolean;
  busy: boolean;
  onSelect: () => void;
  onJumpToVersion: (versionNo: number) => void;
  onReply: (body: string, mentions: ArtifactMention[]) => Promise<boolean>;
  onSetStatus: (status: 'open' | 'resolved') => void;
}) {
  const [replying, setReplying] = useState(false);
  const [confirmingCancel, setConfirmingCancel] = useState(false);
  const [reply, setReply] = useState('');
  const targets = useMemo(() => mentionTargetsOf(entities), [entities]);
  const unanchored = isUnanchored(thread);
  const quote = thread.anchor.kind === 'text' ? thread.anchor.exact : thread.anchor.kind === 'html_node' ? thread.anchor.textQuote : '';
  const canReply = reply.trim().length > 0 && !locked && !busy;

  async function sendReply() {
    if (!canReply) return;
    if (await onReply(reply.trim(), extractMentions(reply, targets))) {
      setReply('');
      setReplying(false);
    }
  }

  return (
    <li
      data-debug-id={`artifact-thread-${thread.threadId}`}
      data-thread-status={thread.status}
      className={`rounded-[var(--radius-lg)] border bg-surface-raised p-3 ${active ? 'border-accent' : 'border-subtle'}`}
    >
      <div className="flex items-start gap-2">
        <button
          type="button"
          data-debug-id={`artifact-thread-select-${thread.threadId}`}
          onClick={onSelect}
          aria-pressed={active}
          aria-label={`Comment ${thread.n}: ${anchorLabel(thread.anchor)}${thread.anchor.kind === 'general' || unanchored ? '' : '. Show it in the artifact'}`}
          className="flex min-h-11 min-w-0 flex-1 items-start gap-2 rounded-[var(--radius-md)] text-left focus-visible:outline-none focus-visible:shadow-focus"
        >
          <span aria-hidden="true" className={`mt-0.5 flex h-6 min-w-6 shrink-0 items-center justify-center rounded-[var(--radius-pill)] border px-1.5 text-label font-semibold ${active ? 'border-accent bg-accent text-accent-fg' : 'border-strong bg-strong text-primary'}`}>{thread.n}</span>
          <span className="min-w-0">
            <span className="block truncate text-label text-muted">{anchorLabel(thread.anchor)}</span>
            {quote ? <span className="mt-0.5 block break-words text-body-sm text-muted">“{preview(quote)}”</span> : null}
            {thread.anchorLocked ? <span className="mt-0.5 block text-body-sm text-muted">The quoted text is encrypted by another vault.</span> : null}
          </span>
        </button>
        <StatusPill tone={thread.status === 'resolved' ? 'success' : 'neutral'}>{thread.status === 'resolved' ? 'Resolved' : 'Open'}</StatusPill>
      </div>

      {unanchored ? (
        <div data-debug-id={`artifact-thread-unanchored-${thread.threadId}`} className="mt-2 flex flex-wrap items-center gap-2 rounded-[var(--radius-md)] border border-subtle bg-surface px-2 py-1.5">
          <span className="text-body-sm text-muted">Unanchored (from v{thread.artifactVersion}): the commented part is not in {shownNo ? `v${shownNo}` : 'this version'}.</span>
          {thread.artifactVersion > 0 && thread.artifactVersion !== shownNo ? (
            <Button
              data-debug-id={`artifact-thread-jump-${thread.threadId}`}
              variant="secondary"
              size="sm"
              className="min-h-11"
              onClick={() => onJumpToVersion(thread.artifactVersion)}
            >
              View on v{thread.artifactVersion}
            </Button>
          ) : null}
        </div>
      ) : null}

      <ol className="mt-2 flex flex-col gap-2" aria-label={`Comments in thread ${thread.n}`}>
        {thread.comments.map((c) => (
          <li key={c.commentId} data-debug-id={`artifact-comment-${c.commentId}`} className="border-t border-subtle pt-2 first:border-t-0 first:pt-0">
            <div className="flex flex-wrap items-baseline gap-x-2 text-caption text-muted">
              <span className="font-semibold text-primary">{c.authorKind === 'agent' ? nameOf(c.authorInstanceId || c.authorId) : nameOf(c.authorId)}</span>
              <span>{formatWhen(c.createdAt)}</span>
              {c.artifactVersion > 0 ? <span>v{c.artifactVersion}</span> : null}
            </div>
            {c.bodyLocked
              ? <p className="text-body-sm text-muted">Encrypted. Unlock the vault to read this comment.</p>
              : <CommentBody body={c.body} mentions={c.mentions} nameOf={nameOf} />}
          </li>
        ))}
      </ol>
      {thread.status === 'resolved' && thread.resolvedInVersion > 0 ? (
        <p className="mt-2 text-caption text-muted">Resolved in v{thread.resolvedInVersion}{latestNo && thread.resolvedInVersion < latestNo ? ` (latest is v${latestNo})` : ''}.</p>
      ) : null}

      {replying ? (
        <div className="mt-2 flex flex-col gap-2">
          <ArtifactMentionComposer
            value={reply}
            onChange={setReply}
            onSubmit={() => void sendReply()}
            entities={entities}
            label={`Reply to comment ${thread.n}`}
            placeholder="Reply. Type @ to mention an agent."
            disabled={locked}
            debugId={`artifact-thread-reply-input-${thread.threadId}`}
            autoFocus
            rows={2}
          />
          {confirmingCancel ? (
            <div data-debug-id={`artifact-thread-reply-confirm-${thread.threadId}`} role="alertdialog" aria-label="Discard this reply?" className="flex flex-wrap items-center justify-end gap-2">
              <span className="mr-auto text-body-sm text-primary">Discard this reply?</span>
              <Button variant="secondary" size="md" className="min-h-11" onClick={() => setConfirmingCancel(false)}>Keep editing</Button>
              <Button data-debug-id={`artifact-thread-reply-discard-${thread.threadId}`} variant="danger" size="md" className="min-h-11" onClick={() => { setConfirmingCancel(false); setReplying(false); setReply(''); }}>Discard</Button>
            </div>
          ) : (
          <div className="flex justify-end gap-2">
            <Button
              data-debug-id={`artifact-thread-reply-cancel-${thread.threadId}`}
              variant="ghost"
              size="md"
              className="min-h-11"
              // Written text is never dropped without asking.
              onClick={() => { if (reply.trim()) setConfirmingCancel(true); else setReplying(false); }}
            >
              Cancel
            </Button>
            <Button data-debug-id={`artifact-thread-reply-submit-${thread.threadId}`} variant="primary" size="md" className="min-h-11" disabled={!canReply} loading={busy} onClick={() => void sendReply()}>
              {batchMode ? 'Add to review' : 'Reply'}
            </Button>
          </div>
          )}
        </div>
      ) : (
        <div className="mt-2 flex flex-wrap justify-end gap-2">
          <Button data-debug-id={`artifact-thread-reply-btn-${thread.threadId}`} variant="ghost" size="md" className="min-h-11" disabled={locked} onClick={() => setReplying(true)}>Reply</Button>
          <Button
            data-debug-id={`artifact-thread-status-btn-${thread.threadId}`}
            variant="secondary"
            size="md"
            className="min-h-11"
            disabled={busy}
            onClick={() => onSetStatus(thread.status === 'resolved' ? 'open' : 'resolved')}
          >
            {thread.status === 'resolved' ? 'Reopen' : 'Resolve'}
          </Button>
        </div>
      )}
    </li>
  );
}

// ---- The drawer ---------------------------------------------------------------------

export type ArtifactThreadDrawerProps = {
  threads: ThreadView[];
  loading: boolean;
  error: string;
  shownNo: number | null;
  latestNo: number | null;
  activeThreadId: string;
  compact: boolean;
  locked: boolean;
  entities: MentionEntity[];
  nameOf: (id: string) => string;
  batchMode: boolean;
  onBatchModeChange: (on: boolean) => void;
  drafts: ArtifactCommentDraft[];
  draftLabel: (draft: ArtifactCommentDraft) => string;
  onRemoveDraft: (draftId: string) => void;
  onSendDrafts: () => void;
  sending: boolean;
  sendError: string;
  sendNotice: string;
  busy: boolean;
  onClose: () => void;
  onSelectThread: (threadId: string) => void;
  onJumpToVersion: (versionNo: number) => void;
  /** Resolves true when the comment was staged or posted. */
  onAddGeneral: (body: string, mentions: ArtifactMention[]) => Promise<boolean>;
  general: string;
  onGeneralChange: (body: string) => void;
  onReply: (threadId: string, body: string, mentions: ArtifactMention[]) => Promise<boolean>;
  onSetStatus: (threadId: string, status: 'open' | 'resolved') => void;
};

const FILTERS: Array<{ id: ThreadFilter; label: string }> = [
  { id: 'open', label: 'Open' },
  { id: 'resolved', label: 'Resolved' },
  { id: 'unanchored', label: 'Unanchored' },
];

export default function ArtifactThreadDrawer(props: ArtifactThreadDrawerProps) {
  const { threads, loading, error, shownNo, latestNo, activeThreadId, compact, locked, entities, nameOf, batchMode, onBatchModeChange, drafts, draftLabel, onRemoveDraft, onSendDrafts, sending, sendError, sendNotice, busy, onClose } = props;
  const [filter, setFilter] = useState<ThreadFilter>('open');
  // The general comment being written is owned by the viewer, so closing the drawer keeps it.
  const { general, onGeneralChange: setGeneral } = props;
  const targets = useMemo(() => mentionTargetsOf(entities), [entities]);
  const headingId = useId();

  const counts = useMemo(() => ({
    open: filterThreads(threads, 'open').length,
    resolved: filterThreads(threads, 'resolved').length,
    unanchored: filterThreads(threads, 'unanchored').length,
  }), [threads]);
  const shown = useMemo(() => filterThreads(threads, filter), [threads, filter]);

  // Picking a pin shows its thread, whichever filter it falls under.
  useEffect(() => {
    if (!activeThreadId) return;
    const thread = threads.find((t) => t.threadId === activeThreadId);
    if (!thread) return;
    const home: ThreadFilter = thread.status === 'resolved' ? 'resolved' : isUnanchored(thread) ? 'unanchored' : 'open';
    setFilter(home);
  }, [activeThreadId, threads]);

  useEffect(() => {
    if (!activeThreadId) return;
    const el = document.querySelector(`[data-debug-id="artifact-thread-${activeThreadId}"]`) as HTMLElement | null;
    el?.scrollIntoView?.({ block: 'nearest' });
  }, [activeThreadId, filter]);

  async function addGeneral() {
    const body = general.trim();
    if (!body || locked || busy) return;
    if (await props.onAddGeneral(body, extractMentions(general, targets))) setGeneral('');
  }

  return (
    <aside
      data-debug-id="artifact-thread-drawer"
      data-layout={compact ? 'sheet' : 'side'}
      aria-labelledby={headingId}
      onKeyDown={(event) => { if (event.key === 'Escape' && !event.defaultPrevented) { event.stopPropagation(); onClose(); } }}
      className={compact
        ? 'absolute inset-x-0 bottom-0 z-sticky flex max-h-[75%] min-h-0 flex-col rounded-t-[var(--radius-lg)] border-t border-strong bg-surface'
        : 'flex h-full min-h-0 w-[360px] max-w-full shrink-0 flex-col border-l border-subtle bg-surface'}
    >
      {compact ? <span aria-hidden="true" className="mx-auto mt-2 block h-1 w-9 flex-none rounded-[var(--radius-pill)] bg-strong" /> : null}
      <div className="flex items-center gap-2 px-4 pb-2 pt-3">
        <h2 id={headingId} className="min-w-0 flex-1 text-title text-primary">Comments</h2>
        <IconButton data-debug-id="artifact-thread-drawer-close-btn" icon="close" label="Close comments" onClick={onClose} />
      </div>

      <div role="group" aria-label="Filter comments" className="flex gap-1 px-4 pb-2">
        {FILTERS.map((f) => (
          <button
            key={f.id}
            type="button"
            data-debug-id={`artifact-thread-filter-${f.id}`}
            aria-pressed={filter === f.id}
            onClick={() => setFilter(f.id)}
            className={`min-h-11 min-w-0 flex-1 rounded-[var(--radius-md)] px-2 text-label transition duration-fast focus-visible:outline-none focus-visible:shadow-focus ${filter === f.id ? 'bg-neutral-soft text-primary' : 'text-muted hover:bg-neutral-soft hover:text-primary'}`}
          >
            {f.label} <span className="text-muted">{counts[f.id]}</span>
          </button>
        ))}
      </div>

      <div className="min-h-0 flex-1 overflow-y-auto overflow-x-hidden px-4 pb-3">
        {locked ? (
          <p data-debug-id="artifact-thread-drawer-locked" role="status" className="mb-3 rounded-[var(--radius-md)] border border-subtle bg-surface-raised px-3 py-2 text-body-sm text-muted">
            Comments are encrypted. Unlock the vault to read and write them.
          </p>
        ) : null}
        {error ? <p role="alert" className="mb-3 rounded-[var(--radius-md)] border border-subtle bg-danger-soft px-3 py-2 text-body-sm text-danger">{error}</p> : null}
        {loading && threads.length === 0 ? <p className="text-body-sm text-muted">Loading comments…</p> : null}
        {!loading && shown.length === 0 ? (
          <p data-debug-id="artifact-thread-empty" className="py-4 text-body-sm text-muted">
            {filter === 'open' ? 'No open comments. Turn on commenting to comment on part of this artifact.' : filter === 'resolved' ? 'No resolved comments.' : 'Every comment still points at this version.'}
          </p>
        ) : null}
        <ul data-debug-id="artifact-thread-list" className="flex flex-col gap-3">
          {shown.map((thread) => (
            <ThreadCard
              key={thread.threadId}
              thread={thread}
              active={thread.threadId === activeThreadId}
              shownNo={shownNo}
              latestNo={latestNo}
              entities={entities}
              nameOf={nameOf}
              batchMode={batchMode}
              locked={locked}
              busy={busy}
              onSelect={() => props.onSelectThread(thread.threadId)}
              onJumpToVersion={props.onJumpToVersion}
              onReply={(body, mentions) => props.onReply(thread.threadId, body, mentions)}
              onSetStatus={(status) => props.onSetStatus(thread.threadId, status)}
            />
          ))}
        </ul>

        <div className="mt-4 flex flex-col gap-2 border-t border-subtle pt-3">
          <ArtifactMentionComposer
            value={general}
            onChange={setGeneral}
            onSubmit={() => void addGeneral()}
            entities={entities}
            label="General comment"
            placeholder="Comment on the whole artifact. Type @ to mention an agent."
            disabled={locked}
            debugId="artifact-thread-general-input"
            rows={2}
          />
          <div className="flex justify-end">
            <Button data-debug-id="artifact-thread-general-submit-btn" variant="secondary" size="md" className="min-h-11" disabled={!general.trim() || locked || busy} onClick={() => void addGeneral()}>
              {batchMode ? 'Add to review' : 'Comment'}
            </Button>
          </div>
        </div>
      </div>

      {/* Batched review: staged comments go out together, one wake per mentioned agent. */}
      <div data-debug-id="artifact-review-bar" className="flex flex-col gap-2 border-t border-subtle px-4 py-3">
        <div className="flex items-center justify-between gap-2">
          <label className="flex min-h-11 items-center gap-2 text-body-sm text-primary">
            <Toggle data-debug-id="artifact-review-batch-toggle" checked={batchMode} onChange={onBatchModeChange} aria-label="Batch review" />
            Batch review
          </label>
          {drafts.length > 0 ? <span className="text-caption text-muted">{drafts.length} staged</span> : null}
        </div>
        {drafts.length > 0 ? (
          <ul data-debug-id="artifact-review-drafts" aria-label="Staged comments" className="flex max-h-40 flex-col gap-1 overflow-y-auto">
            {drafts.map((draft) => (
              <li key={draft.draftId} data-debug-id={`artifact-review-draft-${draft.draftId}`} className="flex items-center gap-2 rounded-[var(--radius-md)] border border-dashed border-strong px-2 py-1">
                <span className="min-w-0 flex-1">
                  <span className="block truncate text-caption text-muted">{draftLabel(draft)}</span>
                  <span className="block truncate text-body-sm text-primary">{preview(draft.body, 80)}</span>
                </span>
                <IconButton data-debug-id={`artifact-review-draft-remove-${draft.draftId}`} icon="trash" label="Remove this staged comment" onClick={() => onRemoveDraft(draft.draftId)} />
              </li>
            ))}
          </ul>
        ) : (
          <p className="text-caption text-muted">{batchMode ? 'Comments wait here until you send them together; each mentioned agent is notified once.' : 'Each comment is sent as soon as you add it.'}</p>
        )}
        {sendError ? <p role="alert" data-debug-id="artifact-review-error" className="text-body-sm text-danger">{sendError}</p> : null}
        {sendNotice ? <p role="status" data-debug-id="artifact-review-notice" className="text-body-sm text-success">{sendNotice}</p> : null}
        {drafts.length > 0 ? (
          <Button
            data-debug-id="artifact-review-send-btn"
            variant="primary"
            size="md"
            className="min-h-11 w-full"
            disabled={locked || sending}
            loading={sending}
            onClick={onSendDrafts}
          >
            {`Send ${drafts.length} comment${drafts.length === 1 ? '' : 's'}`}
          </Button>
        ) : null}
      </div>
    </aside>
  );
}
