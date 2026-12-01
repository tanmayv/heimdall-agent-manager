import { useEffect, useSyncExternalStore } from 'react';
import { hiddenCards as appHiddenCards, type HiddenCards } from '../../services/attention/hiddenCards';

/** How long a failed card action stays reported outside its card. */
export const ATTENTION_ERROR_MS = 6000;

/** The latest failed card action, dismissed by itself after a while. */
export function useAttentionError(hiddenCards: HiddenCards, active = true): string {
  const { error } = useSyncExternalStore(hiddenCards.subscribe, hiddenCards.getSnapshot, hiddenCards.getSnapshot);
  useEffect(() => {
    if (!error || !active) return;
    const id = globalThis.setTimeout(() => hiddenCards.acknowledgeError(), ATTENTION_ERROR_MS);
    return () => globalThis.clearTimeout(id);
  }, [error, active, hiddenCards]);
  return error;
}

/**
 * A card action that failed after the user moved on. Rendered by the shell while
 * the deck is closed (the deck reports its own), so a failure is never silent.
 */
export function AttentionErrorToast({ hiddenCards = appHiddenCards }: { hiddenCards?: HiddenCards }) {
  const error = useAttentionError(hiddenCards);
  if (!error) return null;
  return (
    <div
      data-debug-id="attention-error-toast"
      className="fixed bottom-[calc(var(--ui-bottom-chrome,32px)+12px)] left-1/2 z-toast flex max-w-[calc(100%-32px)] -translate-x-1/2 items-center gap-3 rounded-[var(--radius-md)] border border-subtle bg-surface-raised px-3 py-2 text-[13px] text-primary shadow-panel"
    >
      <span role="alert" className="text-danger">{error}</span>
      <button type="button" data-debug-id="attention-error-dismiss" className="text-muted hover:text-primary" onClick={() => hiddenCards.acknowledgeError()}>Dismiss</button>
    </div>
  );
}
