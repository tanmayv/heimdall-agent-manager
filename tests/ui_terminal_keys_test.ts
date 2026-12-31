// REQ-KEYBAR-2/3/4 — touch key bar: key encoding, modifier state machine and per-device preferences.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_terminal_keys_test.ts

import './helpers/vaultEndpointHarness.ts';
import { after, test } from 'node:test';
import assert from 'node:assert/strict';
import { JSDOM } from 'jsdom';
import { configureStore } from '@reduxjs/toolkit';

const dom = new JSDOM('<!doctype html><html><body></body></html>', { url: 'https://heimdall.test/' });
Object.assign(globalThis, { window: dom.window });
after(() => dom.window.close());

const {
  TERMINAL_KEY_GROUPS,
  DOUBLE_TAP_MS,
  MODIFIER_OFF,
  NO_MODIFIERS,
  applyModifierToInput,
  consumeModifier,
  controlCharFor,
  defaultEnabledGroups,
  encodeKey,
  resolveEnabledGroups,
  tapModifier,
} = await import('../src/ui/components/shells/terminalKeys.ts');
const {
  default: inputPreferences,
  INPUT_PREFERENCES_STORAGE_KEY: key,
  externalKeyboardSet,
  inputPreferencesMiddleware,
  selectEnabledTerminalKeyGroups,
  selectTerminalKeyBarVisibility,
  selectUseExternalKeyboard,
  setupInputPreferencesSync,
  terminalKeyBarVisibilitySet,
  terminalKeyGroupToggled,
  terminalKeysReset,
} = await import('../src/ui/store/inputPreferencesSlice.ts');

const CTRL = { ctrl: true, alt: false };
const ALT = { ctrl: false, alt: true };
const CTRL_ALT = { ctrl: true, alt: true };

// ---------------------------------------------------------------------------------------------
// Catalogue and defaults
// ---------------------------------------------------------------------------------------------

test('defaults: Esc, Tab, Ctrl, Paste, arrows on both panes; Shift+Tab also on in the agent pane', () => {
  assert.deepEqual(defaultEnabledGroups('shell'), ['esc', 'tab', 'ctrl', 'paste', 'arrows']);
  assert.deepEqual(defaultEnabledGroups('agent'), ['esc', 'tab', 'ctrl', 'paste', 'arrows', 'shiftTab']);
});

test('every catalogue group can be switched (ids are unique) and every key encodes', () => {
  const ids = TERMINAL_KEY_GROUPS.map((g) => g.id);
  assert.equal(new Set(ids).size, ids.length);
  for (const group of TERMINAL_KEY_GROUPS) {
    for (const k of group.keys) {
      for (const mods of [NO_MODIFIERS, CTRL, ALT, CTRL_ALT]) {
        for (const applicationCursor of [false, true]) {
          const bytes = encodeKey(k.id, mods, { applicationCursor });
          assert.ok(bytes.length > 0, `${k.id} encodes to something`);
        }
      }
    }
  }
});

test('resolveEnabledGroups keeps catalogue order, drops unknown ids, honours an explicit empty list', () => {
  assert.deepEqual(resolveEnabledGroups('shell', ['arrows', 'nope', 'esc', 42]), ['esc', 'arrows']);
  assert.deepEqual(resolveEnabledGroups('shell', []), []);
  assert.deepEqual(resolveEnabledGroups('agent', undefined), defaultEnabledGroups('agent'));
});

// ---------------------------------------------------------------------------------------------
// encodeKey (REQ-KEYBAR-3/4)
// ---------------------------------------------------------------------------------------------

test('cursor keys: normal mode, application-cursor mode, and modifier forms', () => {
  const table: Array<[Parameters<typeof encodeKey>[0], string]> = [
    ['up', 'A'], ['down', 'B'], ['right', 'C'], ['left', 'D'], ['home', 'H'], ['end', 'F'],
  ];
  for (const [id, final] of table) {
    assert.equal(encodeKey(id), `\x1b[${final}`, `${id} normal`);
    assert.equal(encodeKey(id, NO_MODIFIERS, { applicationCursor: true }), `\x1bO${final}`, `${id} app-cursor`);
    assert.equal(encodeKey(id, ALT), `\x1b[1;3${final}`, `${id} alt`);
    assert.equal(encodeKey(id, CTRL), `\x1b[1;5${final}`, `${id} ctrl`);
    assert.equal(encodeKey(id, CTRL_ALT), `\x1b[1;7${final}`, `${id} ctrl+alt`);
    // The modifier form wins over application-cursor mode, as in xterm.
    assert.equal(encodeKey(id, CTRL, { applicationCursor: true }), `\x1b[1;5${final}`, `${id} ctrl app-cursor`);
  }
});

test('page keys use the tilde form, with the modifier parameter when modified', () => {
  assert.equal(encodeKey('pageUp'), '\x1b[5~');
  assert.equal(encodeKey('pageDown'), '\x1b[6~');
  assert.equal(encodeKey('pageUp', CTRL), '\x1b[5;5~');
  assert.equal(encodeKey('pageDown', ALT, { applicationCursor: true }), '\x1b[6;3~');
});

test('Esc, Tab, Shift+Tab, ^C and symbols', () => {
  assert.equal(encodeKey('esc'), '\x1b');
  assert.equal(encodeKey('esc', ALT), '\x1b\x1b');
  assert.equal(encodeKey('tab'), '\t');
  assert.equal(encodeKey('tab', ALT), '\x1b\t');
  assert.equal(encodeKey('shiftTab'), '\x1b[Z');
  assert.equal(encodeKey('ctrlC'), '\x03');
  assert.equal(encodeKey('ctrlC', ALT), '\x1b\x03');
  assert.equal(encodeKey('pipe'), '|');
  assert.equal(encodeKey('tilde'), '~');
  assert.equal(encodeKey('slash'), '/');
  assert.equal(encodeKey('slash', ALT), '\x1b/');
  // Ctrl has no control byte for these: the character is sent as typed.
  assert.equal(encodeKey('pipe', CTRL), '|');
});

// ---------------------------------------------------------------------------------------------
// applyModifierToInput (system keyboard while Ctrl/Alt is armed)
// ---------------------------------------------------------------------------------------------

test('Ctrl + letter sends the control byte, either case', () => {
  assert.equal(applyModifierToInput('c', CTRL), '\x03');
  assert.equal(applyModifierToInput('C', CTRL), '\x03');
  assert.equal(applyModifierToInput('a', CTRL), '\x01');
  assert.equal(applyModifierToInput('z', CTRL), '\x1a');
  assert.equal(applyModifierToInput('[', CTRL), '\x1b');
  assert.equal(applyModifierToInput(' ', CTRL), '\x00');
  assert.equal(applyModifierToInput('?', CTRL), '\x7f');
});

test('Alt prefixes ESC; Ctrl+Alt combines', () => {
  assert.equal(applyModifierToInput('b', ALT), '\x1bb');
  assert.equal(applyModifierToInput('c', CTRL_ALT), '\x1b\x03');
});

test('only the first keystroke is modified; the rest passes through', () => {
  assert.equal(applyModifierToInput('cat', CTRL), '\x03at');
  assert.equal(applyModifierToInput('😀x', ALT), '\x1b😀x');
});

test('no modifier, empty input, and characters without a control byte are unchanged', () => {
  assert.equal(applyModifierToInput('c', NO_MODIFIERS), 'c');
  assert.equal(applyModifierToInput('', CTRL), '');
  assert.equal(applyModifierToInput('é', CTRL), 'é');
  assert.equal(controlCharFor('ab'), null);
});

test('a cursor key from the keyboard is rewritten to its modifier form', () => {
  assert.equal(applyModifierToInput('\x1b[D', CTRL), '\x1b[1;5D');
  assert.equal(applyModifierToInput('\x1bOA', ALT), '\x1b[1;3A');
});

// ---------------------------------------------------------------------------------------------
// Modifier state machine
// ---------------------------------------------------------------------------------------------

test('tap arms; a key consumes an armed modifier', () => {
  const armed = tapModifier(MODIFIER_OFF, 1000);
  assert.equal(armed.phase, 'armed');
  assert.equal(consumeModifier(armed).phase, 'off');
});

test('double-tap locks; a locked modifier survives keys; a tap turns it off', () => {
  const locked = tapModifier(tapModifier(MODIFIER_OFF, 1000), 1000 + DOUBLE_TAP_MS);
  assert.equal(locked.phase, 'locked');
  assert.equal(consumeModifier(locked).phase, 'locked');
  assert.equal(tapModifier(locked, 5000).phase, 'off');
});

test('a slow second tap turns an armed modifier off instead of locking it', () => {
  const armed = tapModifier(MODIFIER_OFF, 1000);
  assert.equal(tapModifier(armed, 1000 + DOUBLE_TAP_MS + 1).phase, 'off');
});

// ---------------------------------------------------------------------------------------------
// Per-device preferences (inputPreferencesSlice)
// ---------------------------------------------------------------------------------------------

const makeStore = () =>
  configureStore({ reducer: { inputPreferences }, middleware: (getDefault) => getDefault().concat(inputPreferencesMiddleware) });

test('a value saved before the key bar existed loads with key-bar defaults and is rewritten unchanged', () => {
  window.localStorage.clear();
  window.localStorage.setItem(key, JSON.stringify({ useExternalKeyboard: true }));
  const store = makeStore();
  assert.equal(selectUseExternalKeyboard(store.getState()), true);
  assert.equal(selectTerminalKeyBarVisibility(store.getState()), undefined);
  assert.deepEqual(selectEnabledTerminalKeyGroups(store.getState(), 'shell'), defaultEnabledGroups('shell'));
  store.dispatch(externalKeyboardSet(false));
  assert.deepEqual(JSON.parse(window.localStorage.getItem(key)!), { useExternalKeyboard: false });
});

test('malformed or partly invalid saved values fall back safely', () => {
  window.localStorage.clear();
  window.localStorage.setItem(key, '{not json');
  assert.deepEqual(makeStore().getState().inputPreferences, { useExternalKeyboard: false });

  window.localStorage.setItem(key, JSON.stringify({
    useExternalKeyboard: 'yes',
    terminalKeyBar: { visible: 'no', enabledKeys: { shell: ['bogus', 'alt'], agent: 'esc', other: ['esc'] } },
  }));
  const store = makeStore();
  assert.equal(selectUseExternalKeyboard(store.getState()), false);
  assert.equal(selectTerminalKeyBarVisibility(store.getState()), undefined);
  assert.deepEqual(selectEnabledTerminalKeyGroups(store.getState(), 'shell'), ['alt']);
  assert.deepEqual(selectEnabledTerminalKeyGroups(store.getState(), 'agent'), defaultEnabledGroups('agent'));
});

test('toggling keys and visibility persists per pane kind; reset restores the defaults', () => {
  window.localStorage.clear();
  const store = makeStore();

  store.dispatch(terminalKeyGroupToggled({ paneKind: 'shell', group: 'ctrlC', enabled: true }));
  store.dispatch(terminalKeyGroupToggled({ paneKind: 'shell', group: 'esc', enabled: false }));
  store.dispatch(terminalKeyBarVisibilitySet(false));
  assert.deepEqual(selectEnabledTerminalKeyGroups(store.getState(), 'shell'), ['tab', 'ctrl', 'paste', 'arrows', 'ctrlC']);
  assert.deepEqual(selectEnabledTerminalKeyGroups(store.getState(), 'agent'), defaultEnabledGroups('agent'));
  assert.deepEqual(JSON.parse(window.localStorage.getItem(key)!), {
    useExternalKeyboard: false,
    terminalKeyBar: { visible: false, enabledKeys: { shell: ['tab', 'ctrl', 'paste', 'arrows', 'ctrlC'] } },
  });

  // A fresh store (reload) reads the same choices back.
  assert.deepEqual(selectEnabledTerminalKeyGroups(makeStore().getState(), 'shell'), ['tab', 'ctrl', 'paste', 'arrows', 'ctrlC']);

  // Turning everything off is remembered as "all off", not "defaults".
  for (const group of ['tab', 'ctrl', 'paste', 'arrows', 'ctrlC'] as const) {
    store.dispatch(terminalKeyGroupToggled({ paneKind: 'shell', group, enabled: false }));
  }
  assert.deepEqual(selectEnabledTerminalKeyGroups(makeStore().getState(), 'shell'), []);

  store.dispatch(terminalKeysReset('shell'));
  assert.deepEqual(selectEnabledTerminalKeyGroups(store.getState(), 'shell'), defaultEnabledGroups('shell'));
  assert.deepEqual(JSON.parse(window.localStorage.getItem(key)!), { useExternalKeyboard: false, terminalKeyBar: { visible: false } });
});

test('enabling a key twice does not duplicate it', () => {
  window.localStorage.clear();
  const store = makeStore();
  store.dispatch(terminalKeyGroupToggled({ paneKind: 'agent', group: 'esc', enabled: true }));
  assert.deepEqual(selectEnabledTerminalKeyGroups(store.getState(), 'agent'), defaultEnabledGroups('agent'));
});

test('another tab changing the key choices updates this tab without writing back', async () => {
  window.localStorage.clear();
  const store = makeStore();
  const stop = setupInputPreferencesSync(store.dispatch);
  try {
    const newValue = JSON.stringify({ useExternalKeyboard: false, terminalKeyBar: { enabledKeys: { agent: ['esc'] } } });
    window.dispatchEvent(new window.StorageEvent('storage', { key, newValue, storageArea: window.localStorage }));
    assert.deepEqual(selectEnabledTerminalKeyGroups(store.getState(), 'agent'), ['esc']);
    assert.equal(window.localStorage.getItem(key), null, 'sync does not echo into storage');
  } finally {
    stop();
  }
});
