// REQ-KEYBAR-2/3/4 — the touch key bar's key catalogue and byte encoding.
//
// Pure functions only (no React, no DOM) so every key, modifier and cursor mode is unit-testable.
// The component (TerminalKeyBar) renders the catalogue and sends what `encodeKey` returns through
// the pane's existing input sink; keys typed on the system keyboard while Ctrl/Alt is armed go
// through `applyModifierToInput`.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_terminal_keys_test.ts

export type TerminalPaneKind = 'shell' | 'agent';

/** A key that sends bytes. Modifiers and Paste are handled by the component, not encoded here. */
export type TerminalKeyId =
  | 'esc'
  | 'tab'
  | 'shiftTab'
  | 'ctrlC'
  | 'left'
  | 'up'
  | 'down'
  | 'right'
  | 'home'
  | 'end'
  | 'pageUp'
  | 'pageDown'
  | 'pipe'
  | 'tilde'
  | 'slash';

/** What one switch in "Customize keys" turns on or off. Some groups hold several keys. */
export type TerminalKeyGroupId =
  | 'esc'
  | 'tab'
  | 'ctrl'
  | 'paste'
  | 'arrows'
  | 'shiftTab'
  | 'ctrlC'
  | 'alt'
  | 'homeEnd'
  | 'pageUpDown'
  | 'symbols';

export type TerminalKeyGroupKind = 'keys' | 'modifier' | 'paste';

export interface TerminalKeyDef {
  id: TerminalKeyId;
  label: string;
  /** Accessible name, e.g. "Arrow left". */
  ariaLabel: string;
  /** Held keys repeat (REQ-KEYBAR-7). */
  repeats?: boolean;
}

export interface TerminalKeyGroup {
  id: TerminalKeyGroupId;
  kind: TerminalKeyGroupKind;
  /** Label in the Customize sheet. */
  label: string;
  description: string;
  keys: TerminalKeyDef[];
  /** Pane kinds where this group is on by default. */
  defaultOn: TerminalPaneKind[];
}

export type TerminalModifier = 'ctrl' | 'alt';

export interface TerminalModifiers {
  ctrl: boolean;
  alt: boolean;
}

export const NO_MODIFIERS: TerminalModifiers = Object.freeze({ ctrl: false, alt: false });

const BOTH: TerminalPaneKind[] = ['shell', 'agent'];

/** Order here is the order on the bar and in the Customize sheet (defaults first, then extras). */
export const TERMINAL_KEY_GROUPS: readonly TerminalKeyGroup[] = Object.freeze([
  { id: 'esc', kind: 'keys', label: 'Esc', description: 'Escape', defaultOn: BOTH,
    keys: [{ id: 'esc', label: 'Esc', ariaLabel: 'Escape' }] },
  { id: 'tab', kind: 'keys', label: 'Tab', description: 'Tab / completion', defaultOn: BOTH,
    keys: [{ id: 'tab', label: 'Tab', ariaLabel: 'Tab' }] },
  { id: 'ctrl', kind: 'modifier', label: 'Ctrl', description: 'Modifier for next key', defaultOn: BOTH, keys: [] },
  { id: 'paste', kind: 'paste', label: 'Paste', description: 'Paste clipboard', defaultOn: BOTH, keys: [] },
  { id: 'arrows', kind: 'keys', label: '←↑↓→', description: 'Arrows', defaultOn: BOTH,
    keys: [
      { id: 'left', label: '←', ariaLabel: 'Arrow left', repeats: true },
      { id: 'up', label: '↑', ariaLabel: 'Arrow up', repeats: true },
      { id: 'down', label: '↓', ariaLabel: 'Arrow down', repeats: true },
      { id: 'right', label: '→', ariaLabel: 'Arrow right', repeats: true },
    ] },
  { id: 'shiftTab', kind: 'keys', label: '⇧Tab', description: 'Shift+Tab: cycles modes in Claude Code, back-tab in forms', defaultOn: ['agent'],
    keys: [{ id: 'shiftTab', label: '⇧Tab', ariaLabel: 'Shift Tab' }] },
  { id: 'ctrlC', kind: 'keys', label: '^C', description: 'Interrupt in one tap', defaultOn: [],
    keys: [{ id: 'ctrlC', label: '^C', ariaLabel: 'Control C' }] },
  { id: 'alt', kind: 'modifier', label: 'Alt', description: 'Modifier (Alt+B/F word jumps)', defaultOn: [], keys: [] },
  { id: 'homeEnd', kind: 'keys', label: 'Home End', description: 'Line start / end', defaultOn: [],
    keys: [
      { id: 'home', label: 'Home', ariaLabel: 'Home' },
      { id: 'end', label: 'End', ariaLabel: 'End' },
    ] },
  { id: 'pageUpDown', kind: 'keys', label: 'PgUp PgDn', description: 'Page through less, vim, htop', defaultOn: [],
    keys: [
      { id: 'pageUp', label: 'PgUp', ariaLabel: 'Page up', repeats: true },
      { id: 'pageDown', label: 'PgDn', ariaLabel: 'Page down', repeats: true },
    ] },
  { id: 'symbols', kind: 'keys', label: '| ~ /', description: 'Hard-to-reach symbols', defaultOn: [],
    keys: [
      { id: 'pipe', label: '|', ariaLabel: 'Pipe' },
      { id: 'tilde', label: '~', ariaLabel: 'Tilde' },
      { id: 'slash', label: '/', ariaLabel: 'Slash' },
    ] },
] as TerminalKeyGroup[]);

const GROUP_IDS = new Set<string>(TERMINAL_KEY_GROUPS.map((g) => g.id));

export function isTerminalKeyGroupId(value: unknown): value is TerminalKeyGroupId {
  return typeof value === 'string' && GROUP_IDS.has(value);
}

/** Groups on by default for a pane kind, in catalogue order. */
export function defaultEnabledGroups(kind: TerminalPaneKind): TerminalKeyGroupId[] {
  return TERMINAL_KEY_GROUPS.filter((g) => g.defaultOn.includes(kind)).map((g) => g.id);
}

/**
 * The enabled groups for a pane kind: the saved list (unknown ids dropped, catalogue order kept)
 * or the defaults when nothing valid was saved. An explicitly saved EMPTY list means "all off".
 */
export function resolveEnabledGroups(kind: TerminalPaneKind, saved: readonly unknown[] | undefined): TerminalKeyGroupId[] {
  if (!Array.isArray(saved)) return defaultEnabledGroups(kind);
  const wanted = new Set(saved.filter(isTerminalKeyGroupId));
  return TERMINAL_KEY_GROUPS.filter((g) => wanted.has(g.id)).map((g) => g.id);
}

// ---------------------------------------------------------------------------------------------
// Encoding
// ---------------------------------------------------------------------------------------------

const ESC = '\x1b';

/** xterm modifier parameter: 1 + Shift(1) + Alt(2) + Ctrl(4). */
function modifierParam(mods: TerminalModifiers, shift = false): number {
  return 1 + (shift ? 1 : 0) + (mods.alt ? 2 : 0) + (mods.ctrl ? 4 : 0);
}

const CURSOR_FINAL: Partial<Record<TerminalKeyId, string>> = {
  up: 'A',
  down: 'B',
  right: 'C',
  left: 'D',
  home: 'H',
  end: 'F',
};

const TILDE_CODE: Partial<Record<TerminalKeyId, number>> = {
  pageUp: 5,
  pageDown: 6,
};

const LITERAL: Partial<Record<TerminalKeyId, string>> = {
  pipe: '|',
  tilde: '~',
  slash: '/',
};

export interface EncodeOptions {
  /** xterm `term.modes.applicationCursorKeysMode` (DECCKM). */
  applicationCursor?: boolean;
}

/**
 * Bytes for a bar key with the given modifiers (REQ-KEYBAR-3/4).
 *
 * - Arrows / Home / End: `ESC [ X`, or `ESC O X` in application-cursor mode; with a modifier the
 *   xterm form `ESC [ 1 ; m X` (the modifier form wins over application-cursor mode, as in xterm).
 * - PgUp / PgDn: `ESC [ 5 ~` / `ESC [ 6 ~`, with a modifier `ESC [ 5 ; m ~`.
 * - Literal characters go through the same Ctrl/Alt rules as the system keyboard.
 */
export function encodeKey(key: TerminalKeyId, mods: TerminalModifiers = NO_MODIFIERS, opts: EncodeOptions = {}): string {
  const hasMods = mods.ctrl || mods.alt;

  const cursorFinal = CURSOR_FINAL[key];
  if (cursorFinal) {
    if (hasMods) return `${ESC}[1;${modifierParam(mods)}${cursorFinal}`;
    return opts.applicationCursor ? `${ESC}O${cursorFinal}` : `${ESC}[${cursorFinal}`;
  }

  const tildeCode = TILDE_CODE[key];
  if (tildeCode !== undefined) {
    return hasMods ? `${ESC}[${tildeCode};${modifierParam(mods)}~` : `${ESC}[${tildeCode}~`;
  }

  const literal = LITERAL[key];
  if (literal !== undefined) return applyModifierToInput(literal, mods);

  const altPrefix = mods.alt ? ESC : '';
  switch (key) {
    case 'esc':
      return altPrefix + ESC;
    case 'tab':
      return altPrefix + '\t';
    case 'shiftTab':
      return `${ESC}[Z`;
    case 'ctrlC':
      return altPrefix + '\x03';
    default: {
      const exhaustive: never = key as never;
      throw new Error(`unknown terminal key: ${String(exhaustive)}`);
    }
  }
}

/** Ctrl + one character → control byte, or null when Ctrl has no meaning for it. */
export function controlCharFor(ch: string): string | null {
  if (ch.length !== 1) return null;
  const code = ch.charCodeAt(0);
  // a-z / A-Z → 0x01-0x1a
  if ((code >= 0x61 && code <= 0x7a) || (code >= 0x41 && code <= 0x5a)) {
    return String.fromCharCode(code & 0x1f);
  }
  switch (ch) {
    case '@':
    case ' ':
    case '2':
      return '\x00';
    case '[':
    case '3':
      return '\x1b';
    case '\\':
    case '4':
      return '\x1c';
    case ']':
    case '5':
      return '\x1d';
    case '^':
    case '6':
      return '\x1e';
    case '_':
    case '-':
    case '7':
      return '\x1f';
    case '?':
    case '8':
      return '\x7f';
    default:
      return null;
  }
}

/** A cursor key as the system/hardware keyboard sends it: ESC [ X or ESC O X. */
const CURSOR_INPUT = /^\x1b[[O]([ABCDHF])$/;

/**
 * Apply armed Ctrl/Alt to input that came from the system keyboard (xterm `onData`).
 *
 * The modifier applies to the FIRST character (one keystroke); anything after it (autocorrect or an
 * IME can deliver several characters at once) is passed through unchanged. A bare cursor sequence
 * is rewritten to its xterm modifier form. Characters Ctrl has no meaning for are sent unchanged
 * (with the Alt prefix if Alt is armed).
 */
export function applyModifierToInput(data: string, mods: TerminalModifiers): string {
  if (!data || (!mods.ctrl && !mods.alt)) return data;

  const cursor = CURSOR_INPUT.exec(data);
  if (cursor) return `${ESC}[1;${modifierParam(mods)}${cursor[1]}`;

  const first = String.fromCodePoint(data.codePointAt(0)!);
  const rest = data.slice(first.length);
  let out = first;
  if (mods.ctrl) out = controlCharFor(first) ?? first;
  if (mods.alt) out = ESC + out;
  return out + rest;
}

// ---------------------------------------------------------------------------------------------
// Modifier state machine (REQ-KEYBAR-4): tap = armed for one key, double-tap = locked, tap = off.
// ---------------------------------------------------------------------------------------------

export type ModifierPhase = 'off' | 'armed' | 'locked';

export interface ModifierState {
  phase: ModifierPhase;
  /** When it was last armed (ms), to recognise a double-tap. */
  armedAt: number;
}

export const MODIFIER_OFF: ModifierState = Object.freeze({ phase: 'off', armedAt: 0 });

/** Two taps closer together than this lock the modifier. */
export const DOUBLE_TAP_MS = 350;

export function tapModifier(state: ModifierState, now: number): ModifierState {
  switch (state.phase) {
    case 'off':
      return { phase: 'armed', armedAt: now };
    case 'armed':
      return now - state.armedAt <= DOUBLE_TAP_MS ? { phase: 'locked', armedAt: state.armedAt } : MODIFIER_OFF;
    case 'locked':
      return MODIFIER_OFF;
  }
}

/** After a key was sent with the modifier: an armed modifier releases, a locked one stays. */
export function consumeModifier(state: ModifierState): ModifierState {
  return state.phase === 'armed' ? MODIFIER_OFF : state;
}

export function isModifierActive(state: ModifierState): boolean {
  return state.phase !== 'off';
}
