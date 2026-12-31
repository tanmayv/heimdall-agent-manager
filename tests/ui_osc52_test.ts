// OSC 52 copy: the parser (osc52.ts), the clipboard hook with its one-tap Copy fallback
// (useOsc52Clipboard.tsx) and the wiring in both PTY panes.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_osc52_test.ts

import './helpers/vaultEndpointHarness.ts';
import { after, afterEach, test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { JSDOM } from 'jsdom';
import React, { act } from 'react';

const dom = new JSDOM('<!doctype html><html><body></body></html>', { url: 'https://heimdall.test/' });
Object.assign(globalThis, {
  window: dom.window,
  document: dom.window.document,
  HTMLElement: dom.window.HTMLElement,
  IS_REACT_ACT_ENVIRONMENT: true,
});
const { createRoot } = await import('react-dom/client');
const { parseOsc52, createOsc52Handler, MAX_OSC52_BYTES, OSC52_IDENT } = await import('../src/ui/components/shells/osc52.ts');
const { useOsc52Clipboard } = await import('../src/ui/components/shells/useOsc52Clipboard.tsx');
after(() => dom.window.close());

const b64 = (text: string) => Buffer.from(text, 'utf8').toString('base64');

// --------------------------------------------------------------------------
// Parser
// --------------------------------------------------------------------------

test('OSC 52 set requests decode base64 to text', () => {
  assert.equal(OSC52_IDENT, 52);
  assert.deepEqual(parseOsc52(`c;${b64('hello world')}`), { kind: 'set', text: 'hello world' });
  // Empty selection (tmux sends this) and other selection letters are accepted.
  assert.deepEqual(parseOsc52(`;${b64('x')}`), { kind: 'set', text: 'x' });
  assert.deepEqual(parseOsc52(`pc;${b64('y')}`), { kind: 'set', text: 'y' });
});

test('OSC 52 decodes UTF-8 and multi-line payloads', () => {
  const text = 'naïve — 日本語 🚀\nline two';
  assert.deepEqual(parseOsc52(`c;${b64(text)}`), { kind: 'set', text });
});

test('OSC 52 read/query requests are ignored, never answered', () => {
  assert.deepEqual(parseOsc52('c;?'), { kind: 'query' });
  const copies: string[] = [];
  const handler = createOsc52Handler({ onCopy: (t) => copies.push(t) });
  assert.equal(handler('c;?'), true, 'the request is consumed so xterm does not fall back');
  assert.deepEqual(copies, []);
});

test('OSC 52 empty payload (clear) is ignored', () => {
  assert.deepEqual(parseOsc52('c;'), { kind: 'clear' });
  const copies: string[] = [];
  createOsc52Handler({ onCopy: (t) => copies.push(t) })('c;');
  assert.deepEqual(copies, []);
});

test('OSC 52 rejects malformed requests', () => {
  assert.equal(parseOsc52('no-separator').kind, 'invalid');
  assert.equal(parseOsc52(`x;${b64('a')}`).kind, 'invalid', 'unknown selection letter');
  assert.equal(parseOsc52('c;not base64!').kind, 'invalid');
  assert.equal(parseOsc52('c;QQ=Q').kind, 'invalid');
  // Valid base64 of bytes that are not UTF-8.
  assert.equal(parseOsc52(`c;${Buffer.from([0xff, 0xfe, 0xfd]).toString('base64')}`).kind, 'invalid');
});

test('OSC 52 enforces the 1 MiB size cap before decoding', () => {
  assert.equal(MAX_OSC52_BYTES, 1024 * 1024);
  const atLimit = 'a'.repeat(MAX_OSC52_BYTES);
  const ok = parseOsc52(`c;${b64(atLimit)}`);
  assert.equal(ok.kind, 'set');
  assert.equal(ok.kind === 'set' && ok.text.length, MAX_OSC52_BYTES);

  const over = parseOsc52(`c;${b64(atLimit + 'b')}`);
  assert.deepEqual(over, { kind: 'too_large', bytes: MAX_OSC52_BYTES + 1 });
  const copies: string[] = [];
  createOsc52Handler({ onCopy: (t) => copies.push(t) })(`c;${b64(atLimit + 'b')}`);
  assert.deepEqual(copies, []);
});

test('OSC 52 handler copies set requests and drops them while ignored (replay, read-only)', () => {
  const copies: string[] = [];
  let ignore = true;
  const handler = createOsc52Handler({ onCopy: (t) => copies.push(t), shouldIgnore: () => ignore });
  assert.equal(handler(`c;${b64('old')}`), true);
  assert.deepEqual(copies, []);
  ignore = false;
  assert.equal(handler(`c;${b64('new')}`), true);
  assert.deepEqual(copies, ['new']);
});

// --------------------------------------------------------------------------
// Clipboard hook + fallback bar
// --------------------------------------------------------------------------

type ClipboardStub = { writes: string[]; fail: boolean } | null;

function setClipboard(stub: ClipboardStub) {
  Object.defineProperty(globalThis, 'navigator', {
    configurable: true,
    value: stub
      ? {
          clipboard: {
            writeText: async (t: string) => {
              if (stub.fail) throw new Error('NotAllowedError');
              stub.writes.push(t);
            },
          },
        }
      : {},
  });
}

const roots: Array<() => Promise<void>> = [];
afterEach(async () => {
  while (roots.length) await roots.pop()!();
  delete (document as { execCommand?: unknown }).execCommand;
});

async function mountHook() {
  const api: { copy: (t: string) => void } = { copy: () => {} };
  function Harness() {
    const { copy, prompt } = useOsc52Clipboard('osc');
    api.copy = copy;
    return React.createElement('div', null, prompt);
  }
  const container = document.createElement('div');
  document.body.append(container);
  const root = createRoot(container);
  await act(async () => root.render(React.createElement(Harness)));
  roots.push(async () => {
    await act(async () => root.unmount());
    container.remove();
  });
  const q = (id: string) => container.querySelector(`[data-debug-id="${id}"]`) as HTMLElement | null;
  return { api, container, q };
}

const flush = () => act(async () => { await new Promise((r) => setTimeout(r, 0)); });

test('copy writes to the clipboard directly when the browser allows it', async () => {
  const stub = { writes: [] as string[], fail: false };
  setClipboard(stub);
  const { api, q } = await mountHook();
  await act(async () => api.copy('from vim'));
  await flush();
  assert.deepEqual(stub.writes, ['from vim']);
  assert.ok(q('osc-copied'), 'shows the Copied note');
  assert.equal(q('osc-copy-prompt'), null);
});

test('a refused write shows a one-tap Copy bar that copies from the tap', async () => {
  const stub = { writes: [] as string[], fail: true };
  setClipboard(stub);
  const { api, q } = await mountHook();
  await act(async () => api.copy('héllo'));
  await flush();
  const bar = q('osc-copy-prompt');
  assert.ok(bar, 'fallback bar is shown');
  assert.match(bar!.textContent ?? '', /Terminal copied 5 characters/);

  // The tap is a user gesture: the browser now allows the write.
  stub.fail = false;
  await act(async () => q('osc-copy-prompt-copy')!.dispatchEvent(new dom.window.MouseEvent('click', { bubbles: true })));
  await flush();
  assert.deepEqual(stub.writes, ['héllo']);
  assert.equal(q('osc-copy-prompt'), null);
  assert.ok(q('osc-copied'));
});

test('the Copy tap falls back to execCommand when the async API stays refused', async () => {
  setClipboard({ writes: [], fail: true });
  const copied: string[] = [];
  (document as unknown as { execCommand: (c: string) => boolean }).execCommand = (cmd: string) => {
    const area = document.querySelector('textarea');
    if (cmd === 'copy' && area) copied.push(area.value);
    return true;
  };
  const { api, q } = await mountHook();
  await act(async () => api.copy('legacy'));
  await flush();
  await act(async () => q('osc-copy-prompt-copy')!.dispatchEvent(new dom.window.MouseEvent('click', { bubbles: true })));
  await flush();
  assert.deepEqual(copied, ['legacy']);
  assert.equal(document.querySelector('textarea'), null, 'temporary textarea removed');
  assert.ok(q('osc-copied'));
});

test('no Clipboard API at all goes straight to the Copy bar; dismiss hides it', async () => {
  setClipboard(null);
  const { api, q } = await mountHook();
  await act(async () => api.copy('a'));
  assert.match(q('osc-copy-prompt')!.textContent ?? '', /Terminal copied 1 character(?!s)/);
  await act(async () => q('osc-copy-prompt-dismiss')!.dispatchEvent(new dom.window.MouseEvent('click', { bubbles: true })));
  assert.equal(q('osc-copy-prompt'), null);
});

// --------------------------------------------------------------------------
// Pane wiring (the panes need a full xterm + transport harness to render, so check the source)
// --------------------------------------------------------------------------

for (const [name, file] of [
  ['ShellTerminalPane', 'src/ui/components/shells/ShellTerminalPane.tsx'],
  ['AgentPaneComposerPanel', 'src/ui/components/chat/AgentPaneComposerPanel.tsx'],
] as const) {
  test(`${name} registers the OSC 52 handler, ignores replay and read-only, and renders the prompt`, () => {
    const src = fs.readFileSync(path.join(process.cwd(), file), 'utf8');
    assert.match(src, /term\.parser\.registerOscHandler\(\s*OSC52_IDENT,\s*createOsc52Handler\(/);
    assert.match(src, /shouldIgnore: \(\) => [^\n]*pendingReplaysRef\.current > 0[^\n]*readOnlyRef\.current/);
    assert.match(src, /osc52Disposable\.dispose\(\)/);
    assert.match(src, /\{osc52\.prompt\}/);
  });
}
