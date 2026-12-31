/**
 * TerminalKeyBar — the touch key bar under a PTY terminal pane (REQ-KEYBAR-1..10).
 *
 * Gives phone and iPad users the keys mobile keyboards lack: Esc, Tab, Ctrl/Alt, arrows, paste and
 * a few optional extras. Every key group can be switched on or off in the Customize sheet; the
 * choice is saved per device (inputPreferencesSlice). Design: artifact art_18f65b61dd38f8f2 (v2).
 *
 * The bar never owns a transport. It hands bytes to `onInput`, which the pane wires to the same
 * sink xterm's `onData` uses, so streaming and polling panes behave identically. Keys typed on the
 * system keyboard while Ctrl/Alt is armed reach the pane through `term.onData`; the pane passes them
 * through `transformInput` (exposed on the ref) before sending.
 *
 * Bytes come from the pure module `terminalKeys.ts`; this file is the touch handling and sheets.
 */
import React, { forwardRef, useCallback, useEffect, useImperativeHandle, useRef, useState } from 'react';
import { shallowEqual, useDispatch, useSelector } from 'react-redux';
import {
  TERMINAL_KEY_GROUPS,
  MODIFIER_OFF,
  applyModifierToInput,
  consumeModifier,
  encodeKey,
  isModifierActive,
  tapModifier,
  type ModifierState,
  type TerminalKeyDef,
  type TerminalKeyGroup,
  type TerminalKeyGroupId,
  type TerminalModifier,
  type TerminalModifiers,
  type TerminalPaneKind,
} from './terminalKeys';
import {
  selectEnabledTerminalKeyGroups,
  selectTerminalKeyBarVisibility,
  selectUseExternalKeyboard,
  terminalKeyBarVisibilitySet,
  terminalKeyGroupToggled,
  terminalKeysReset,
  type InputPreferencesState,
} from '../../store/inputPreferencesSlice';
import { Toggle } from '../ui/primitives/Toggle';

/** Hold this long before a key starts repeating, then repeat at REPEAT_INTERVAL_MS (REQ-KEYBAR-7). */
export const REPEAT_DELAY_MS = 400;
export const REPEAT_INTERVAL_MS = 50;
/** A pointer that moves further than this is a swipe (scrolls the row) and sends nothing. */
export const TAP_SLOP_PX = 8;
/** Pastes longer than this, or with a line break, are confirmed first (REQ-KEYBAR-5). */
export const PASTE_CONFIRM_BYTES = 1024;

const CURSOR_KEY_INPUT = /^\x1b[[O][ABCDHF]$/;

export interface TerminalModes {
  /** xterm `term.modes.applicationCursorKeysMode`. */
  applicationCursor: boolean;
  /** xterm `term.modes.bracketedPasteMode`. */
  bracketedPaste: boolean;
}

export interface TerminalKeyBarHandle {
  /** Apply an armed Ctrl/Alt to system-keyboard input and release a one-shot modifier. */
  transformInput(data: string): string;
}

export interface TerminalKeyBarProps {
  paneKind: TerminalPaneKind;
  /** The pane's input sink (the one `term.onData` feeds). */
  onInput: (data: string) => void;
  /** Read live from xterm on every key, so mode switches by the app are honoured. */
  getTerminalModes: () => TerminalModes;
  /** Read-only, exited, vault-locked or not entitled: render nothing (REQ-KEYBAR-6). */
  hidden?: boolean;
  /** Test seam: device has a coarse pointer. Defaults to `matchMedia('(pointer: coarse)')`. */
  isTouchDevice?: boolean;
  debugId?: string;
}

type Sheet = null | 'customize' | { kind: 'paste'; text: string } | { kind: 'paste-manual' };

function useCoarsePointer(override: boolean | undefined): boolean {
  const query = typeof window !== 'undefined' && typeof window.matchMedia === 'function'
    ? window.matchMedia('(pointer: coarse)')
    : null;
  const [coarse, setCoarse] = useState(() => query?.matches ?? false);
  useEffect(() => {
    if (!query) return undefined;
    const onChange = () => setCoarse(query.matches);
    query.addEventListener?.('change', onChange);
    return () => query.removeEventListener?.('change', onChange);
  }, [query]);
  return override ?? coarse;
}

/** Convert pasted text to what a terminal expects: CR line endings, bracketed when the app asked. */
export function preparePaste(text: string, bracketed: boolean): string {
  const normalized = text.replace(/\r\n?|\n/g, '\r');
  return bracketed ? `\x1b[200~${normalized}\x1b[201~` : normalized;
}

export function pasteNeedsConfirm(text: string): boolean {
  return /[\r\n]/.test(text.replace(/[\r\n]+$/, '')) || new TextEncoder().encode(text).length > PASTE_CONFIRM_BYTES;
}

const KEY_BASE =
  'inline-flex h-9 min-w-[34px] shrink-0 select-none items-center justify-center rounded-md border px-2 ' +
  'text-xs font-medium transition-colors touch-manipulation';
const KEY_IDLE = 'border-strong bg-neutral-soft text-primary active:bg-surface-raised';
const KEY_ARMED = 'border-accent bg-accent-soft text-accent';
const KEY_LOCKED = 'border-accent bg-accent text-accent-fg';

interface PressHandlers {
  onPointerDown: (e: React.PointerEvent) => void;
  onPointerMove: (e: React.PointerEvent) => void;
  onPointerUp: (e: React.PointerEvent) => void;
  onPointerCancel: () => void;
  onPointerLeave: () => void;
  onMouseDown: (e: React.MouseEvent) => void;
}

/**
 * Tap-vs-swipe and hold-to-repeat for one key. A tap fires on release; holding past
 * REPEAT_DELAY_MS without moving fires and then repeats; moving past TAP_SLOP_PX cancels (swipe).
 * `preventDefault` on press keeps focus — and the system keyboard — on the terminal.
 */
function usePress(fire: () => void, repeats: boolean): PressHandlers {
  const state = useRef<{ x: number; y: number; moved: boolean; fired: boolean; delay?: ReturnType<typeof setTimeout>; interval?: ReturnType<typeof setInterval> } | null>(null);
  const fireRef = useRef(fire);
  fireRef.current = fire;

  const stop = useCallback(() => {
    const s = state.current;
    if (s?.delay) clearTimeout(s.delay);
    if (s?.interval) clearInterval(s.interval);
    state.current = null;
  }, []);
  useEffect(() => stop, [stop]);

  return {
    onMouseDown: (e) => e.preventDefault(),
    onPointerDown: (e) => {
      e.preventDefault();
      stop();
      const s = { x: e.clientX ?? 0, y: e.clientY ?? 0, moved: false, fired: false } as NonNullable<typeof state.current>;
      if (repeats) {
        s.delay = setTimeout(() => {
          if (!state.current || state.current.moved) return;
          state.current.fired = true;
          fireRef.current();
          state.current.interval = setInterval(() => fireRef.current(), REPEAT_INTERVAL_MS);
        }, REPEAT_DELAY_MS);
      }
      state.current = s;
    },
    onPointerMove: (e) => {
      const s = state.current;
      if (!s || s.moved) return;
      if (Math.abs((e.clientX ?? 0) - s.x) > TAP_SLOP_PX || Math.abs((e.clientY ?? 0) - s.y) > TAP_SLOP_PX) {
        s.moved = true;
        if (s.delay) clearTimeout(s.delay);
        if (s.interval) clearInterval(s.interval);
      }
    },
    onPointerUp: (e) => {
      e.preventDefault();
      const s = state.current;
      if (s && !s.moved && !s.fired) fireRef.current();
      stop();
    },
    onPointerCancel: stop,
    onPointerLeave: () => {
      // Leaving the key ends a repeat; a press that never fired is dropped (a swipe off the key).
      stop();
    },
  };
}

function BarKey({ label, ariaLabel, onFire, repeats = false, variant = 'idle', debugId, pressed }: {
  label: string;
  ariaLabel: string;
  onFire: () => void;
  repeats?: boolean;
  variant?: 'idle' | 'armed' | 'locked' | 'ghost';
  debugId: string;
  pressed?: boolean;
}) {
  const press = usePress(onFire, repeats);
  const tone = variant === 'armed' ? KEY_ARMED : variant === 'locked' ? KEY_LOCKED : variant === 'ghost'
    ? 'border-strong bg-transparent text-muted' : KEY_IDLE;
  return (
    <button
      type="button"
      tabIndex={-1}
      aria-label={ariaLabel}
      aria-pressed={pressed}
      data-debug-id={debugId}
      className={`${KEY_BASE} ${tone}`}
      {...press}
      // Keyboard and assistive-tech activation (no pointer events): fire on click with detail 0.
      onClick={(e) => { if (e.detail === 0) onFire(); }}
    >
      {label}
    </button>
  );
}

export const TerminalKeyBar = forwardRef<TerminalKeyBarHandle, TerminalKeyBarProps>(function TerminalKeyBar(
  { paneKind, onInput, getTerminalModes, hidden = false, isTouchDevice, debugId = 'terminal-key-bar' },
  ref,
) {
  const dispatch = useDispatch();
  const enabled = useSelector(
    (state: { inputPreferences?: InputPreferencesState }) => selectEnabledTerminalKeyGroups(state, paneKind),
    shallowEqual,
  );
  const visibilityOverride = useSelector(selectTerminalKeyBarVisibility);
  const coarse = useCoarsePointer(isTouchDevice);
  const visible = visibilityOverride ?? coarse;
  // REQ-KEYBAR-9: with the device's "external keyboard" setting on, the bar starts as a compact
  // pill; tapping it expands the full row for this pane until collapsed again.
  const useExternalKeyboard = useSelector(selectUseExternalKeyboard);
  const [pillExpanded, setPillExpanded] = useState(false);
  const compact = useExternalKeyboard && !pillExpanded;

  const [ctrl, setCtrl] = useState<ModifierState>(MODIFIER_OFF);
  const [alt, setAlt] = useState<ModifierState>(MODIFIER_OFF);
  const ctrlRef = useRef(ctrl);
  const altRef = useRef(alt);
  ctrlRef.current = ctrl;
  altRef.current = alt;
  const [sheet, setSheet] = useState<Sheet>(null);
  // Fade the scrolling part's right edge while keys are hidden beyond it, so it reads as scrollable.
  const scrollRef = useRef<HTMLDivElement | null>(null);
  const [moreToRight, setMoreToRight] = useState(false);
  const measureScroll = useCallback(() => {
    const el = scrollRef.current;
    setMoreToRight(Boolean(el && el.scrollLeft + el.clientWidth < el.scrollWidth - 1));
  }, []);
  const [manualText, setManualText] = useState('');
  const [bracketed, setBracketed] = useState(true);

  const onInputRef = useRef(onInput);
  onInputRef.current = onInput;
  const modesRef = useRef(getTerminalModes);
  modesRef.current = getTerminalModes;

  const currentModifiers = (): TerminalModifiers => ({
    ctrl: isModifierActive(ctrlRef.current),
    alt: isModifierActive(altRef.current),
  });

  const consumeModifiers = () => {
    const nextCtrl = consumeModifier(ctrlRef.current);
    const nextAlt = consumeModifier(altRef.current);
    ctrlRef.current = nextCtrl;
    altRef.current = nextAlt;
    setCtrl(nextCtrl);
    setAlt(nextAlt);
  };

  // A hidden, disabled or collapsed (pill) bar must not leave a modifier armed for the system
  // keyboard: nothing on screen would show it. The ref makes transformInput ignore modifiers at
  // once, before the effect below has cleared them.
  const active = visible && !hidden && !compact;
  const activeRef = useRef(active);
  activeRef.current = active;

  useEffect(() => {
    const el = scrollRef.current;
    if (!el) return undefined;
    measureScroll();
    if (typeof ResizeObserver === 'undefined') return undefined;
    const observer = new ResizeObserver(measureScroll);
    observer.observe(el);
    return () => observer.disconnect();
  }, [measureScroll, active, enabled]);
  useEffect(() => {
    if (!active) {
      ctrlRef.current = MODIFIER_OFF;
      altRef.current = MODIFIER_OFF;
      setCtrl(MODIFIER_OFF);
      setAlt(MODIFIER_OFF);
      setSheet(null);
    }
  }, [active]);

  useImperativeHandle(ref, () => ({
    transformInput(data: string) {
      if (!activeRef.current) return data;
      const mods = { ctrl: isModifierActive(ctrlRef.current), alt: isModifierActive(altRef.current) };
      if (!data || (!mods.ctrl && !mods.alt)) return data;
      // xterm also emits its own replies (device attributes, cursor reports) through onData; leave
      // escape sequences other than a cursor key alone and keep the modifier for the next keystroke.
      if (data.startsWith('\x1b') && !CURSOR_KEY_INPUT.test(data)) return data;
      const out = applyModifierToInput(data, mods);
      consumeModifiers();
      return out;
    },
  }), []);

  const sendKey = (key: TerminalKeyDef) => {
    const bytes = encodeKey(key.id, currentModifiers(), { applicationCursor: modesRef.current().applicationCursor });
    consumeModifiers();
    onInputRef.current(bytes);
  };

  const tap = (modifier: TerminalModifier) => {
    const now = Date.now();
    if (modifier === 'ctrl') {
      ctrlRef.current = tapModifier(ctrlRef.current, now);
      setCtrl(ctrlRef.current);
    } else {
      altRef.current = tapModifier(altRef.current, now);
      setAlt(altRef.current);
    }
  };

  const sendPaste = (text: string, useBracketed: boolean) => {
    if (!text) return;
    onInputRef.current(preparePaste(text, useBracketed && modesRef.current().bracketedPaste));
  };

  const startPaste = () => {
    const clipboard = typeof navigator !== 'undefined' ? navigator.clipboard : undefined;
    if (!clipboard?.readText) {
      setManualText('');
      setSheet({ kind: 'paste-manual' });
      return;
    }
    clipboard.readText().then(
      (text) => {
        if (!text) return;
        if (pasteNeedsConfirm(text)) {
          setBracketed(true);
          setSheet({ kind: 'paste', text });
        } else {
          sendPaste(text, true);
        }
      },
      () => {
        setManualText('');
        setSheet({ kind: 'paste-manual' });
      },
    );
  };

  if (hidden) return null;

  if (!visible) {
    // Only touch devices get the floating toggle back; desktop keeps the bar out of the way.
    if (!coarse) return null;
    return (
      <div className="flex shrink-0 justify-end border-t border-subtle bg-canvas px-2 py-1">
        <button
          type="button"
          tabIndex={-1}
          data-debug-id={`${debugId}-show`}
          aria-label="Show terminal keys"
          onMouseDown={(e) => e.preventDefault()}
          onClick={() => dispatch(terminalKeyBarVisibilitySet(true))}
          className="inline-flex h-7 items-center gap-1 rounded-pill border border-strong px-3 text-xs text-muted"
        >
          ⌨ Keys
        </button>
      </div>
    );
  }

  if (compact) {
    return (
      <div className="flex shrink-0 justify-end border-t border-subtle bg-canvas px-2 py-1">
        <button
          type="button"
          tabIndex={-1}
          data-debug-id={`${debugId}-pill`}
          aria-label="Expand terminal keys"
          onMouseDown={(e) => e.preventDefault()}
          onClick={() => setPillExpanded(true)}
          className="inline-flex h-7 items-center gap-1 rounded-pill border border-strong px-3 text-xs text-muted"
        >
          ⌨ Esc · Ctrl · ⎘ · ↑↓
        </button>
      </div>
    );
  }

  const groups = TERMINAL_KEY_GROUPS.filter((g) => enabled.includes(g.id));
  const scrolling = groups.filter((g) => g.id !== 'arrows');
  const arrows = groups.find((g) => g.id === 'arrows');

  const renderGroup = (group: TerminalKeyGroup) => {
    if (group.kind === 'modifier') {
      const state = group.id === 'ctrl' ? ctrl : alt;
      return (
        <BarKey
          key={group.id}
          label={group.label}
          ariaLabel={`${group.label} modifier${state.phase === 'off' ? '' : state.phase === 'armed' ? ', armed' : ', locked'}`}
          pressed={state.phase !== 'off'}
          variant={state.phase === 'off' ? 'idle' : state.phase}
          debugId={`${debugId}-key-${group.id}`}
          onFire={() => tap(group.id as TerminalModifier)}
        />
      );
    }
    if (group.kind === 'paste') {
      return (
        <BarKey key={group.id} label="Paste" ariaLabel="Paste" debugId={`${debugId}-key-paste`} onFire={startPaste} />
      );
    }
    return group.keys.map((k) => (
      <BarKey
        key={k.id}
        label={k.label}
        ariaLabel={k.ariaLabel}
        repeats={k.repeats}
        debugId={`${debugId}-key-${k.id}`}
        onFire={() => sendKey(k)}
      />
    ));
  };

  return (
    <>
      <div
        role="toolbar"
        aria-label="Terminal keys"
        data-debug-id={debugId}
        className="flex shrink-0 items-center gap-1.5 border-t border-strong bg-surface-raised px-1.5 py-1.5"
      >
        <div
          ref={scrollRef}
          onScroll={measureScroll}
          data-debug-id={`${debugId}-scroll`}
          data-more-to-right={moreToRight ? 'true' : undefined}
          className={`flex min-w-0 flex-1 items-center gap-1.5 overflow-x-auto [scrollbar-width:none] ${
            moreToRight ? '[mask-image:linear-gradient(to_right,black_calc(100%-28px),transparent)]' : ''
          }`}
        >
          {scrolling.map(renderGroup)}
        </div>
        {arrows ? <div className="flex shrink-0 items-center gap-1">{renderGroup(arrows)}</div> : null}
        {useExternalKeyboard ? (
          <BarKey
            label="⌄"
            ariaLabel="Collapse terminal keys"
            variant="ghost"
            debugId={`${debugId}-collapse`}
            onFire={() => setPillExpanded(false)}
          />
        ) : null}
        <BarKey
          label="⋯"
          ariaLabel="Customize terminal keys"
          variant="ghost"
          debugId={`${debugId}-more`}
          onFire={() => setSheet('customize')}
        />
      </div>

      {sheet ? (
        <div
          className="absolute inset-0 z-30 flex items-end bg-canvas/70"
          data-debug-id={`${debugId}-scrim`}
          onClick={(e) => { if (e.target === e.currentTarget) setSheet(null); }}
        >
          <div className="max-h-full w-full overflow-y-auto rounded-t-xl border-t border-strong bg-surface-overlay p-3 text-sm text-primary">
            {sheet === 'customize' ? (
              <CustomizeSheet
                paneKind={paneKind}
                enabled={enabled}
                debugId={`${debugId}-customize`}
                onToggle={(group, on) => dispatch(terminalKeyGroupToggled({ paneKind, group, enabled: on }))}
                onReset={() => dispatch(terminalKeysReset(paneKind))}
                onHide={() => { dispatch(terminalKeyBarVisibilitySet(false)); setSheet(null); }}
                onDone={() => setSheet(null)}
              />
            ) : sheet.kind === 'paste' ? (
              <div data-debug-id={`${debugId}-paste-confirm`}>
                <h4 className="mb-1 text-sm font-semibold">
                  Paste {sheet.text.split(/\r\n?|\n/).length} lines?
                </h4>
                <p className="mb-2 text-xs text-muted">Each line may run as a command unless the program supports bracketed paste.</p>
                <pre className="mb-2 max-h-40 overflow-auto rounded-md border border-strong bg-canvas p-2 font-mono text-xs">{sheet.text}</pre>
                {getTerminalModes().bracketedPaste ? (
                  <label className="mb-3 flex items-center gap-2 text-xs text-muted">
                    <input
                      type="checkbox"
                      checked={bracketed}
                      onChange={(e) => setBracketed(e.target.checked)}
                      data-debug-id={`${debugId}-paste-bracketed`}
                    />
                    Send as one bracketed paste
                  </label>
                ) : null}
                <div className="flex justify-end gap-2">
                  <button type="button" className="h-9 rounded-md bg-neutral-soft px-3" onClick={() => setSheet(null)}>Cancel</button>
                  <button
                    type="button"
                    data-debug-id={`${debugId}-paste-send`}
                    className="h-9 rounded-md bg-accent px-3 text-accent-fg"
                    onClick={() => { sendPaste(sheet.text, bracketed); setSheet(null); }}
                  >
                    Paste
                  </button>
                </div>
              </div>
            ) : (
              <div data-debug-id={`${debugId}-paste-manual`}>
                <h4 className="mb-1 text-sm font-semibold">Paste into the terminal</h4>
                <p className="mb-2 text-xs text-muted">The browser did not allow reading the clipboard. Long-press below, choose Paste, then Send.</p>
                <textarea
                  value={manualText}
                  onChange={(e) => setManualText(e.target.value)}
                  rows={4}
                  aria-label="Text to paste"
                  className="mb-2 w-full rounded-md border border-strong bg-canvas p-2 font-mono text-xs text-primary"
                />
                <div className="flex justify-end gap-2">
                  <button type="button" className="h-9 rounded-md bg-neutral-soft px-3" onClick={() => setSheet(null)}>Cancel</button>
                  <button
                    type="button"
                    data-debug-id={`${debugId}-paste-manual-send`}
                    disabled={!manualText}
                    className="h-9 rounded-md bg-accent px-3 text-accent-fg disabled:opacity-50"
                    onClick={() => { sendPaste(manualText, true); setSheet(null); }}
                  >
                    Send
                  </button>
                </div>
              </div>
            )}
          </div>
        </div>
      ) : null}
    </>
  );
});

function CustomizeSheet({ paneKind, enabled, debugId, onToggle, onReset, onHide, onDone }: {
  paneKind: TerminalPaneKind;
  enabled: TerminalKeyGroupId[];
  debugId: string;
  onToggle: (group: TerminalKeyGroupId, on: boolean) => void;
  onReset: () => void;
  onHide: () => void;
  onDone: () => void;
}) {
  const defaults = TERMINAL_KEY_GROUPS.filter((g) => g.defaultOn.includes(paneKind));
  const extras = TERMINAL_KEY_GROUPS.filter((g) => !g.defaultOn.includes(paneKind));
  const row = (g: TerminalKeyGroup) => (
    <li key={g.id} className="flex items-center gap-2.5 border-b border-subtle px-2.5 py-2 last:border-b-0">
      <span className="inline-flex min-w-[46px] justify-center rounded-md border border-strong bg-neutral-soft px-1.5 font-mono text-xs">{g.label}</span>
      <span id={`${debugId}-${g.id}-label`} className="min-w-0 flex-1 text-xs">{g.description}</span>
      <Toggle
        size="sm"
        checked={enabled.includes(g.id)}
        onChange={(on: boolean) => onToggle(g.id, on)}
        aria-labelledby={`${debugId}-${g.id}-label`}
        data-debug-id={`${debugId}-toggle-${g.id}`}
      />
    </li>
  );
  return (
    <div data-debug-id={debugId}>
      <div className="mb-2 flex items-center justify-between">
        <h4 className="text-sm font-semibold">Customize keys</h4>
        <button type="button" className="text-xs text-accent" onClick={onDone} data-debug-id={`${debugId}-done`}>Done</button>
      </div>
      <p className="mb-1 px-0.5 text-[11px] font-semibold uppercase tracking-wide text-faint">Default keys</p>
      <ul className="mb-3 overflow-hidden rounded-lg border border-strong bg-surface-raised">{defaults.map(row)}</ul>
      <p className="mb-1 px-0.5 text-[11px] font-semibold uppercase tracking-wide text-faint">Extras</p>
      <ul className="mb-3 overflow-hidden rounded-lg border border-strong bg-surface-raised">{extras.map(row)}</ul>
      <div className="flex items-center justify-between text-xs">
        <button type="button" className="text-muted" onClick={onReset} data-debug-id={`${debugId}-reset`}>Reset to defaults</button>
        <button type="button" className="text-muted" onClick={onHide} data-debug-id={`${debugId}-hide`}>Hide key bar</button>
      </div>
      <p className="mt-2 text-[11px] text-faint">Saved on this device.</p>
    </div>
  );
}

export default TerminalKeyBar;
