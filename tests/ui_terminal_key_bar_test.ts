// REQ-KEYBAR-1..7 — the touch key bar component (TerminalKeyBar) and its shell-pane wiring.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_terminal_key_bar_test.ts

import './helpers/vaultEndpointHarness.ts';
import { after, afterEach, mock, test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { JSDOM } from 'jsdom';
import React, { act } from 'react';
import { configureStore } from '@reduxjs/toolkit';
import { Provider } from 'react-redux';

const dom = new JSDOM('<!doctype html><html><body></body></html>', { url: 'https://heimdall.test/' });
Object.assign(globalThis, {
  window: dom.window,
  document: dom.window.document,
  HTMLElement: dom.window.HTMLElement,
  IS_REACT_ACT_ENVIRONMENT: true,
});
const { createRoot } = await import('react-dom/client');
const { default: inputPreferences, inputPreferencesMiddleware, INPUT_PREFERENCES_STORAGE_KEY } = await import('../src/ui/store/inputPreferencesSlice.ts');
const { TerminalKeyBar, REPEAT_DELAY_MS, REPEAT_INTERVAL_MS, preparePaste, pasteNeedsConfirm } = await import('../src/ui/components/shells/TerminalKeyBar.tsx');
after(() => dom.window.close());

type Handle = { transformInput(data: string): string };

interface Mounted {
  container: HTMLElement;
  sent: string[];
  handle: React.RefObject<Handle | null>;
  modes: { applicationCursor: boolean; bracketedPaste: boolean };
  rerender: (props?: Partial<{ hidden: boolean }>) => Promise<void>;
  unmount: () => Promise<void>;
}

const mounted: Mounted[] = [];
afterEach(async () => {
  while (mounted.length) await mounted.pop()!.unmount();
  mock.timers.reset();
});

async function mount(paneKind: 'shell' | 'agent' = 'shell', props: { hidden?: boolean; isTouchDevice?: boolean } = {}): Promise<Mounted> {
  const store = configureStore({ reducer: { inputPreferences }, middleware: (d) => d().concat(inputPreferencesMiddleware) });
  const container = document.createElement('div');
  document.body.append(container);
  const root = createRoot(container);
  const sent: string[] = [];
  const handle = React.createRef<Handle>();
  const modes = { applicationCursor: false, bracketedPaste: false };
  let current = { hidden: false, isTouchDevice: true, ...props };
  const render = () => root.render(React.createElement(Provider, { store, children: React.createElement(TerminalKeyBar, {
    ref: handle,
    paneKind,
    onInput: (d: string) => sent.push(d),
    getTerminalModes: () => modes,
    hidden: current.hidden,
    isTouchDevice: current.isTouchDevice,
    debugId: 'kb',
  }) }));
  await act(async () => render());
  const m: Mounted = {
    container, sent, handle, modes,
    rerender: async (next = {}) => { current = { ...current, ...next }; await act(async () => render()); },
    unmount: async () => { await act(async () => root.unmount()); container.remove(); },
  };
  mounted.push(m);
  return m;
}

const q = (m: Mounted, id: string) => m.container.querySelector<HTMLElement>(`[data-debug-id="kb-${id}"]`);
const key = (m: Mounted, id: string) => {
  const el = q(m, `key-${id}`);
  assert.ok(el, `key ${id} is rendered`);
  return el!;
};

function pointer(el: HTMLElement, type: string, clientX = 0) {
  el.dispatchEvent(new window.MouseEvent(type, { bubbles: true, cancelable: true, clientX, clientY: 0 }));
}
async function tap(el: HTMLElement) {
  await act(async () => { pointer(el, 'pointerdown'); pointer(el, 'pointerup'); });
}

test('shell defaults: Esc, Tab, Ctrl, Paste, arrows and the customize button; no extras', async () => {
  const m = await mount('shell');
  for (const id of ['esc', 'tab', 'ctrl', 'paste', 'left', 'up', 'down', 'right']) key(m, id);
  assert.ok(q(m, 'more'));
  for (const id of ['shiftTab', 'ctrlC', 'alt', 'home', 'pageUp', 'pipe']) assert.equal(q(m, `key-${id}`), null, `${id} is off by default`);
  assert.equal(m.container.querySelector('[role="toolbar"]')?.getAttribute('aria-label'), 'Terminal keys');
});

test('agent pane also shows Shift+Tab by default', async () => {
  const m = await mount('agent');
  await tap(key(m, 'shiftTab'));
  assert.deepEqual(m.sent, ['\x1b[Z']);
});

test('a tap sends the key bytes through onInput; arrows follow application-cursor mode', async () => {
  const m = await mount();
  await tap(key(m, 'esc'));
  await tap(key(m, 'tab'));
  await tap(key(m, 'up'));
  m.modes.applicationCursor = true;
  await tap(key(m, 'up'));
  assert.deepEqual(m.sent, ['\x1b', '\t', '\x1b[A', '\x1bOA']);
});

test('armed Ctrl applies to the next system-keyboard key, then releases', async () => {
  const m = await mount();
  await tap(key(m, 'ctrl'));
  assert.equal(key(m, 'ctrl').getAttribute('aria-pressed'), 'true');
  let out = '';
  await act(async () => { out = m.handle.current!.transformInput('c'); });
  assert.equal(out, '\x03');
  assert.equal(key(m, 'ctrl').getAttribute('aria-pressed'), 'false');
  assert.equal(m.handle.current!.transformInput('c'), 'c');
});

test('terminal replies (escape sequences) pass through unmodified and do not use up an armed Ctrl', async () => {
  const m = await mount();
  await tap(key(m, 'ctrl'));
  let reply = '';
  let next = '';
  await act(async () => { reply = m.handle.current!.transformInput('\x1b[?1;2c'); next = m.handle.current!.transformInput('d'); });
  assert.equal(reply, '\x1b[?1;2c');
  assert.equal(next, '\x04');
});

test('armed Ctrl applies to a bar key (Ctrl+Left = word left), then releases', async () => {
  const m = await mount();
  await tap(key(m, 'ctrl'));
  await tap(key(m, 'left'));
  await tap(key(m, 'left'));
  assert.deepEqual(m.sent, ['\x1b[1;5D', '\x1b[D']);
});

test('double-tap locks Ctrl until it is tapped again', async () => {
  const m = await mount();
  await tap(key(m, 'ctrl'));
  await tap(key(m, 'ctrl'));
  assert.match(key(m, 'ctrl').getAttribute('aria-label')!, /locked/);
  let a = '';
  let b = '';
  await act(async () => { a = m.handle.current!.transformInput('a'); b = m.handle.current!.transformInput('e'); });
  assert.deepEqual([a, b], ['\x01', '\x05']);
  await tap(key(m, 'ctrl'));
  assert.equal(key(m, 'ctrl').getAttribute('aria-pressed'), 'false');
});

test('a swipe across a key scrolls instead of sending', async () => {
  const m = await mount();
  const esc = key(m, 'esc');
  await act(async () => { pointer(esc, 'pointerdown', 10); pointer(esc, 'pointermove', 40); pointer(esc, 'pointerup', 40); });
  assert.deepEqual(m.sent, []);
});

test('holding an arrow repeats after the delay; a plain tap sends once', async () => {
  mock.timers.enable({ apis: ['setTimeout', 'setInterval'] });
  const m = await mount();
  const up = key(m, 'up');
  await act(async () => { pointer(up, 'pointerdown'); });
  await act(async () => { mock.timers.tick(REPEAT_DELAY_MS - 1); });
  assert.equal(m.sent.length, 0);
  await act(async () => { mock.timers.tick(1); });
  assert.equal(m.sent.length, 1);
  await act(async () => { mock.timers.tick(REPEAT_INTERVAL_MS * 3); });
  assert.equal(m.sent.length, 4);
  await act(async () => { pointer(up, 'pointerup'); });
  await act(async () => { mock.timers.tick(REPEAT_INTERVAL_MS * 3); });
  assert.equal(m.sent.length, 4, 'release stops the repeat and does not send again');
});

test('Customize keys: switching a key off hides it, an extra on shows it, choices persist, reset restores', async () => {
  window.localStorage.clear();
  const m = await mount();
  await tap(q(m, 'more')!);
  const toggle = (id: string) => q(m, `customize-toggle-${id}`)!;
  assert.equal(toggle('esc').getAttribute('aria-checked'), 'true');
  assert.equal(toggle('ctrlC').getAttribute('aria-checked'), 'false');

  await act(async () => toggle('esc').click());
  await act(async () => toggle('ctrlC').click());
  assert.equal(q(m, 'key-esc'), null);
  await tap(key(m, 'ctrlC'));
  assert.deepEqual(m.sent, ['\x03']);
  assert.deepEqual(
    JSON.parse(window.localStorage.getItem(INPUT_PREFERENCES_STORAGE_KEY)!).terminalKeyBar.enabledKeys.shell,
    ['tab', 'ctrl', 'paste', 'arrows', 'ctrlC'],
  );

  await act(async () => q(m, 'customize-reset')!.click());
  key(m, 'esc');
  assert.equal(q(m, 'key-ctrlC'), null);
  await act(async () => q(m, 'customize-done')!.click());
  assert.equal(q(m, 'customize'), null);
});

test('Hide key bar leaves a Keys button on touch devices that brings it back', async () => {
  window.localStorage.clear();
  const m = await mount();
  await tap(q(m, 'more')!);
  await act(async () => q(m, 'customize-hide')!.click());
  assert.equal(m.container.querySelector('[role="toolbar"]'), null);
  await act(async () => q(m, 'show')!.click());
  assert.ok(m.container.querySelector('[role="toolbar"]'));
});

test('hidden (read-only, exited, vault-locked) renders nothing and drops an armed modifier', async () => {
  const m = await mount();
  await tap(key(m, 'ctrl'));
  await m.rerender({ hidden: true });
  assert.equal(m.container.innerHTML, '');
  assert.equal(m.handle.current!.transformInput('c'), 'c', 'system-keyboard input is untouched while hidden');
  await m.rerender({ hidden: false });
  assert.equal(key(m, 'ctrl').getAttribute('aria-pressed'), 'false');
});

test('desktop (fine pointer) shows no bar by default', async () => {
  window.localStorage.clear();
  const m = await mount('shell', { isTouchDevice: false });
  assert.equal(m.container.innerHTML, '');
});

// ---------------------------------------------------------------------------------------------
// Paste (REQ-KEYBAR-5)
// ---------------------------------------------------------------------------------------------

function stubClipboard(readText: () => Promise<string>) {
  Object.defineProperty(globalThis.navigator, 'clipboard', { value: { readText }, configurable: true });
}

test('paste helpers: CR line endings, bracketed when asked, confirm for multi-line or large text', () => {
  assert.equal(preparePaste('a\nb\r\nc', false), 'a\rb\rc');
  assert.equal(preparePaste('x', true), '\x1b[200~x\x1b[201~');
  assert.equal(pasteNeedsConfirm('ls -la'), false);
  assert.equal(pasteNeedsConfirm('ls -la\n'), false, 'a single trailing newline is still one line');
  assert.equal(pasteNeedsConfirm('a\nb'), true);
  assert.equal(pasteNeedsConfirm('x'.repeat(1025)), true);
});

test('single-line paste is sent at once', async () => {
  stubClipboard(async () => 'git status');
  const m = await mount();
  await tap(key(m, 'paste'));
  await act(async () => {});
  assert.deepEqual(m.sent, ['git status']);
});

test('multi-line paste asks first and sends as one bracketed paste when the app supports it', async () => {
  stubClipboard(async () => 'cd repo\ngit pull');
  const m = await mount();
  m.modes.bracketedPaste = true;
  await tap(key(m, 'paste'));
  await act(async () => {});
  assert.deepEqual(m.sent, []);
  assert.ok(q(m, 'paste-confirm'));
  await act(async () => q(m, 'paste-send')!.click());
  assert.deepEqual(m.sent, ['\x1b[200~cd repo\rgit pull\x1b[201~']);
  assert.equal(q(m, 'paste-confirm'), null);
});

test('refused clipboard access opens the manual paste box', async () => {
  stubClipboard(async () => { throw new Error('NotAllowedError'); });
  const m = await mount();
  await tap(key(m, 'paste'));
  await act(async () => {});
  assert.ok(q(m, 'paste-manual'));
  const textarea = m.container.querySelector('textarea')!;
  await act(async () => {
    const setter = Object.getOwnPropertyDescriptor(window.HTMLTextAreaElement.prototype, 'value')!.set!;
    setter.call(textarea, 'echo hi');
    textarea.dispatchEvent(new window.Event('input', { bubbles: true }));
  });
  await act(async () => q(m, 'paste-manual-send')!.click());
  assert.deepEqual(m.sent, ['echo hi']);
});

// ---------------------------------------------------------------------------------------------
// Shell pane wiring (the pane needs a full xterm + transport harness to render, so check the source)
// ---------------------------------------------------------------------------------------------

test('ShellTerminalPane routes the bar through its input sink and hides it when input is refused', () => {
  const src = fs.readFileSync(path.join(process.cwd(), 'src/ui/components/shells/ShellTerminalPane.tsx'), 'utf8');
  assert.match(src, /handleInputRef\.current\(keyBarRef\.current\?\.transformInput\(data\) \?\? data\)/, 'system-keyboard input passes through the armed modifier');
  assert.match(src, /<TerminalKeyBar[\s\S]*?paneKind="shell"[\s\S]*?onInput=\{sendKeyBarInput\}/);
  assert.match(src, /hidden=\{readOnly \|\| vaultLock\.locked \|\| !isRunning \|\| !entitlements\.shells_enabled\}/);
  assert.match(src, /const sendKeyBarInput = useCallback\(\(data: string\) => \{\s*if \(vaultLockedRef\.current\) return;\s*handleInputRef\.current\(data\);/);
});

// ---------------------------------------------------------------------------------------------
// External keyboard pill (REQ-KEYBAR-9) and agent pane wiring
// ---------------------------------------------------------------------------------------------

test('with the external keyboard setting on, the bar starts as a pill that expands and collapses', async () => {
  window.localStorage.clear();
  window.localStorage.setItem(INPUT_PREFERENCES_STORAGE_KEY, JSON.stringify({ useExternalKeyboard: true }));
  const m = await mount('agent');
  assert.equal(m.container.querySelector('[role="toolbar"]'), null, 'collapsed to the pill');
  const pill = q(m, 'pill')!;
  assert.ok(pill);
  assert.equal(pill.getAttribute('aria-label'), 'Expand terminal keys');
  await act(async () => pill.click());
  assert.ok(m.container.querySelector('[role="toolbar"]'));
  await tap(key(m, 'esc'));
  assert.deepEqual(m.sent, ['\x1b']);
  await tap(q(m, 'collapse')!);
  assert.ok(q(m, 'pill'));
  window.localStorage.clear();
});

test('collapsing to the pill drops an armed or locked Ctrl so hardware-keyboard input is untouched', async () => {
  window.localStorage.clear();
  window.localStorage.setItem(INPUT_PREFERENCES_STORAGE_KEY, JSON.stringify({ useExternalKeyboard: true }));
  for (const taps of [1, 2]) {
    const m = await mount('shell');
    await act(async () => q(m, 'pill')!.click());
    for (let i = 0; i < taps; i++) await tap(key(m, 'ctrl'));
    assert.equal(key(m, 'ctrl').getAttribute('aria-pressed'), 'true');
    await tap(q(m, 'collapse')!);
    assert.ok(q(m, 'pill'), 'shell pane shows the pill too');
    assert.equal(m.handle.current!.transformInput('c'), 'c', `${taps === 1 ? 'armed' : 'locked'} Ctrl does not survive collapsing`);
    await act(async () => q(m, 'pill')!.click());
    assert.equal(key(m, 'ctrl').getAttribute('aria-pressed'), 'false', 'Ctrl is off after expanding again');
    await m.unmount();
    mounted.splice(mounted.indexOf(m), 1);
  }
  window.localStorage.clear();
});

test('without the external keyboard setting there is no pill and no collapse button', async () => {
  window.localStorage.clear();
  const m = await mount('agent');
  assert.equal(q(m, 'pill'), null);
  assert.equal(q(m, 'collapse'), null);
});

test('AgentPaneComposerPanel routes the bar through its input sink and hides it when input is refused', () => {
  const src = fs.readFileSync(path.join(process.cwd(), 'src/ui/components/chat/AgentPaneComposerPanel.tsx'), 'utf8');
  assert.match(src, /handleInputRef\.current\(keyBarRef\.current\?\.transformInput\(data\) \?\? data\)/, 'system-keyboard input passes through the armed modifier');
  assert.match(src, /<TerminalKeyBar[\s\S]*?paneKind="agent"[\s\S]*?onInput=\{sendKeyBarInput\}/);
  assert.match(src, /hidden=\{!isExpanded \|\| readOnly \|\| vaultLock\.locked \|\| streamRuntimeStopped\}/);
  // handleInput itself refuses read-only and vault-locked input, so the bar needs no extra guard.
  assert.match(src, /const handleInput = useCallback\(\s*\(data: string\) => \{\s*if \(readOnlyRef\.current\) return;[\s\S]{0,200}if \(vaultLockedRef\.current\) return;/);
});

// ---------------------------------------------------------------------------------------------
// Device-check fixes (step 4)
// ---------------------------------------------------------------------------------------------

test('the paste key is labelled with readable text', async () => {
  const m = await mount();
  assert.equal(key(m, 'paste').textContent, 'Paste');
});

test('the scrolling part fades its right edge only while keys are hidden beyond it', async () => {
  const m = await mount();
  const scroll = q(m, 'scroll')!;
  assert.equal(scroll.dataset.moreToRight, undefined, 'no fade when everything fits');
  const size = { scrollWidth: 400, clientWidth: 200, scrollLeft: 0 };
  for (const prop of Object.keys(size) as Array<keyof typeof size>) {
    Object.defineProperty(scroll, prop, { configurable: true, get: () => size[prop] });
  }
  await act(async () => { scroll.dispatchEvent(new window.Event('scroll')); });
  assert.equal(scroll.dataset.moreToRight, 'true', 'fades while keys are beyond the edge');
  size.scrollLeft = 200;
  await act(async () => { scroll.dispatchEvent(new window.Event('scroll')); });
  assert.equal(scroll.dataset.moreToRight, undefined, 'no fade once scrolled to the end');
});
