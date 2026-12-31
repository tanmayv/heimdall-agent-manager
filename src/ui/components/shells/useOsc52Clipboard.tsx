/**
 * useOsc52Clipboard — puts text a PTY program copied (OSC 52, see osc52.ts) on the device clipboard.
 *
 * Desktop browsers usually allow `navigator.clipboard.writeText` while the page has focus. iOS and
 * iPadOS Safari refuse a write that is not inside a user gesture, so when the write is refused the
 * pane shows a small "Copy" bar: one tap performs the write from a real gesture. A successful copy
 * shows a short "Copied" note. Only the latest pending copy is kept.
 */
import React, { useCallback, useEffect, useRef, useState } from 'react';

/** How long the "Copied" note stays up. */
export const COPIED_NOTE_MS = 1500;

/** Write text to the clipboard: async Clipboard API first, then the legacy execCommand path. */
export async function writeClipboardText(text: string): Promise<void> {
  const clipboard = typeof navigator !== 'undefined' ? navigator.clipboard : undefined;
  if (clipboard?.writeText) {
    try {
      await clipboard.writeText(text);
      return;
    } catch {
      // Fall through to the legacy path, which iOS still honours inside a tap.
    }
  }
  if (typeof document === 'undefined' || typeof document.execCommand !== 'function') {
    throw new Error('clipboard unavailable');
  }
  const area = document.createElement('textarea');
  area.value = text;
  area.setAttribute('readonly', '');
  area.style.position = 'fixed';
  area.style.opacity = '0';
  document.body.appendChild(area);
  try {
    area.select();
    if (!document.execCommand('copy')) throw new Error('copy refused');
  } finally {
    area.remove();
  }
}

export interface Osc52Clipboard {
  /** Hand this to the OSC 52 handler. */
  copy: (text: string) => void;
  /** Render inside the pane's `relative` container. */
  prompt: React.ReactNode;
}

export function useOsc52Clipboard(debugId: string): Osc52Clipboard {
  const [pending, setPending] = useState<string | null>(null);
  const [copied, setCopied] = useState(false);
  const noteTimer = useRef<ReturnType<typeof setTimeout> | null>(null);
  const mounted = useRef(true);

  useEffect(() => () => {
    mounted.current = false;
    if (noteTimer.current) clearTimeout(noteTimer.current);
  }, []);

  const showCopied = useCallback(() => {
    if (!mounted.current) return;
    setPending(null);
    setCopied(true);
    if (noteTimer.current) clearTimeout(noteTimer.current);
    noteTimer.current = setTimeout(() => { if (mounted.current) setCopied(false); }, COPIED_NOTE_MS);
  }, []);

  const copy = useCallback((text: string) => {
    // Without a gesture only the async API can succeed; execCommand would be refused anyway.
    const clipboard = typeof navigator !== 'undefined' ? navigator.clipboard : undefined;
    if (!clipboard?.writeText) {
      setPending(text);
      return;
    }
    clipboard.writeText(text).then(showCopied, () => { if (mounted.current) setPending(text); });
  }, [showCopied]);

  const copyFromTap = useCallback(() => {
    if (pending === null) return;
    writeClipboardText(pending).then(showCopied, () => { /* keep the bar so the user can retry */ });
  }, [pending, showCopied]);

  let prompt: React.ReactNode = null;
  if (pending !== null) {
    const chars = Array.from(pending).length;
    prompt = (
      <div
        role="status"
        data-debug-id={`${debugId}-copy-prompt`}
        className="absolute inset-x-2 top-2 z-20 flex items-center gap-2 rounded-lg border border-strong bg-surface-overlay px-3 py-2 text-xs text-primary shadow-lg"
      >
        <span className="min-w-0 flex-1 truncate">
          Terminal copied {chars} character{chars === 1 ? '' : 's'}
        </span>
        <button
          type="button"
          data-debug-id={`${debugId}-copy-prompt-copy`}
          onClick={copyFromTap}
          className="h-8 rounded-md bg-accent px-3 font-medium text-accent-fg"
        >
          Copy
        </button>
        <button
          type="button"
          aria-label="Dismiss"
          data-debug-id={`${debugId}-copy-prompt-dismiss`}
          onClick={() => setPending(null)}
          className="h-8 rounded-md px-2 text-muted"
        >
          ✕
        </button>
      </div>
    );
  } else if (copied) {
    prompt = (
      <div
        role="status"
        data-debug-id={`${debugId}-copied`}
        className="pointer-events-none absolute right-2 top-2 z-20 rounded-pill border border-strong bg-surface-overlay px-3 py-1 text-xs text-muted"
      >
        Copied to clipboard
      </div>
    );
  }

  return { copy, prompt };
}
