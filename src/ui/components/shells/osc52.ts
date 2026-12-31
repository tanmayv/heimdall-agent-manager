// OSC 52 — a program in the PTY (tmux, vim/neovim, Claude Code, …) asking the terminal to put text
// on the client's clipboard: ESC ] 52 ; <selection> ; <base64 payload> (BEL | ST).
//
// Only SET requests are honoured. A read/query (`?`) is never answered — answering would send the
// user's clipboard to whatever runs in the PTY — and an empty payload (a "clear") is ignored so a
// program cannot wipe the device clipboard. Pure functions; the panes wire them to xterm with
// `term.registerOscHandler(OSC52_IDENT, …)`.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_osc52_test.ts

export const OSC52_IDENT = 52;

/** Largest decoded text that is copied (1 MiB); bigger requests are dropped. */
export const MAX_OSC52_BYTES = 1024 * 1024;

export type Osc52Request =
  | { kind: 'set'; text: string }
  | { kind: 'query' }
  | { kind: 'clear' }
  | { kind: 'too_large'; bytes: number }
  | { kind: 'invalid' };

const SELECTION = /^[cpqs0-7]*$/;
const BASE64 = /^[A-Za-z0-9+/]*={0,2}$/;

/**
 * Classify the data xterm hands an OSC 52 handler (everything after `52;`).
 * The decoded size is checked from the base64 length BEFORE decoding, so an oversized
 * payload never allocates its decoded copy.
 */
export function parseOsc52(data: string): Osc52Request {
  const sep = data.indexOf(';');
  if (sep < 0) return { kind: 'invalid' };
  const selection = data.slice(0, sep);
  const payload = data.slice(sep + 1).replace(/\s+/g, '');
  if (!SELECTION.test(selection)) return { kind: 'invalid' };
  if (payload === '?') return { kind: 'query' };
  if (payload === '') return { kind: 'clear' };
  if (!BASE64.test(payload)) return { kind: 'invalid' };

  const padding = payload.endsWith('==') ? 2 : payload.endsWith('=') ? 1 : 0;
  const decodedBytes = Math.floor((payload.length * 3) / 4) - padding;
  if (decodedBytes > MAX_OSC52_BYTES) return { kind: 'too_large', bytes: decodedBytes };

  try {
    const binary = atob(payload);
    const bytes = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
    return { kind: 'set', text: new TextDecoder('utf-8', { fatal: true }).decode(bytes) };
  } catch {
    // Bad base64 length or not UTF-8.
    return { kind: 'invalid' };
  }
}

export interface Osc52HandlerOptions {
  /** Called with the text of every honoured set request. */
  onCopy: (text: string) => void;
  /** True when requests must be dropped: replayed history (old copies must not fire again) or a read-only viewer. */
  shouldIgnore?: () => boolean;
}

/**
 * The callback to register with `term.registerOscHandler(OSC52_IDENT, …)`. It always returns
 * true so xterm treats every OSC 52 as handled, whatever we decided to do with it.
 */
export function createOsc52Handler({ onCopy, shouldIgnore }: Osc52HandlerOptions): (data: string) => boolean {
  return (data: string) => {
    if (shouldIgnore?.()) return true;
    const request = parseOsc52(data);
    if (request.kind === 'set') onCopy(request.text);
    return true;
  };
}
