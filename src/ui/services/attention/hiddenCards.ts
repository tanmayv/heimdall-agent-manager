// Which attention cards are out of sight, and the card actions that put them there.
//
// Every card action is sent at once. Its card is hidden from that moment; if the
// hub refuses, the card comes back with the error and the typed draft. The store is
// app-level (the deck, the tray and the chat permission prompt share one), so a
// failure is still reported after the card, the deck or the tray is gone.
//
// The next card appears where the user just tapped, so acting is refused for a
// moment after each action (guarded): a double tap or repeated key never reaches it.
import { topicBatchIssues, type TopicBatchIssue } from '../../api/topicBatchError.ts';
import { apiErrorText } from '../../api/cookieFetch';
import type { AttentionComposerDraft } from '../../components/attention/AttentionComposer';
import { cardText } from '../../components/attention/compactCardModel';

/** Longer than the usual 500 ms double-click setting. */
export const ACTION_GUARD_MS = 600;

export type CardFailure = { message: string; draft?: AttentionComposerDraft; topicIssues?: TopicBatchIssue[] };

export type CardSend = {
  /** The requests this action resolves (hideKey); hidden while sending and after success. */
  keys: readonly string[];
  /** What the user pressed, for the error text. No ids. */
  label: string;
  /** Sends the action. Called synchronously. */
  run: () => Promise<unknown>;
  /** Typed text to bring back with the card. */
  draft?: AttentionComposerDraft;
  /** After a partial failure: the keys to bring back. Default: all of them. */
  failedKeys?: () => readonly string[];
};

export type HiddenCardsSnapshot = {
  /** Cards to keep out of sight: key -> when the hub accepted it (Infinity while sending). */
  hidden: ReadonlyMap<string, number>;
  /** Why a card came back, until the user acts on it again. */
  failures: ReadonlyMap<string, CardFailure>;
  /** Most recent failure, for the surfaces outside the card; cleared by acknowledgeError. */
  error: string;
};

type Timers = {
  setTimeout: (fn: () => void, ms: number) => unknown;
  now: () => number;
};

const realTimers: Timers = {
  setTimeout: (fn, ms) => globalThis.setTimeout(fn, ms),
  now: () => Date.now(),
};

/** The hub's own words, without any reference to an id. */
const describe = (cause: unknown) => cardText(apiErrorText(cause, ''), 160) || 'request failed';

export function createHiddenCards({ timers = realTimers, guardMs = ACTION_GUARD_MS }: { timers?: Timers; guardMs?: number } = {}) {
  const sending = new Set<string>();
  // Accepted cards stay hidden until the server stops returning them (prune).
  const settled = new Map<string, number>();
  const failures = new Map<string, CardFailure>();
  let error = '';
  let actedAt = -Infinity;
  let snapshot: HiddenCardsSnapshot = { hidden: new Map(), failures: new Map(), error };
  const listeners = new Set<() => void>();

  const emit = () => {
    const hidden = new Map(settled);
    for (const key of sending) hidden.set(key, Infinity);
    snapshot = { hidden, failures: new Map(failures), error };
    for (const l of listeners) l();
  };
  const isHidden = (key: string) => sending.has(key) || settled.has(key);
  const record = (keys: readonly string[], label: string, cause: unknown, draft?: AttentionComposerDraft) => {
    const message = `${label} failed: ${describe(cause)}`;
    const topicIssues = topicBatchIssues(cause);
    for (const key of keys) failures.set(key, { message, draft, ...(topicIssues?.length ? { topicIssues } : {}) });
    error = message;
  };

  return {
    /** Hides the cards and sends now. false when the hub refused, or one of them was already acted on. */
    async send({ keys, label, run, draft, failedKeys }: CardSend): Promise<boolean> {
      if (keys.some(isHidden)) return false;
      actedAt = timers.now();
      error = '';
      for (const key of keys) {
        sending.add(key);
        failures.delete(key);
      }
      emit();
      let failed: readonly string[] = [];
      try {
        await run();
      } catch (cause) {
        failed = failedKeys?.() ?? keys;
        record(failed, label, cause, draft);
      }
      for (const key of keys) {
        sending.delete(key);
        if (!failed.includes(key)) settled.set(key, timers.now());
      }
      emit();
      return failed.length === 0;
    },
    /** A failed action that did not hide its card (a comment). */
    fail(key: string, label: string, cause: unknown, draft?: AttentionComposerDraft): void {
      record([key], label, cause, draft);
      emit();
    },
    clearFailure(key: string): void {
      if (failures.delete(key)) emit();
    },
    /** The shown card changed under the user's finger for another reason (moving on after a comment). */
    holdActions(): void {
      actedAt = timers.now();
    },
    /** True right after an action: a second tap or key press is a repeat, not a decision on the next card. */
    guarded: (): boolean => timers.now() - actedAt < guardMs,
    /** Hide a card whose request the caller sends itself. */
    settle(cardId: string): void {
      settled.set(cardId, timers.now());
      emit();
    },
    /** Bring a settled card back (its request failed). */
    unsettle(cardId: string): void {
      if (settled.delete(cardId)) emit();
    },
    /**
     * Lift a settle after ms, so a card the server STILL returns by then shows
     * again (an accepted decision that never reached the agent). Harmless when
     * the card is gone: prune already dropped the key and this is a no-op.
     */
    recheckAfter(cardId: string, ms: number): void {
      timers.setTimeout(() => { if (settled.delete(cardId)) emit(); }, ms);
    },
    /** Forget settled and failed cards the server no longer returns. A card still sending stays hidden. */
    prune(liveCardIds: Iterable<string>): void {
      const live = new Set(liveCardIds);
      let changed = false;
      for (const map of [settled, failures]) {
        for (const key of [...map.keys()]) if (!live.has(key)) changed = map.delete(key) || changed;
      }
      if (changed) emit();
    },
    acknowledgeError(): void {
      if (!error) return;
      error = '';
      emit();
    },
    getSnapshot: (): HiddenCardsSnapshot => snapshot,
    subscribe(listener: () => void): () => void {
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
  };
}

export type HiddenCards = ReturnType<typeof createHiddenCards>;

/** The app's store. */
export const hiddenCards: HiddenCards = createHiddenCards();
