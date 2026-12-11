// Browser aux tab: the shared browser in the side panel (tab kind, toolbar,
// viewer protocol, control gating, agent cursor, picker).
import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import React from 'react';
import {
  AUX_TAB_KINDS,
  AUX_TAB_REGISTRY,
  auxTabId,
  auxTabTitle,
  createAuxTab,
  decodeAuxTabId,
  isAuxContent,
  isProvisionalBrowserSessionId,
  newBrowserTabContent,
} from '../src/ui/store/auxTabId.ts';
import { isAuxContentAllowed } from '../src/ui/store/auxTabGuards.ts';
import {
  BROWSER_WIRE_KIND_FRAME,
  browserControlLabel,
  browserMessages,
  browserTabTitle,
  containSize,
  decodeBrowserViewerMessage,
  normalizeBrowserUrl,
  viewportForBox,
} from '../src/ui/components/browser/browserProtocol.ts';
import { createFramePieceAssembler } from '../src/ui/components/browser/browserFrames.ts';

const SID = '0123456789abcdef0123456789abcdef';
const SID2 = 'fedcba9876543210fedcba9876543210';
const encoder = new TextEncoder();

function piece(seq: bigint, index: number, count: number, payload: string, kind = BROWSER_WIRE_KIND_FRAME, id = SID) {
  const data = encoder.encode(payload);
  const wire = new ArrayBuffer(59 + data.length);
  const bytes = new Uint8Array(wire);
  const header = new DataView(wire);
  bytes.set([kind, 0, 0, 32]);
  bytes.set(encoder.encode(id), 4);
  header.setBigUint64(36, seq);
  header.setUint16(44, index);
  header.setUint16(46, count);
  bytes[48] = 10;
  bytes.set(encoder.encode('image/jpeg'), 49);
  bytes.set(data, 59);
  return wire;
}

const hub = (type: string, payload: Record<string, unknown>) => JSON.stringify({ type, protocol_version: 1, payload });

// ---- Tab kind ------------------------------------------------------------

test('browser is an aux tab kind with launcher metadata and several tabs at once', () => {
  assert.ok(AUX_TAB_KINDS.includes('browser'));
  assert.equal(AUX_TAB_REGISTRY.browser.multiInstance, true);
  assert.equal(AUX_TAB_REGISTRY.browser.label, 'Browser');

  const a = newBrowserTabContent({ bridgeId: 'brg_1' });
  const b = newBrowserTabContent();
  assert.equal(a.type, 'browser');
  assert.notEqual(auxTabId(a), auxTabId(b), 'each new Browser tab gets its own id');
  assert.ok(a.type === 'browser' && isProvisionalBrowserSessionId(a.sessionId));
  assert.equal(auxTabTitle(createAuxTab(a)), 'Browser');
});

test('browser tab ids round-trip through the codec and the guards', () => {
  const content = { type: 'browser' as const, sessionId: SID, bridgeId: 'brg_1' };
  assert.equal(auxTabId(content), `browser__${SID}`);
  assert.deepEqual(decodeAuxTabId(`browser__${SID}`), { type: 'browser', sessionId: SID });
  assert.equal(decodeAuxTabId('browser__'), null);
  assert.ok(isAuxContent(content));
  assert.ok(!isAuxContent({ type: 'browser', sessionId: '  ' }));
  assert.equal(isProvisionalBrowserSessionId(SID), false);
  // Owner-scoped on the Hub, so allowed with or without a chain.
  assert.ok(isAuxContentAllowed(content, { ownerAgentId: 'a', chainId: 'chain_1', participantIds: new Set(['a']) }));
  assert.ok(isAuxContentAllowed(content, { ownerAgentId: 'a' }));
  assert.ok(!isAuxContentAllowed({ type: 'browser', sessionId: '' }, { ownerAgentId: 'a' }));
});

test('two Browser tabs coexist in a strip and binding a session rekeys only its own tab', async () => {
  const { configureStore } = await import('@reduxjs/toolkit');
  const { default: auxPanes, openAuxTab, rekeyAuxTab, selectAuxPane } = await import('../src/ui/store/auxPanesSlice.ts');
  const store = configureStore({ reducer: { auxPanes } });
  const treeId = 'agent-a' as any;
  const first = newBrowserTabContent();
  const second = newBrowserTabContent();
  store.dispatch(openAuxTab({ treeId, content: first, title: 'Browser', hasChain: false }));
  store.dispatch(openAuxTab({ treeId, content: second, title: 'Browser', hasChain: false }));
  let tabs = selectAuxPane(store.getState(), treeId)!.tabs.filter((tab: any) => tab.content.type === 'browser');
  assert.equal(tabs.length, 2);
  store.dispatch(rekeyAuxTab({ treeId, tabId: auxTabId(first), content: { type: 'browser', sessionId: SID, bridgeId: 'brg_1' }, title: 'Example' }));
  store.dispatch(rekeyAuxTab({ treeId, tabId: auxTabId(second), content: { type: 'browser', sessionId: SID2, bridgeId: 'brg_1' } }));
  tabs = selectAuxPane(store.getState(), treeId)!.tabs.filter((tab: any) => tab.content.type === 'browser');
  assert.deepEqual(tabs.map((tab: any) => tab.id), [`browser__${SID}`, `browser__${SID2}`]);
  assert.equal(tabs[0].title, 'Example');
});

// ---- Protocol --------------------------------------------------------------

test('viewer messages carry exactly the contract members', () => {
  const parse = (raw: string) => JSON.parse(raw);
  assert.deepEqual(parse(browserMessages.ack(7)), { type: 'browser_viewer_ack', protocol_version: 1, payload: { frame_seq: 7 } });
  assert.deepEqual(parse(browserMessages.control('take')).payload, { action: 'take' });
  assert.deepEqual(parse(browserMessages.navigate('https://example.com/')).payload, { ref: '', url: 'https://example.com/' });
  assert.deepEqual(parse(browserMessages.history('back')).payload, { ref: '', action: 'back' });
  assert.deepEqual(parse(browserMessages.viewport(800, 600, true)).payload, { max_width: 800, max_height: 600, visible: true });
  const input = parse(browserMessages.input([{ kind: 'text', text: 'hi' }]));
  assert.equal(input.type, 'browser_viewer_input');
  assert.deepEqual(input.payload, { events: [{ kind: 'text', text: 'hi' }] });
});

test('hub messages decode for this session only and reject malformed payloads', () => {
  assert.deepEqual(
    decodeBrowserViewerMessage(hub('browser_viewer_hello', { session_id: SID, viewer: 'v1', bridge_id: 'brg_1', instance: '' }), SID),
    { type: 'hello', sessionId: SID, viewer: 'v1', bridgeId: 'brg_1', instance: '', backing: 'stream' },
  );
  const desktopHello = decodeBrowserViewerMessage(hub('browser_viewer_hello', { session_id: SID, viewer: 'v1', bridge_id: 'brg_1', instance: '', backing: 'desktop' }), SID) as any;
  assert.equal(desktopHello.backing, 'desktop', 'a desktop-backed session says so in its hello');
  const tab = { session_id: SID, url: 'https://a.test/', title: 'A', loading: false, can_go_back: true, can_go_forward: false };
  assert.deepEqual(decodeBrowserViewerMessage(hub('browser_tab_state', tab), SID),
    { type: 'tab', url: 'https://a.test/', title: 'A', loading: false, canGoBack: true, canGoForward: false });
  assert.equal(decodeBrowserViewerMessage(hub('browser_tab_state', { ...tab, session_id: SID2 }), SID), undefined);
  assert.equal(decodeBrowserViewerMessage(hub('browser_tab_state', { ...tab, loading: 'no' }), SID), undefined);
  assert.deepEqual(decodeBrowserViewerMessage(hub('browser_viewer_control_state', { control: 'agent' }), SID), { type: 'control', control: 'agent' });
  assert.equal(decodeBrowserViewerMessage(hub('browser_viewer_control_state', { control: 'admin' }), SID), undefined);
  assert.deepEqual(decodeBrowserViewerMessage(hub('browser_cursor', { session_id: SID, x: 1.5, y: 0.25, kind: 'click' }), SID),
    { type: 'cursor', x: 1, y: 0.25, kind: 'click' });
  assert.equal(decodeBrowserViewerMessage(hub('browser_cursor', { session_id: SID, x: 0.1, y: 0.1, kind: 'drag' }), SID), undefined);
  assert.deepEqual(decodeBrowserViewerMessage(hub('browser_viewer_result', { ref: '', command: 'navigate', ok: false, code: 'navigation_failed' }), SID),
    { type: 'result', ref: '', command: 'navigate', ok: false, code: 'navigation_failed' });
  assert.deepEqual(decodeBrowserViewerMessage(hub('browser_viewer_ended', { reason: 'closed' }), SID), { type: 'ended', reason: 'closed' });
  assert.equal(decodeBrowserViewerMessage(JSON.stringify({ type: 'browser_viewer_ended', protocol_version: 2, payload: { reason: 'x' } }), SID), undefined);
  assert.equal(decodeBrowserViewerMessage('not json', SID), undefined);
});

test('URL bar input becomes an address the bridge accepts, or nothing', () => {
  assert.equal(normalizeBrowserUrl('example.com'), 'https://example.com/');
  assert.equal(normalizeBrowserUrl('  http://example.com/a?b=1 '), 'http://example.com/a?b=1');
  assert.equal(normalizeBrowserUrl('localhost:5173/app'), 'https://localhost:5173/app');
  assert.equal(normalizeBrowserUrl('about:blank'), 'about:blank');
  assert.equal(normalizeBrowserUrl('file:///etc/passwd'), undefined);
  assert.equal(normalizeBrowserUrl('javascript:alert(1)'), undefined);
  assert.equal(normalizeBrowserUrl('chrome://settings'), undefined);
  assert.equal(normalizeBrowserUrl('just words'), undefined);
  assert.equal(normalizeBrowserUrl(''), undefined);
});

test('frames are letterboxed into the panel and the viewport is reported in device pixels', () => {
  assert.deepEqual(containSize({ width: 400, height: 400 }, { width: 1280, height: 800 }), { width: 400, height: 250 });
  assert.deepEqual(containSize({ width: 1000, height: 300 }, { width: 1280, height: 800 }), { width: 480, height: 300 });
  assert.deepEqual(containSize({ width: 0, height: 300 }, { width: 1280, height: 800 }), { width: 0, height: 0 });
  assert.deepEqual(viewportForBox({ width: 390.4, height: 600 }, 3), { width: 1171, height: 1800 });
  assert.deepEqual(viewportForBox({ width: 9000, height: 10 }, 2), { width: 16384, height: 20 });
  assert.equal(browserControlLabel('you'), 'You have control');
  assert.equal(browserControlLabel(undefined), 'View only');
  assert.equal(browserTabTitle({ title: '  ', url: 'https://docs.example.com/x' }), 'docs.example.com');
  assert.equal(browserTabTitle(undefined), 'Browser');
});

test('browser frames reassemble under their own wire kind with their sequence number', async () => {
  const assemble = createFramePieceAssembler(SID, { kind: BROWSER_WIRE_KIND_FRAME, frameLimit: 1_400_000 });
  assert.equal(assemble(piece(3n, 0, 1, 'tab stream kind', 4)), undefined, 'tab-stream pieces are not browser frames');
  assert.equal(assemble(piece(3n, 0, 2, 'a')), undefined);
  const frame = assemble(piece(3n, 1, 2, 'b'));
  assert.equal(frame?.seq, 3n);
  assert.equal(await frame?.frame.text(), 'ab');
});

// ---- DOM -------------------------------------------------------------------

class FakeSocket {
  static OPEN = 1;
  static instances: FakeSocket[] = [];
  readyState = 0;
  bufferedAmount = 0;
  binaryType = '';
  sent: string[] = [];
  onopen: (() => void) | null = null;
  onmessage: ((event: { data: unknown }) => void) | null = null;
  onclose: (() => void) | null = null;
  onerror: (() => void) | null = null;
  url: string;
  constructor(url: string) { this.url = url; FakeSocket.instances.push(this); }
  send(data: string) { this.sent.push(data); }
  close() { this.readyState = 3; }
  open() { this.readyState = 1; this.onopen?.(); }
  receive(data: unknown) { this.onmessage?.({ data }); }
  sentOf(type: string) { return this.sent.map((raw) => JSON.parse(raw)).filter((m) => m.type === type); }
}

async function withDom<T>(fn: (dom: any) => Promise<T>): Promise<T> {
  const { JSDOM } = await import('jsdom');
  const dom = new JSDOM('<!DOCTYPE html><html><body><div id="root"></div></body></html>', { url: 'http://localhost/' });
  const keys = ['window', 'document', 'HTMLElement', 'fetch', 'WebSocket', 'createImageBitmap', 'localStorage'] as const;
  const prev = Object.fromEntries(keys.map((key) => [key, (globalThis as any)[key]]));
  const prevNavigator = (globalThis as any).navigator;
  (globalThis as any).window = dom.window;
  (globalThis as any).document = dom.window.document;
  (globalThis as any).HTMLElement = dom.window.HTMLElement;
  (globalThis as any).localStorage = dom.window.localStorage;
  Object.defineProperty(globalThis, 'navigator', { value: dom.window.navigator, configurable: true });
  (globalThis as any).IS_REACT_ACT_ENVIRONMENT = true;
  (globalThis as any).WebSocket = FakeSocket;
  FakeSocket.instances = [];
  const proto = dom.window.HTMLElement.prototype as any;
  proto.setPointerCapture = () => {};
  proto.releasePointerCapture = () => {};
  proto.hasPointerCapture = () => false;
  const drawn: number[] = [];
  (dom.window.HTMLCanvasElement.prototype as any).getContext = () => ({ drawImage: () => drawn.push(1) });
  (dom.window.HTMLCanvasElement.prototype as any).getBoundingClientRect = () => ({ left: 0, top: 0, right: 200, bottom: 125, width: 200, height: 125, x: 0, y: 0 });
  (globalThis as any).createImageBitmap = async () => ({ width: 1280, height: 800, close() {} });
  try {
    return await fn(dom);
  } finally {
    dom.window.close();
    for (const key of keys) (globalThis as any)[key] = prev[key];
    Object.defineProperty(globalThis, 'navigator', { value: prevNavigator, configurable: true });
  }
}

const json = (data: unknown, status = 200) => new Response(JSON.stringify(status < 400 ? { data } : { error: data }), {
  status, headers: { 'Content-Type': 'application/json' },
});

const settle = () => React.act(async () => { for (let i = 0; i < 5; i++) await new Promise<void>((resolve) => setImmediate(resolve)); });

// The app renders every aux tab inside its Redux store; the Browser tab reads
// the vault owner from it for an agent session's secure forms.
async function appProvider() {
  const { Provider } = await import('react-redux');
  const { configureStore } = await import('@reduxjs/toolkit');
  const { default: deviceVault } = await import('../src/ui/store/deviceVaultSlice.ts');
  const store = configureStore({ reducer: { deviceVault } });
  return (child: React.ReactElement) => React.createElement(Provider, { store }, child);
}

// A mouse click on a part of the page that is not focusable itself, with the
// browser's focus fixup (jsdom has none): the nearest focusable ancestor gets
// the focus, or, without one, the focus falls back to the body.
function clickUnfocusable(dom: any, node: Element) {
  pointer(dom, node, 'pointerdown', 1, 1);
  const target = node.closest('[tabindex]') as HTMLElement | null;
  if (target) target.focus();
  else (dom.window.document.activeElement as HTMLElement | null)?.blur();
}

function pointer(dom: any, node: Element, type: string, x: number, y: number) {
  const event = new dom.window.MouseEvent(type, { bubbles: true, cancelable: true, clientX: x, clientY: y, button: 0, buttons: type === 'pointerup' ? 0 : 1 });
  Object.assign(event, { pointerId: 1, isPrimary: true, pointerType: 'mouse' });
  node.dispatchEvent(event);
}

test('Copy link copies the tab\'s #/streams link from an icon-only button with brief Copied feedback', async () => {
  await withDom(async (dom) => {
    (globalThis as any).fetch = async () => json({ session_id: SID, bridge_id: 'brg_1', instance: '', url: 'https://example.com/', title: 'Example',
      loading: false, can_go_back: false, can_go_forward: false, control: 'none', viewers: 0 });
    const copied: string[] = [];
    Object.defineProperty(dom.window.navigator, 'clipboard', { value: { writeText: async (text: string) => { copied.push(text); } }, configurable: true });
    const { createRoot } = await import('react-dom/client');
    const { BrowserAuxTab } = await import('../src/ui/components/browser/BrowserAuxTab.tsx');
    const { browserTabLink } = await import('../src/ui/components/browser/browserProtocol.ts');
    const inApp = await appProvider();
    const root = createRoot(dom.window.document.getElementById('root')!);
    const q = (id: string) => dom.window.document.querySelector(`[data-debug-id="${id}"]`) as any;
    try {
      await React.act(async () => root.render(inApp(React.createElement(BrowserAuxTab, {
        sessionId: SID, onBindSession: () => {}, onReset: () => {}, onTitle: () => {},
      }))));
      await settle();
      const button = q('browser-copy-link');
      assert.ok(button, 'the toolbar has Copy link');
      assert.ok(button.closest('[data-debug-id="browser-toolbar"]'));
      assert.equal(button.getAttribute('type'), 'button', 'beside the address, it never submits it');
      assert.equal(button.getAttribute('aria-label'), 'Copy link');
      assert.equal(button.getAttribute('title'), 'Copy link', 'the tooltip names it');
      assert.equal(button.textContent, '', 'icon only, no text label');
      assert.ok(button.querySelector('svg'));
      await React.act(async () => button.click());
      await settle();
      assert.deepEqual(copied, [`http://localhost/#/streams/${SID}`]);
      assert.equal(q('browser-copy-link').getAttribute('aria-label'), 'Copied');
      assert.equal(q('browser-copy-link').getAttribute('title'), 'Copied');
      assert.equal(browserTabLink(SID, 'https://h.example/'), `https://h.example/#/streams/${SID}`);
    } finally {
      await React.act(async () => root.unmount());
    }
  });
});

test('a bound Browser tab shows the page live, follows its title and forwards input only while it holds control', async () => {
  await withDom(async (dom) => {
    const requests: string[] = [];
    (globalThis as any).fetch = async (input: string, init?: RequestInit) => {
      const url = new URL(String(input), 'http://localhost');
      requests.push(`${init?.method || 'GET'} ${url.pathname}`);
      if (url.pathname === `/api/v1/browser/sessions/${SID}`) {
        return json({ session_id: SID, bridge_id: 'brg_1', instance: '', url: 'about:blank', title: '', loading: false,
          can_go_back: false, can_go_forward: false, control: 'none', viewers: 0 });
      }
      throw new Error(`unexpected fetch ${url.pathname}`);
    };
    const { createRoot } = await import('react-dom/client');
    const { BrowserAuxTab } = await import('../src/ui/components/browser/BrowserAuxTab.tsx');
    const inApp = await appProvider();
    const titles: string[] = [];
    const root = createRoot(dom.window.document.getElementById('root')!);
    const q = (id: string) => dom.window.document.querySelector(`[data-debug-id="${id}"]`) as any;
    try {
      await React.act(async () => root.render(inApp(React.createElement(BrowserAuxTab, {
        sessionId: SID, onBindSession: () => {}, onReset: () => {}, onTitle: (title: string) => titles.push(title),
      }))));
      await settle();
      assert.ok(q('browser-state-connecting'), 'connecting state before frames');
      const socket = FakeSocket.instances.at(-1)!;
      // Session cookie auth: no ws-ticket is minted and none rides the URL.
      assert.match(socket.url, new RegExp(`/api/v1/browser/sessions/${SID}/view$`));
      assert.ok(!requests.some((request) => request.includes('ws-ticket')), 'the viewer mints no ws-ticket');
      assert.ok(socket.url.startsWith('ws://'));

      await React.act(async () => {
        socket.open();
        socket.receive(hub('browser_viewer_hello', { session_id: SID, viewer: 'v1', bridge_id: 'brg_1', instance: 'inst_agent' }));
      });
      assert.equal(socket.sentOf('browser_viewer_viewport').length, 1, 'the viewport goes out right after hello');
      assert.equal(socket.sentOf('browser_viewer_viewport')[0].payload.visible, true);

      await React.act(async () => {
        socket.receive(hub('browser_tab_state', { session_id: SID, url: 'https://example.com/', title: 'Example Domain', loading: false, can_go_back: true, can_go_forward: false }));
        socket.receive(hub('browser_viewer_control_state', { control: 'agent' }));
        socket.receive(piece(1n, 0, 1, 'jpeg'));
      });
      await settle();
      assert.ok(!q('browser-state-connecting'), 'live once a frame is drawn');
      assert.deepEqual(socket.sentOf('browser_viewer_ack').map((m) => m.payload.frame_seq), [1], 'each drawn frame is acknowledged');
      assert.equal(q('browser-url').value, 'https://example.com/');
      assert.equal(titles.at(-1), 'Example Domain', 'the tab title follows the page title');
      assert.equal(q('browser-back').disabled, false);
      assert.equal(q('browser-forward').disabled, true);
      assert.equal(q('browser-control-state').textContent, 'Agent has control');
      assert.match(dom.window.document.body.textContent, /Agent session/);

      // Agent cursor with a click pulse.
      await React.act(async () => socket.receive(hub('browser_cursor', { session_id: SID, x: 0.5, y: 0.25, kind: 'click' })));
      const cursor = q('browser-agent-cursor');
      assert.ok(cursor, 'agent cursor shown');
      assert.equal(cursor.style.left, '50%');
      assert.equal(cursor.style.top, '25%');
      assert.ok(q('browser-agent-click'), 'click pulse');
      assert.ok(cursor.querySelector('svg'), 'cursor is an Icon glyph');

      // The control indicator is icon-only and says who has control.
      const viewport = q('browser-viewport');
      const toggle = q('browser-control-toggle');
      assert.equal(toggle.textContent, '', 'icon only');
      assert.ok(toggle.querySelector('svg'));
      assert.equal(toggle.getAttribute('aria-label'), 'Agent has control. Take control');
      assert.equal(toggle.getAttribute('title'), 'Agent has control. Take control');
      assert.equal(toggle.getAttribute('aria-pressed'), 'false');

      // Take control by hand: the request goes out, input waits for the Hub's confirmation.
      await React.act(async () => toggle.click());
      assert.deepEqual(socket.sentOf('browser_viewer_control').map((m) => m.payload.action), ['take']);
      await React.act(async () => pointer(dom, viewport, 'pointerdown', 100, 50));
      assert.equal(socket.sentOf('browser_viewer_input').length, 0, 'no input before control is confirmed');
      assert.equal(socket.sentOf('browser_viewer_control').length, 1, 'a click on the page right after sends no second take');

      await React.act(async () => socket.receive(hub('browser_viewer_control_state', { control: 'you' })));
      assert.equal(q('browser-control-toggle').getAttribute('aria-label'), 'You have control. Release');
      assert.equal(q('browser-control-toggle').getAttribute('aria-pressed'), 'true');
      assert.equal(q('browser-control-state').textContent, 'You have control');
      await React.act(async () => {
        pointer(dom, viewport, 'pointerdown', 100, 50);
        pointer(dom, viewport, 'pointerup', 100, 50);
      });
      const events = socket.sentOf('browser_viewer_input').flatMap((m) => m.payload.events);
      assert.deepEqual(events.map((e: any) => [e.kind, e.action, e.x, e.y]), [['pointer', 'down', 0.5, 0.4], ['pointer', 'up', 0.5, 0.4]]);

      // Release sends exactly one release and stops input locally.
      await React.act(async () => q('browser-control-toggle').click());
      assert.deepEqual(socket.sentOf('browser_viewer_control').map((m) => m.payload.action), ['take', 'release']);
      const afterRelease = socket.sentOf('browser_viewer_input').length;
      await React.act(async () => pointer(dom, viewport, 'pointerdown', 20, 20));
      assert.equal(socket.sentOf('browser_viewer_input').length, afterRelease, 'no input after Release');

      // Another viewer takes over: input stops.
      await React.act(async () => socket.receive(hub('browser_viewer_control_state', { control: 'another-viewer' })));
      const before = socket.sentOf('browser_viewer_input').length;
      await React.act(async () => pointer(dom, viewport, 'pointerdown', 10, 10));
      assert.equal(socket.sentOf('browser_viewer_input').length, before);
      assert.equal(q('browser-control-state').textContent, 'Someone else has control');

      // URL bar: enter navigates with a normalized address; history buttons send history.
      const input = q('browser-url');
      await React.act(async () => {
        input.focus();
        const setter = Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, 'value')!.set!;
        setter.call(input, 'docs.example.org/page');
        input.dispatchEvent(new dom.window.Event('input', { bubbles: true }));
      });
      await React.act(async () => input.form.dispatchEvent(new dom.window.Event('submit', { bubbles: true, cancelable: true })));
      assert.deepEqual(socket.sentOf('browser_viewer_navigate').map((m) => m.payload.url), ['https://docs.example.org/page']);
      await React.act(async () => q('browser-back').click());
      assert.deepEqual(socket.sentOf('browser_viewer_history').map((m) => m.payload.action), ['back']);

      // A failed navigation shows a notice; loading shows in the toolbar.
      await React.act(async () => {
        socket.receive(hub('browser_viewer_result', { ref: '', command: 'navigate', ok: false, code: 'navigation_failed' }));
        socket.receive(hub('browser_tab_state', { session_id: SID, url: 'https://example.com/', title: 'Example Domain', loading: true, can_go_back: true, can_go_forward: false }));
      });
      assert.equal(q('browser-notice').textContent, 'The page could not be loaded.');
      assert.equal(q('browser-reload').getAttribute('aria-busy'), 'true');

      // The session ends: the tab says so and offers another page.
      await React.act(async () => socket.receive(hub('browser_viewer_ended', { reason: 'tab_closed' })));
      assert.ok(q('browser-state-ended'));
      assert.match(q('browser-state-ended').textContent, /tab was closed/);
      assert.ok(q('browser-open-another'));
      assert.deepEqual(requests.filter((r) => r.startsWith('DELETE')), []);
    } finally {
      await React.act(async () => root.unmount());
    }
  });
});

test('control follows focus: focusing the page takes it, focus leaving the tab releases it after a pause, without flapping', async () => {
  await withDom(async (dom) => {
    (globalThis as any).fetch = async () => json({ session_id: SID, bridge_id: 'brg_1', instance: 'inst_agent', url: 'https://example.com/', title: 'Example',
      loading: false, can_go_back: false, can_go_forward: false, control: 'agent', viewers: 0 });
    const { createRoot } = await import('react-dom/client');
    const { BrowserAuxTab } = await import('../src/ui/components/browser/BrowserAuxTab.tsx');
    const { FOCUS_RELEASE_MS } = await import('../src/ui/components/browser/useFocusControl.ts');
    const inApp = await appProvider();
    const doc = dom.window.document;
    const outside = doc.createElement('button');
    outside.textContent = 'Elsewhere in the app';
    doc.body.appendChild(outside);
    const root = createRoot(doc.getElementById('root')!);
    const q = (id: string) => doc.querySelector(`[data-debug-id="${id}"]`) as any;
    const keyboard = () => doc.querySelector('[aria-label="Shared browser keyboard input"]') as any;
    try {
      await React.act(async () => root.render(inApp(React.createElement(BrowserAuxTab, {
        sessionId: SID, onBindSession: () => {}, onReset: () => {}, onTitle: () => {},
      }))));
      await settle();
      const socket = FakeSocket.instances.at(-1)!;
      const actions = () => socket.sentOf('browser_viewer_control').map((m) => m.payload.action);
      const hubControl = (control: string) => React.act(async () => socket.receive(hub('browser_viewer_control_state', { control })));
      await React.act(async () => {
        socket.open();
        socket.receive(hub('browser_viewer_hello', { session_id: SID, viewer: 'v1', bridge_id: 'brg_1', instance: 'inst_agent' }));
        socket.receive(hub('browser_viewer_control_state', { control: 'agent' }));
        socket.receive(piece(1n, 0, 1, 'jpeg'));
      });
      await settle();
      const viewport = q('browser-viewport');
      assert.equal(viewport.tabIndex, 0, 'the page area is focusable');

      // Hover never takes.
      await React.act(async () => pointer(dom, viewport, 'pointermove', 50, 50));
      await pause(FOCUS_RELEASE_MS + 50);
      assert.deepEqual(actions(), []);

      // Focusing the page takes control, even from the agent; once the Hub
      // confirms, the keyboard field holds the focus.
      await React.act(async () => viewport.focus());
      assert.deepEqual(actions(), ['take']);
      await hubControl('you');
      assert.equal(doc.activeElement, keyboard(), 'keys go to the page');

      // The tab's own toolbar and URL bar keep control.
      await React.act(async () => q('browser-url').focus());
      await pause(FOCUS_RELEASE_MS + 100);
      assert.deepEqual(actions(), ['take'], 'no release for the URL bar');
      await React.act(async () => keyboard().focus());
      await React.act(async () => q('browser-back').focus());
      await pause(FOCUS_RELEASE_MS + 100);
      assert.deepEqual(actions(), ['take'], 'no release for a toolbar button');

      // A click on a part of the tab that is not focusable itself (the status
      // row, a toolbar gap) focuses the tab root, not the body: control is kept.
      const tabRoot = q('browser-aux-tab');
      assert.equal(tabRoot.tabIndex, -1, 'the tab root takes the focus of clicks on its non-focusable parts');
      await React.act(async () => keyboard().focus());
      await React.act(async () => clickUnfocusable(dom, q('browser-status-row')));
      assert.equal(doc.activeElement, tabRoot);
      await pause(FOCUS_RELEASE_MS + 100);
      assert.deepEqual(actions(), ['take'], 'no release for a click on the status row');

      // A quick trip elsewhere and back does not flap.
      await React.act(async () => keyboard().focus());
      await React.act(async () => outside.focus());
      await pause(FOCUS_RELEASE_MS / 3);
      await React.act(async () => keyboard().focus());
      await pause(FOCUS_RELEASE_MS + 100);
      assert.deepEqual(actions(), ['take'], 'refocused within the pause');

      // Focus leaving the tab releases once, after the pause.
      await React.act(async () => outside.focus());
      await pause(FOCUS_RELEASE_MS / 3);
      assert.deepEqual(actions(), ['take'], 'not before the pause');
      await pause(FOCUS_RELEASE_MS);
      assert.deepEqual(actions(), ['take', 'release']);
      await hubControl('unclaimed');

      // The app window losing focus releases too.
      await React.act(async () => viewport.focus());
      assert.deepEqual(actions(), ['take', 'release', 'take']);
      await hubControl('you');
      const hasFocus = doc.hasFocus;
      doc.hasFocus = () => false;
      await React.act(async () => { dom.window.dispatchEvent(new dom.window.Event('blur')); });
      await pause(FOCUS_RELEASE_MS + 100);
      assert.deepEqual(actions(), ['take', 'release', 'take', 'release'], 'window blur releases');
      doc.hasFocus = hasFocus;
      await hubControl('unclaimed');

      // A manual Release while the page is focused stays released until the next focus.
      await React.act(async () => outside.focus());
      await React.act(async () => viewport.focus());
      await hubControl('you');
      assert.equal(doc.activeElement, keyboard());
      assert.deepEqual(actions().slice(4), ['take']);
      await React.act(async () => q('browser-control-toggle').click());
      assert.deepEqual(actions().slice(4), ['take', 'release']);
      await hubControl('unclaimed');
      await pause(FOCUS_RELEASE_MS + 100);
      assert.deepEqual(actions().slice(4), ['take', 'release'], 'no take back while focus stays on the indicator');
      await React.act(async () => viewport.focus());
      assert.deepEqual(actions().slice(4), ['take', 'release', 'take'], 'the next focus takes again');
      await hubControl('you');

      // A take the Hub answers with someone else's control does not swallow the next focus.
      await React.act(async () => q('browser-control-toggle').click());
      await hubControl('unclaimed');
      await React.act(async () => q('browser-url').focus());
      await React.act(async () => viewport.focus());
      assert.deepEqual(actions().slice(4), ['take', 'release', 'take', 'release', 'take']);
      await hubControl('another-viewer');
      await React.act(async () => pointer(dom, viewport, 'pointerdown', 10, 10));
      assert.deepEqual(actions().slice(4), ['take', 'release', 'take', 'release', 'take', 'take'], 'a click on the page asks again');
      await hubControl('you');

      // Closing the tab while holding control releases it before the socket closes.
      await React.act(async () => root.unmount());
      assert.deepEqual(actions().slice(4), ['take', 'release', 'take', 'release', 'take', 'take', 'release']);
      assert.equal(socket.readyState, 3);
    } finally {
      outside.remove();
      try { await React.act(async () => root.unmount()); } catch { /* already unmounted */ }
    }
  });
});

test('a touch on the page takes control without opening the on-screen keyboard', async () => {
  await withDom(async (dom) => {
    (globalThis as any).fetch = async () => json({ session_id: SID, bridge_id: 'brg_1', instance: '', url: 'https://example.com/', title: 'Example',
      loading: false, can_go_back: false, can_go_forward: false, control: 'none', viewers: 0 });
    const { createRoot } = await import('react-dom/client');
    const { BrowserAuxTab } = await import('../src/ui/components/browser/BrowserAuxTab.tsx');
    const inApp = await appProvider();
    const doc = dom.window.document;
    const root = createRoot(doc.getElementById('root')!);
    const q = (id: string) => doc.querySelector(`[data-debug-id="${id}"]`) as any;
    try {
      await React.act(async () => root.render(inApp(React.createElement(BrowserAuxTab, {
        sessionId: SID, onBindSession: () => {}, onReset: () => {}, onTitle: () => {}, isMobile: true,
      }))));
      await settle();
      const socket = FakeSocket.instances.at(-1)!;
      await React.act(async () => {
        socket.open();
        socket.receive(hub('browser_viewer_hello', { session_id: SID, viewer: 'v1', bridge_id: 'brg_1', instance: '' }));
        socket.receive(piece(1n, 0, 1, 'jpeg'));
      });
      await settle();
      const viewport = q('browser-viewport');
      await React.act(async () => {
        const event = new dom.window.MouseEvent('pointerdown', { bubbles: true, cancelable: true, clientX: 5, clientY: 5, button: 0, buttons: 1 });
        Object.assign(event, { pointerId: 2, isPrimary: true, pointerType: 'touch' });
        viewport.dispatchEvent(event);
        viewport.focus();
      });
      assert.deepEqual(socket.sentOf('browser_viewer_control').map((m) => m.payload.action), ['take'], 'one take for the tap');
      await React.act(async () => socket.receive(hub('browser_viewer_control_state', { control: 'you' })));
      assert.notEqual(doc.activeElement?.getAttribute('aria-label'), 'Shared browser keyboard input', 'the keyboard stays closed until a tap on a field');
    } finally {
      await React.act(async () => root.unmount());
    }
  });
});

test('a handshake Firefox holds back is not aborted; an open socket with no hello is retried with backoff', async (t) => {
  await withDom(async (dom) => {
    (globalThis as any).fetch = async (input: string) => {
      const url = new URL(String(input), 'http://localhost');
      if (url.pathname === `/api/v1/browser/sessions/${SID}`) {
        return json({ session_id: SID, bridge_id: 'brg_1', instance: '', url: 'about:blank', title: '', loading: false,
          can_go_back: false, can_go_forward: false, control: 'none', viewers: 0 });
      }
      throw new Error(`unexpected fetch ${url.pathname}`);
    };
    const savedRandom = Math.random;
    Math.random = () => 0; // no jitter: the full backoff ceiling
    t.mock.timers.enable({ apis: ['setTimeout'] });
    const { createRoot } = await import('react-dom/client');
    const { BrowserAuxTab } = await import('../src/ui/components/browser/BrowserAuxTab.tsx');
    const inApp = await appProvider();
    const root = createRoot(dom.window.document.getElementById('root')!);
    const tick = (ms: number) => React.act(async () => { t.mock.timers.tick(ms); });
    try {
      await React.act(async () => root.render(inApp(React.createElement(BrowserAuxTab, {
        sessionId: SID, onBindSession: () => {}, onReset: () => {}, onTitle: () => {},
      }))));
      await settle();
      const held = FakeSocket.instances.at(-1)!;
      // Firefox's delay-failed-reconnects can hold an upgrade for tens of seconds.
      await tick(60_000);
      assert.equal(held.readyState, 0, 'a handshake still opening at 60s is left alone');
      assert.equal(FakeSocket.instances.length, 1, 'no retry while the handshake is pending');
      await tick(15_000);
      assert.equal(held.readyState, 3, 'a handshake stuck past the guard is closed');

      // Once open, the Hub's hello is due within 10s; a silent socket is retried.
      await React.act(async () => held.onclose?.());
      await tick(1_000);
      await settle();
      const silent = FakeSocket.instances.at(-1)!;
      assert.notEqual(silent, held, 'first retry after 1s');
      await React.act(async () => silent.open());
      await tick(9_999);
      assert.equal(silent.readyState, 1);
      await tick(1);
      assert.equal(silent.readyState, 3, 'no hello within 10s of open closes the socket');
      await React.act(async () => silent.onclose?.());
      await tick(1_999);
      await settle();
      assert.equal(FakeSocket.instances.at(-1), silent, 'the second retry backs off to 2s');
      await tick(1);
      await settle();
      const live = FakeSocket.instances.at(-1)!;
      assert.notEqual(live, silent);

      // A hello is protocol-ready: the hello timer stops and the backoff resets.
      await React.act(async () => {
        live.open();
        live.receive(hub('browser_viewer_hello', { session_id: SID, viewer: 'v1', bridge_id: 'brg_1', instance: '' }));
      });
      await tick(30_000);
      assert.equal(live.readyState, 1, 'a socket that said hello stays open');
      await React.act(async () => { live.close(); live.onclose?.(); });
      await tick(1_000);
      await settle();
      assert.notEqual(FakeSocket.instances.at(-1), live, 'after a hello the retry starts again at 1s');
    } finally {
      await React.act(async () => root.unmount());
      t.mock.timers.reset();
      Math.random = savedRandom;
    }
  });
});

test('closing the tab closes its viewer socket and nothing more is sent', async () => {
  await withDom(async (dom) => {
    (globalThis as any).fetch = async (input: string) => {
      const url = new URL(String(input), 'http://localhost');
      return json({ session_id: SID, bridge_id: 'brg_1', instance: '', url: 'https://example.com/', title: 'Example', loading: false,
        can_go_back: false, can_go_forward: false, control: 'none', viewers: 0 });
    };
    const { createRoot } = await import('react-dom/client');
    const { BrowserAuxTab } = await import('../src/ui/components/browser/BrowserAuxTab.tsx');
    const inApp = await appProvider();
    const root = createRoot(dom.window.document.getElementById('root')!);
    await React.act(async () => root.render(inApp(React.createElement(BrowserAuxTab, {
      sessionId: SID, onBindSession: () => {}, onReset: () => {}, onTitle: () => {},
    }))));
    await settle();
    const socket = FakeSocket.instances.at(-1)!;
    await React.act(async () => {
      socket.open();
      socket.receive(hub('browser_viewer_hello', { session_id: SID, viewer: 'v1', bridge_id: 'brg_1', instance: '' }));
    });
    const sent = socket.sent.length;
    await React.act(async () => root.unmount());
    assert.equal(socket.readyState, 3, 'socket closed on unmount');
    assert.equal(socket.onmessage, null);
    assert.equal(socket.onclose, null);
    socket.receive(piece(1n, 0, 1, 'late frame'));
    await new Promise<void>((resolve) => setImmediate(resolve));
    assert.equal(socket.sent.length, sent, 'no ack or input after close');
    assert.equal(FakeSocket.instances.length, 1, 'no reconnect after close');
  });
});

test('the picker lists usable bridges and open pages and opens a session with a normalized address', async () => {
  await withDom(async (dom) => {
    const posts: unknown[] = [];
    const deletes: string[] = [];
    (globalThis as any).fetch = async (input: string, init?: RequestInit) => {
      const url = new URL(String(input), 'http://localhost');
      if (init?.method === 'DELETE') {
        deletes.push(url.pathname);
        return json({ closed: true });
      }
      if (url.pathname === '/api/v1/browser/bridges') {
        return json([
          { bridge_id: 'brg_old', label: 'Old', online: true, supported: false, sessions: 0 },
          { bridge_id: 'brg_off', label: 'Off', online: false, supported: true, sessions: 0 },
          { bridge_id: 'brg_1', label: 'Riverwood', online: true, supported: true, sessions: 1 },
        ]);
      }
      if (url.pathname === '/api/v1/browser/sessions' && init?.method === 'POST') {
        posts.push(JSON.parse(String(init.body)));
        return json({ session_id: SID2, bridge_id: 'brg_1', instance: '', url: 'https://example.com/', title: '', loading: true,
          can_go_back: false, can_go_forward: false, control: 'none', viewers: 0 }, 201);
      }
      if (url.pathname === '/api/v1/browser/sessions') {
        return json([{ session_id: SID, bridge_id: 'brg_1', instance: 'inst_agent', url: 'https://agent.test/', title: 'Agent page',
          loading: false, can_go_back: false, can_go_forward: false, control: 'agent', viewers: 0 }]);
      }
      throw new Error(`unexpected fetch ${url.pathname}`);
    };
    const { createRoot } = await import('react-dom/client');
    const { BrowserAuxTab } = await import('../src/ui/components/browser/BrowserAuxTab.tsx');
    const inApp = await appProvider();
    const bound: unknown[][] = [];
    const root = createRoot(dom.window.document.getElementById('root')!);
    const q = (id: string) => dom.window.document.querySelector(`[data-debug-id="${id}"]`) as any;
    try {
      await React.act(async () => root.render(inApp(React.createElement(BrowserAuxTab, {
        onBindSession: (...args: unknown[]) => bound.push(args), onReset: () => {}, onTitle: () => {},
      }))));
      await settle();
      assert.ok(q('browser-picker-bridge-brg_1'));
      assert.equal(q('browser-picker-bridge-brg_old'), null, 'bridges without browser sessions are not offered');
      assert.equal(q('browser-picker-bridge-brg_off'), null, 'offline bridges are not offered');
      assert.match(q(`browser-picker-session-${SID}`).textContent, /Agent page/);

      await React.act(async () => q(`browser-picker-session-${SID}`).click());
      assert.deepEqual(bound.at(-1), [SID, 'brg_1', 'Agent page', { preferStream: false }]);

      // An open page can be closed from the list without joining it.
      await React.act(async () => q(`browser-picker-close-${SID}`).click());
      await settle();
      assert.deepEqual(deletes, [`/api/v1/browser/sessions/${SID}`]);
      assert.equal(q(`browser-picker-session-${SID}`), null);

      const input = q('browser-picker-url');
      const setter = Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, 'value')!.set!;
      await React.act(async () => {
        setter.call(input, 'file:///etc/passwd');
        input.dispatchEvent(new dom.window.Event('input', { bubbles: true }));
      });
      await React.act(async () => q('browser-picker-form').dispatchEvent(new dom.window.Event('submit', { bubbles: true, cancelable: true })));
      assert.ok(q('browser-picker-error'));
      assert.equal(posts.length, 0);

      await React.act(async () => {
        setter.call(input, 'example.com');
        input.dispatchEvent(new dom.window.Event('input', { bubbles: true }));
      });
      await React.act(async () => q('browser-picker-form').dispatchEvent(new dom.window.Event('submit', { bubbles: true, cancelable: true })));
      await settle();
      assert.deepEqual(posts, [{ bridge_id: 'brg_1', url: 'https://example.com/' }], 'the web UI always opens a stream');
      assert.deepEqual(bound.at(-1), [SID2, 'brg_1', 'example.com', { preferStream: false }]);
      assert.equal(q('browser-picker-local-brg_1'), null);
    } finally {
      await React.act(async () => root.unmount());
    }
  });
});

test('a followed link opens on the preselected bridge at once; without a usable bridge it offers a new window', async () => {
  for (const usable of [true, false]) {
    await withDom(async (dom) => {
      const posts: unknown[] = [];
      (globalThis as any).fetch = async (input: string, init?: RequestInit) => {
        const url = new URL(String(input), 'http://localhost');
        if (url.pathname === '/api/v1/browser/bridges') {
          return json([{ bridge_id: 'brg_1', label: 'Riverwood', online: usable, supported: true, sessions: 0 }]);
        }
        if (url.pathname === '/api/v1/browser/sessions' && init?.method === 'POST') {
          posts.push(JSON.parse(String(init.body)));
          return json({ session_id: SID2, bridge_id: 'brg_1', instance: '', url: 'https://docs.example.com/a', title: '', loading: true,
            can_go_back: false, can_go_forward: false, control: 'none', viewers: 0 }, 201);
        }
        if (url.pathname === '/api/v1/browser/sessions') return json([]);
        throw new Error(`unexpected fetch ${url.pathname}`);
      };
      const { createRoot } = await import('react-dom/client');
      const { BrowserAuxTab } = await import('../src/ui/components/browser/BrowserAuxTab.tsx');
      const inApp = await appProvider();
      const bound: unknown[][] = [];
      const root = createRoot(dom.window.document.getElementById('root')!);
      const q = (id: string) => dom.window.document.querySelector(`[data-debug-id="${id}"]`) as any;
      try {
        await React.act(async () => root.render(inApp(React.createElement(BrowserAuxTab, {
          initialUrl: 'https://docs.example.com/a',
          onBindSession: (...args: unknown[]) => bound.push(args), onReset: () => {}, onTitle: () => {},
        }))));
        await settle();
        await settle();
        if (usable) {
          assert.deepEqual(posts, [{ bridge_id: 'brg_1', url: 'https://docs.example.com/a' }], 'opened once, without a click');
          assert.deepEqual(bound.at(-1)?.slice(0, 2), [SID2, 'brg_1']);
        } else {
          assert.equal(posts.length, 0);
          const elsewhere = q('browser-picker-open-elsewhere');
          assert.equal(elsewhere.getAttribute('href'), 'https://docs.example.com/a');
          assert.equal(elsewhere.getAttribute('target'), '_blank');
        }
      } finally {
        await React.act(async () => root.unmount());
      }
    });
  }
});

test('the new-tab launcher offers Browser (globe icon) and opens a fresh Browser tab', async () => {
  await withDom(async (dom) => {
    const { createRoot } = await import('react-dom/client');
    const { Provider } = await import('react-redux');
    const { configureStore } = await import('@reduxjs/toolkit');
    const { default: vault } = await import('../src/ui/store/vaultSlice.ts');
    const { AuxNewTabLauncher } = await import('../src/ui/components/auxiliary/AuxNewTabLauncher.tsx');
    // Loaded inside the DOM: react-dom detects input events when it first loads.
    const { AUX_TAB_ICONS } = await import('../src/ui/components/auxiliary/AuxTabStrip.tsx');
    assert.equal(AUX_TAB_ICONS.browser, 'globe');
    const store = configureStore({ reducer: { vault } });
    const selected: any[] = [];
    const root = createRoot(dom.window.document.getElementById('root')!);
    try {
      await React.act(async () => root.render(React.createElement(Provider, { store },
        React.createElement(AuxNewTabLauncher, { treeKey: 't', ownerAgentId: 'agent-a', bridgeId: 'brg_1', onSelect: (content: any, title?: string) => selected.push([content, title]) }))));
      const card = dom.window.document.querySelector('[data-debug-id="aux-launcher-card-browser"]') as any;
      assert.ok(card, 'Browser card in the launcher');
      assert.equal(card.disabled, false);
      assert.match(card.textContent, /Browser/);
      await React.act(async () => card.click());
      const [content, title] = selected.at(-1);
      assert.equal(content.type, 'browser');
      assert.equal(content.bridgeId, 'brg_1');
      assert.ok(isProvisionalBrowserSessionId(content.sessionId));
      assert.equal(title, 'Browser');
    } finally {
      await React.act(async () => root.unmount());
    }
  });
});

// ---- Desktop webview backing (desktop app + a bridge on this machine) -------

const LOCAL = 'brg_local';

test('backing selection: desktop only in the desktop app, for a local desktop-capable bridge, unless the tab prefers the stream', async () => {
  const { chooseBrowserBacking } = await import('../src/ui/components/browser/desktopBrowserHost.ts');
  const base = { host: true, local: true, bridgeDesktop: true, preferStream: false };
  assert.equal(chooseBrowserBacking(base), 'desktop');
  assert.equal(chooseBrowserBacking({ ...base, host: false }), 'stream', 'web UI and phones stream');
  assert.equal(chooseBrowserBacking({ ...base, local: false }), 'stream', 'a remote bridge streams');
  assert.equal(chooseBrowserBacking({ ...base, bridgeDesktop: false }), 'stream', 'a bridge without desktop sessions streams');
  assert.equal(chooseBrowserBacking({ ...base, preferStream: true }), 'stream', 'the tab was switched to the stream');
});

test('desktop view placement hides for no size, a hidden window, a non-live session or floating UI over it', async () => {
  const { desktopViewPlacement, placementKey } = await import('../src/ui/components/browser/desktopBrowserHost.ts');
  const rect = { left: 10.4, top: 20.6, width: 400, height: 300 };
  const shown = { pageVisible: true, live: true, covered: false };
  assert.deepEqual(desktopViewPlacement(rect, shown), { bounds: { x: 10, y: 21, width: 400, height: 300 }, visible: true });
  assert.equal(desktopViewPlacement({ ...rect, width: 0 }, shown).visible, false);
  assert.equal(desktopViewPlacement(undefined, shown).visible, false);
  assert.equal(desktopViewPlacement(rect, { ...shown, pageVisible: false }).visible, false);
  assert.equal(desktopViewPlacement(rect, { ...shown, live: false }).visible, false, 'the state card shows instead');
  assert.equal(desktopViewPlacement(rect, { ...shown, covered: true }).visible, false);
  assert.notEqual(placementKey(desktopViewPlacement(rect, shown)), placementKey(desktopViewPlacement(rect, { ...shown, covered: true })));
});

test('views of sessions no tab shows any more are destroyed and their sessions closed; open ones stay', async () => {
  const host = await import('../src/ui/components/browser/desktopBrowserHost.ts');
  const destroyed: string[] = [];
  const closed: string[] = [];
  host.noteDesktopBrowserView('bs_keep', LOCAL);
  host.noteDesktopBrowserView('bs_drop', LOCAL);
  const dropped = host.retainDesktopBrowserViews(new Set(['bs_keep', 'bs_stream_only']),
    { destroy: async (id: string) => { destroyed.push(id); return { ok: true }; } },
    async (id: string) => { closed.push(id); });
  assert.deepEqual(dropped, ['bs_drop']);
  assert.deepEqual(destroyed, ['bs_drop']);
  assert.deepEqual(closed, ['bs_drop'], 'a desktop session cannot outlive its view');
  assert.deepEqual([...host.hostedDesktopBrowserViews().keys()], ['bs_keep']);
  host.retainDesktopBrowserViews(new Set(), { destroy: async () => ({ ok: true }) }, async () => {});
  assert.equal(host.hostedDesktopBrowserViews().size, 0);

  // The opening address is used once, then the page's own.
  host.noteDesktopOpeningUrl('bs_new', 'https://first.test/');
  assert.equal(host.takeDesktopOpeningUrl('bs_new', ''), 'https://first.test/');
  assert.equal(host.takeDesktopOpeningUrl('bs_new', 'https://now.test/'), 'https://now.test/');
  assert.equal(host.takeDesktopOpeningUrl('bs_new', ''), 'about:blank');
});

test('the open Browser session ids come from every strip, bound tabs only', async () => {
  const { selectOpenBrowserSessionKey } = await import('../src/ui/store/auxPanesSlice.ts');
  const state = { auxPanes: { isOpen: true, agentPanes: {
    a: { tabs: [createAuxTab({ type: 'browser', sessionId: SID2 }), createAuxTab(newBrowserTabContent()), createAuxTab({ type: 'shell', sessionId: 'sh_1' })] },
    b: { tabs: [createAuxTab({ type: 'browser', sessionId: SID, preferStream: true }), createAuxTab({ type: 'browser', sessionId: SID2 })] },
  } } };
  assert.equal(selectOpenBrowserSessionKey(state), [SID, SID2].sort().join(' '));
  assert.equal(selectOpenBrowserSessionKey({ auxPanes: { isOpen: false, agentPanes: {} } }), '');
});

function fakeDesktopHost(overrides: Record<string, any> = {}) {
  const calls: any[] = [];
  const api: any = {
    schemaVersion: 1,
    create: async () => ({ ok: true }),
    relay: async () => ({ ok: true, endpoint: 'http://127.0.0.1:1/t/' }),
    localBridges: async () => { calls.push(['localBridges']); return { ok: true, bridgeIds: [LOCAL] }; },
    connectBridge: async (bridgeId: string) => { calls.push(['connectBridge', bridgeId]); return { ok: true }; },
    attach: async (sessionId: string, bridgeId: string, url: string) => { calls.push(['attach', sessionId, bridgeId, url]); return { ok: true, sessionId, targetId: 'T1' }; },
    setBounds: async (sessionId: string, bounds: any, visible: boolean) => { calls.push(['setBounds', sessionId, bounds, visible]); return { ok: true }; },
    update: async (sessionId: string, update: any) => { calls.push(['update', sessionId, update]); return { ok: true }; },
    destroy: async (sessionId: string) => { calls.push(['destroy', sessionId]); return { ok: true }; },
    ...overrides,
  };
  return { api, calls };
}

const pause = (ms: number) => React.act(async () => { await new Promise((resolve) => setTimeout(resolve, ms)); });

function bridgesReply() {
  return json([
    { bridge_id: LOCAL, label: 'This laptop', online: true, supported: true, desktop: true, sessions: 0 },
    { bridge_id: 'brg_far', label: 'Server', online: true, supported: true, desktop: true, sessions: 0 },
  ]);
}

test('in the desktop app the picker opens a local bridge\'s page in a desktop view, and anything else as a stream', async () => {
  await withDom(async (dom) => {
    const { resetLocalBrowserBridges } = await import('../src/ui/components/browser/desktopBrowserHost.ts');
    resetLocalBrowserBridges();
    const { api, calls } = fakeDesktopHost();
    dom.window.odinApi = { browserViews: api };
    const posts: any[] = [];
    let failDesktop = false;
    (globalThis as any).fetch = async (input: string, init?: RequestInit) => {
      const url = new URL(String(input), 'http://localhost');
      if (url.pathname === '/api/v1/browser/bridges') return bridgesReply();
      if (url.pathname === '/api/v1/browser/sessions' && init?.method === 'POST') {
        const body = JSON.parse(String(init.body));
        posts.push(body);
        if (body.backing === 'desktop' && failDesktop) return json({ code: 'conflict', message: 'bridge_too_old' }, 409);
        return json({ session_id: SID2, bridge_id: body.bridge_id, instance: '', url: body.url, title: '', loading: true,
          can_go_back: false, can_go_forward: false, control: 'none', viewers: 0, backing: body.backing || 'stream' }, 201);
      }
      if (url.pathname === '/api/v1/browser/sessions') return json([]);
      throw new Error(`unexpected fetch ${url.pathname}`);
    };
    const { createRoot } = await import('react-dom/client');
    const { BrowserAuxTab } = await import('../src/ui/components/browser/BrowserAuxTab.tsx');
    const inApp = await appProvider();
    const bound: unknown[][] = [];
    const q = (id: string) => dom.window.document.querySelector(`[data-debug-id="${id}"]`) as any;
    const setter = Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, 'value')!.set!;
    // A picker binds its tab once; the dock then remounts it, so each open
    // gets a fresh picker.
    const openAt = async (bridgeId: string, address: string, props: Record<string, unknown> = {}) => {
      const root = createRoot(dom.window.document.getElementById('root')!);
      try {
        await React.act(async () => root.render(inApp(React.createElement(BrowserAuxTab, {
          bridgeId: LOCAL, onBindSession: (...args: unknown[]) => bound.push(args), onReset: () => {}, onTitle: () => {}, ...props,
        }))));
        await settle();
        if (bridgeId === LOCAL && !props.preferStream) {
          assert.ok(q(`browser-picker-local-${LOCAL}`), 'the local bridge is marked as this computer');
          assert.equal(q('browser-picker-local-brg_far'), null);
        }
        await React.act(async () => q(`browser-picker-bridge-${bridgeId}`).querySelector('input').click());
        await React.act(async () => {
          setter.call(q('browser-picker-url'), address);
          q('browser-picker-url').dispatchEvent(new dom.window.Event('input', { bubbles: true }));
        });
        await React.act(async () => q('browser-picker-form').dispatchEvent(new dom.window.Event('submit', { bubbles: true, cancelable: true })));
        await settle();
      } finally {
        await React.act(async () => root.unmount());
      }
    };

    await openAt(LOCAL, 'example.com');
    assert.deepEqual(calls.filter((c) => c[0] === 'connectBridge'), [['connectBridge', LOCAL]], 'the relay is registered before the open');
    assert.deepEqual(posts.at(-1), { bridge_id: LOCAL, url: 'https://example.com/', backing: 'desktop' });
    assert.deepEqual(bound.at(-1), [SID2, LOCAL, 'example.com', { preferStream: false }]);

    await openAt('brg_far', 'example.org');
    assert.deepEqual(posts.at(-1), { bridge_id: 'brg_far', url: 'https://example.org/' }, 'a bridge on another computer streams');

    // The bridge or Hub refuses a desktop session: the page opens as a stream.
    failDesktop = true;
    await openAt(LOCAL, 'example.net');
    assert.deepEqual(posts.slice(-2), [
      { bridge_id: LOCAL, url: 'https://example.net/', backing: 'desktop' },
      { bridge_id: LOCAL, url: 'https://example.net/' },
    ]);
    failDesktop = false;

    // The relay cannot be registered (the bridge restarted, an older bridge): stream.
    api.connectBridge = async () => ({ ok: false, code: 'unavailable', error: 'no' });
    const before = posts.length;
    await openAt(LOCAL, 'example.io');
    assert.deepEqual(posts.slice(before), [{ bridge_id: LOCAL, url: 'https://example.io/' }]);

    // A tab switched to the stream keeps streaming.
    await openAt(LOCAL, 'example.com', { preferStream: true });
    assert.deepEqual(posts.at(-1), { bridge_id: LOCAL, url: 'https://example.com/' });
    assert.deepEqual(bound.at(-1), [SID2, LOCAL, 'example.com', { preferStream: true }]);
  });
});

test('a desktop-backed tab places the native view over its page area, follows control and cursor, hides on unmount and switches to the stream', async () => {
  await withDom(async (dom) => {
    const host = await import('../src/ui/components/browser/desktopBrowserHost.ts');
    host.resetLocalBrowserBridges();
    host.retainDesktopBrowserViews(new Set(), null, async () => {});
    const { api, calls } = fakeDesktopHost();
    dom.window.odinApi = { browserViews: api };
    const proto = dom.window.HTMLElement.prototype as any;
    const area = { left: 10, top: 90, right: 410, bottom: 390, width: 400, height: 300, x: 10, y: 90 };
    const originalRect = proto.getBoundingClientRect;
    proto.getBoundingClientRect = function (this: any) {
      if (this.dataset?.debugId === 'browser-desktop-area') return area;
      if (this.dataset?.debugId === 'test-menu') return { left: 300, top: 100, right: 380, bottom: 200, width: 80, height: 100, x: 300, y: 100 };
      return originalRect.call(this);
    };
    const posts: any[] = [];
    const deletes: string[] = [];
    (globalThis as any).fetch = async (input: string, init?: RequestInit) => {
      const url = new URL(String(input), 'http://localhost');
      if (init?.method === 'DELETE') { deletes.push(url.pathname); return json({ closed: true }); }
      if (url.pathname === '/api/v1/browser/bridges') return bridgesReply();
      if (url.pathname === `/api/v1/browser/sessions/${SID}`) {
        return json({ session_id: SID, bridge_id: LOCAL, instance: '', url: '', title: '', loading: true,
          can_go_back: false, can_go_forward: false, control: 'none', viewers: 0, backing: 'desktop' });
      }
      if (url.pathname === '/api/v1/browser/sessions' && init?.method === 'POST') {
        posts.push(JSON.parse(String(init.body)));
        return json({ session_id: SID2, bridge_id: LOCAL, instance: '', url: 'https://example.com/', title: '', loading: false,
          can_go_back: false, can_go_forward: false, control: 'none', viewers: 0, backing: 'stream' }, 201);
      }
      throw new Error(`unexpected fetch ${url.pathname}`);
    };
    host.noteDesktopOpeningUrl(SID, 'https://example.com/');
    const { createRoot } = await import('react-dom/client');
    const { BrowserAuxTab } = await import('../src/ui/components/browser/BrowserAuxTab.tsx');
    const inApp = await appProvider();
    const bound: unknown[][] = [];
    const root = createRoot(dom.window.document.getElementById('root')!);
    const q = (id: string) => dom.window.document.querySelector(`[data-debug-id="${id}"]`) as any;
    const bounds = () => calls.filter((c) => c[0] === 'setBounds');
    try {
      await React.act(async () => root.render(inApp(React.createElement(BrowserAuxTab, {
        sessionId: SID, onBindSession: (...args: unknown[]) => bound.push(args), onReset: () => {}, onTitle: () => {},
      }))));
      await settle();
      const socket = FakeSocket.instances.at(-1)!;
      await React.act(async () => {
        socket.open();
        socket.receive(hub('browser_viewer_hello', { session_id: SID, viewer: 'v_hub_9', bridge_id: LOCAL, instance: '', backing: 'desktop' }));
      });
      await settle();
      assert.ok(!q('browser-state-connecting'), 'live once the Hub says hello: no frames for a desktop session');
      assert.ok(q('browser-backing-desktop'), 'the status row says Desktop view');
      assert.deepEqual(calls.find((c) => c[0] === 'attach'), ['attach', SID, LOCAL, 'https://example.com/'], 'the view opens at the opening address');
      assert.equal(calls.filter((c) => c[0] === 'attach').length, 1);
      assert.equal(calls.filter((c) => c[0] === 'destroy').length, 0);
      await pause(80);
      assert.deepEqual(bounds().at(-1), ['setBounds', SID, { x: 10, y: 90, width: 400, height: 300 }, true], 'the view covers the page area');
      assert.ok(calls.some((c) => c[0] === 'update' && c[2].viewer === 'v_hub_9'), 'native input is reported as this viewer');

      // Control state frames the view; the agent cursor goes to the app.
      await React.act(async () => {
        socket.receive(hub('browser_viewer_control_state', { control: 'agent' }));
        socket.receive(hub('browser_cursor', { session_id: SID, x: 0.25, y: 0.5, kind: 'click' }));
      });
      await settle();
      assert.equal(q('browser-desktop-view').dataset.control, 'agent');
      assert.match(q('browser-desktop-view').className, /border-info/);
      assert.equal(q('browser-agent-cursor'), null, 'no DOM cursor under a native view');
      const cursor = calls.filter((c) => c[0] === 'update' && c[2].cursor).at(-1)[2].cursor;
      assert.deepEqual({ x: cursor.x, y: cursor.y, clicks: cursor.clicks }, { x: 0.25, y: 0.5, clicks: 1 });
      assert.ok(cursor.color && cursor.labelColor, 'token colors travel with the cursor');
      await React.act(async () => socket.receive(hub('browser_viewer_control_state', { control: 'you' })));
      assert.match(q('browser-desktop-view').className, /border-accent/);
      assert.equal(q('browser-control-toggle').getAttribute('aria-label'), 'You have control. Release');

      // A menu opening over the page area hides the view until it closes.
      const menu = dom.window.document.createElement('div');
      menu.setAttribute('role', 'menu');
      menu.dataset.debugId = 'test-menu';
      dom.window.document.body.appendChild(menu);
      await pause(80);
      assert.equal(bounds().at(-1)[3], false, 'hidden under floating UI');
      menu.remove();
      await pause(80);
      assert.equal(bounds().at(-1)[3], true);

      // Reconnecting shows the state card, so the view hides.
      await React.act(async () => socket.close());
      await React.act(async () => socket.onclose?.());
      await pause(80);
      assert.equal(bounds().at(-1)[3], false, 'hidden while not live');
      const next = FakeSocket.instances.at(-1)!;
      await pause(1100);
      const live = FakeSocket.instances.at(-1)!;
      await React.act(async () => {
        live.open();
        live.receive(hub('browser_viewer_hello', { session_id: SID, viewer: 'v_hub_9', bridge_id: LOCAL, instance: '', backing: 'desktop' }));
        live.receive(hub('browser_tab_state', { session_id: SID, url: 'https://example.com/', title: 'Example', loading: false, can_go_back: false, can_go_forward: false }));
      });
      assert.ok(next);
      await pause(80);
      assert.equal(bounds().at(-1)[3], true);

      // Switching to the stream reopens the page there and closes this session.
      const toggle = q('browser-backing-toggle');
      assert.equal(toggle.getAttribute('aria-label'), 'Show as stream');
      await React.act(async () => toggle.click());
      await settle();
      assert.deepEqual(posts, [{ bridge_id: LOCAL, url: 'https://example.com/' }]);
      assert.deepEqual(deletes, [`/api/v1/browser/sessions/${SID}`]);
      assert.deepEqual(bound.at(-1), [SID2, LOCAL, 'Example', { preferStream: true }]);

      // Leaving the tab hides the view; it is destroyed only when no tab shows it.
      await React.act(async () => root.unmount());
      assert.equal(bounds().at(-1)[3], false);
      assert.equal(calls.filter((c) => c[0] === 'destroy').length, 0);
      host.retainDesktopBrowserViews(new Set());
      await settle();
      assert.deepEqual(calls.filter((c) => c[0] === 'destroy'), [['destroy', SID]]);
    } finally {
      proto.getBoundingClientRect = originalRect;
      try { await React.act(async () => root.unmount()); } catch { /* already unmounted */ }
    }
  });
});

test('a desktop-backed tab takes control when its native view gains focus and releases when focus leaves the tab', async () => {
  await withDom(async (dom) => {
    const host = await import('../src/ui/components/browser/desktopBrowserHost.ts');
    const { FOCUS_RELEASE_MS } = await import('../src/ui/components/browser/useFocusControl.ts');
    host.resetLocalBrowserBridges();
    host.retainDesktopBrowserViews(new Set(), null, async () => {});
    let focusListener: ((event: { sessionId: string; focused: boolean }) => void) | undefined;
    let unsubscribed = 0;
    const { api } = fakeDesktopHost({
      onFocus: (callback: any) => { focusListener = callback; return () => { unsubscribed++; focusListener = undefined; }; },
    });
    dom.window.odinApi = { browserViews: api };
    (globalThis as any).fetch = async (input: string) => {
      const url = new URL(String(input), 'http://localhost');
      if (url.pathname === '/api/v1/browser/bridges') return bridgesReply();
      return json({ session_id: SID, bridge_id: LOCAL, instance: 'inst_agent', url: 'https://example.com/', title: 'Example', loading: false,
        can_go_back: false, can_go_forward: false, control: 'agent', viewers: 0, backing: 'desktop' });
    };
    const { createRoot } = await import('react-dom/client');
    const { BrowserAuxTab } = await import('../src/ui/components/browser/BrowserAuxTab.tsx');
    const inApp = await appProvider();
    const doc = dom.window.document;
    const outside = doc.createElement('button');
    doc.body.appendChild(outside);
    const root = createRoot(doc.getElementById('root')!);
    const q = (id: string) => doc.querySelector(`[data-debug-id="${id}"]`) as any;
    try {
      await React.act(async () => root.render(inApp(React.createElement(BrowserAuxTab, {
        sessionId: SID, onBindSession: () => {}, onReset: () => {}, onTitle: () => {},
      }))));
      await settle();
      const socket = FakeSocket.instances.at(-1)!;
      const actions = () => socket.sentOf('browser_viewer_control').map((m) => m.payload.action);
      const hubControl = (control: string) => React.act(async () => socket.receive(hub('browser_viewer_control_state', { control })));
      await React.act(async () => {
        socket.open();
        socket.receive(hub('browser_viewer_hello', { session_id: SID, viewer: 'v_hub_9', bridge_id: LOCAL, instance: 'inst_agent', backing: 'desktop' }));
        socket.receive(hub('browser_viewer_control_state', { control: 'agent' }));
      });
      await settle();
      assert.ok(focusListener, 'the tab listens for its native view\'s focus');
      assert.equal(q('browser-viewport').tabIndex, -1, 'the page is the native view, not the DOM area');
      const native = (sessionId: string, focused: boolean) => React.act(async () => focusListener!({ sessionId, focused }));

      // Another session's view says nothing about this tab.
      await native(SID2, true);
      assert.deepEqual(actions(), []);

      // Focusing the view takes control from the agent.
      await native(SID, true);
      assert.deepEqual(actions(), ['take']);
      await hubControl('you');
      assert.equal(q('browser-control-toggle').getAttribute('aria-pressed'), 'true');

      // Clicking the tab's own URL bar blurs the view but keeps control.
      await native(SID, false);
      await React.act(async () => q('browser-url').focus());
      await pause(FOCUS_RELEASE_MS + 100);
      assert.deepEqual(actions(), ['take']);
      await native(SID, true);
      assert.deepEqual(actions(), ['take'], 'no second take while holding');

      // A click on the frame around the view or the status row focuses the
      // tab root (not the body): the view's blur does not release.
      assert.equal(q('browser-aux-tab').tabIndex, -1);
      await native(SID, false);
      await React.act(async () => clickUnfocusable(dom, q('browser-status-row')));
      assert.equal(doc.activeElement, q('browser-aux-tab'));
      await pause(FOCUS_RELEASE_MS + 100);
      assert.deepEqual(actions(), ['take'], 'no release for a click on the status row');
      await native(SID, true);

      // The app window blurring while the view has focus is the view's own focus, not a leave.
      const hasFocus = doc.hasFocus;
      doc.hasFocus = () => false;
      await React.act(async () => { dom.window.dispatchEvent(new dom.window.Event('blur')); });
      await pause(FOCUS_RELEASE_MS + 100);
      assert.deepEqual(actions(), ['take']);

      // The view losing focus to nothing in the tab (the window lost focus) releases after the pause.
      await native(SID, false);
      await pause(FOCUS_RELEASE_MS / 3);
      assert.deepEqual(actions(), ['take']);
      await pause(FOCUS_RELEASE_MS);
      assert.deepEqual(actions(), ['take', 'release']);
      doc.hasFocus = hasFocus;
      await hubControl('unclaimed');

      // Focus moving to elsewhere in the app releases too.
      await native(SID, true);
      await hubControl('you');
      await native(SID, false);
      await React.act(async () => outside.focus());
      await pause(FOCUS_RELEASE_MS + 100);
      assert.deepEqual(actions(), ['take', 'release', 'take', 'release']);
      await hubControl('unclaimed');

      // Unmounting unsubscribes.
      await React.act(async () => root.unmount());
      assert.equal(unsubscribed, 1);
    } finally {
      outside.remove();
      try { await React.act(async () => root.unmount()); } catch { /* already unmounted */ }
    }
  });
});

test('a desktop-backed session outside the desktop app is not streamed and offers to reopen it as a stream', async () => {
  await withDom(async (dom) => {
    (globalThis as any).fetch = async (input: string) => {
      const url = new URL(String(input), 'http://localhost');
      return json({ session_id: SID, bridge_id: LOCAL, instance: '', url: 'https://example.com/', title: 'Example', loading: false,
        can_go_back: false, can_go_forward: false, control: 'none', viewers: 0, backing: 'desktop' });
    };
    const { createRoot } = await import('react-dom/client');
    const { BrowserAuxTab } = await import('../src/ui/components/browser/BrowserAuxTab.tsx');
    const inApp = await appProvider();
    const root = createRoot(dom.window.document.getElementById('root')!);
    const q = (id: string) => dom.window.document.querySelector(`[data-debug-id="${id}"]`) as any;
    try {
      await React.act(async () => root.render(inApp(React.createElement(BrowserAuxTab, {
        sessionId: SID, onBindSession: () => {}, onReset: () => {}, onTitle: () => {},
      }))));
      await settle();
      const socket = FakeSocket.instances.at(-1)!;
      await React.act(async () => {
        socket.open();
        socket.receive(hub('browser_viewer_hello', { session_id: SID, viewer: 'v1', bridge_id: LOCAL, instance: '', backing: 'desktop' }));
      });
      await settle();
      assert.ok(q('browser-desktop-elsewhere'), 'explains where the page is');
      assert.ok(q('browser-show-as-stream'), 'and offers the stream');
      assert.equal(q('browser-desktop-view'), null, 'no native view on the web');
      assert.equal(q('browser-backing-toggle').getAttribute('aria-label'), 'Show as stream');
    } finally {
      await React.act(async () => root.unmount());
    }
  });
});

test('a stream tab on the web shows no backing switch', async () => {
  await withDom(async (dom) => {
    (globalThis as any).fetch = async (input: string) => {
      const url = new URL(String(input), 'http://localhost');
      return json({ session_id: SID, bridge_id: 'brg_1', instance: '', url: 'https://example.com/', title: 'Example', loading: false,
        can_go_back: false, can_go_forward: false, control: 'none', viewers: 0, backing: 'stream' });
    };
    const { createRoot } = await import('react-dom/client');
    const { BrowserAuxTab } = await import('../src/ui/components/browser/BrowserAuxTab.tsx');
    const inApp = await appProvider();
    const root = createRoot(dom.window.document.getElementById('root')!);
    const q = (id: string) => dom.window.document.querySelector(`[data-debug-id="${id}"]`) as any;
    try {
      await React.act(async () => root.render(inApp(React.createElement(BrowserAuxTab, {
        sessionId: SID, onBindSession: () => {}, onReset: () => {}, onTitle: () => {},
      }))));
      await settle();
      const socket = FakeSocket.instances.at(-1)!;
      await React.act(async () => {
        socket.open();
        socket.receive(hub('browser_viewer_hello', { session_id: SID, viewer: 'v1', bridge_id: 'brg_1', instance: '', backing: 'stream' }));
      });
      await settle();
      assert.equal(q('browser-backing-toggle'), null);
      assert.equal(q('browser-desktop-elsewhere'), null);
      assert.equal(q('browser-backing-desktop'), null);
    } finally {
      await React.act(async () => root.unmount());
    }
  });
});

// ---- Shared browser setup (browser_unavailable) ----------------------------

test('bridge OS spellings normalize to linux, macos or windows, with a clean default', async () => {
  const { normalizeBridgeOs } = await import('../src/ui/components/browser/browserSetupGuide.ts');
  for (const value of ['Linux', 'linux', ' LINUX ']) assert.equal(normalizeBridgeOs(value), 'linux', value);
  for (const value of ['Darwin', 'darwin', 'mac', 'macOS', 'OSX']) assert.equal(normalizeBridgeOs(value), 'macos', value);
  for (const value of ['Windows', 'windows', 'win', 'win32']) assert.equal(normalizeBridgeOs(value), 'windows', value);
  for (const value of [undefined, null, '', 'FreeBSD', 42]) assert.equal(normalizeBridgeOs(value), 'linux', String(value));
  assert.equal(normalizeBridgeOs('Haiku', 'windows'), 'windows', 'the fallback is the caller\'s');
});

test('each OS guide names install options, ways to find the executable path and a path placeholder; no config.toml or restart', async () => {
  const { BRIDGE_OS_ORDER, browserSetupGuide } = await import('../src/ui/components/browser/browserSetupGuide.ts');
  assert.deepEqual([...BRIDGE_OS_ORDER], ['linux', 'macos', 'windows']);

  const linux = browserSetupGuide('linux');
  assert.equal(linux.label, 'Linux');
  const linuxCommands = linux.install.map((option) => option.command);
  for (const command of ['sudo apt install chromium', 'sudo dnf install chromium', 'nix profile install nixpkgs#chromium', 'npx playwright install chromium']) {
    assert.ok(linuxCommands.includes(command), command);
  }
  assert.ok(linux.findPath.some((option) => /^which chromium \|\| .*which google-chrome/.test(option.command)), 'which prints the path');
  assert.equal(linux.pathPlaceholder, '/usr/bin/chromium');

  const mac = browserSetupGuide('macos');
  assert.equal(mac.label, 'macOS');
  assert.ok(mac.install.some((option) => option.command === 'brew install --cask google-chrome'));
  assert.ok(mac.install.some((option) => option.command === 'brew install --cask chromium'));
  assert.deepEqual(mac.findPath.map((option) => option.command), [
    '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    '/Applications/Chromium.app/Contents/MacOS/Chromium',
  ]);
  assert.equal(mac.pathPlaceholder, '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome');

  const windows = browserSetupGuide('windows');
  assert.equal(windows.label, 'Windows');
  assert.ok(windows.install.some((option) => option.command === 'winget install Google.Chrome'));
  assert.ok(windows.install.some((option) => option.command === 'winget install Microsoft.Edge'));
  const windowsPaths = windows.findPath.map((option) => option.command);
  for (const command of ['C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe', 'C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe', 'where chrome']) {
    assert.ok(windowsPaths.includes(command), command);
  }
  assert.match(windows.findPathTip, /Properties.*Target/);
  assert.equal(windows.pathPlaceholder, 'C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe');

  for (const os of BRIDGE_OS_ORDER) {
    const guide = browserSetupGuide(os);
    const text = JSON.stringify(guide);
    assert.doesNotMatch(text, /service restart|config\.toml"|%APPDATA%/, `${os}: no manual config edit or restart step`);
    assert.ok(guide.troubleshooting.some((note) => note.includes('bridge browser:')), `${os}: points at the bridge log`);
    assert.ok(guide.troubleshooting.some((note) => note.includes('browser_cdp_port')), `${os}: covers a port conflict`);
    assert.ok(!guide.troubleshooting.some((note) => /desktop app/.test(note)), `${os}: no desktop note for a stream`);
    assert.ok(browserSetupGuide(os, { desktop: true }).troubleshooting.some((note) => /desktop app, so it must be running/.test(note)), `${os}: desktop note`);
  }
  // The guide is a fresh copy: callers cannot change the shared table.
  browserSetupGuide('linux').install.pop();
  browserSetupGuide('linux').findPath.pop();
  assert.equal(browserSetupGuide('linux').install.length, linux.install.length);
  assert.equal(browserSetupGuide('linux').findPath.length, linux.findPath.length);
});

test('a pasted path loses surrounding whitespace and the quotes Windows adds', async () => {
  const { cleanBrowserPath } = await import('../src/ui/components/browser/browserSetupGuide.ts');
  assert.equal(cleanBrowserPath('  /usr/bin/chromium \n'), '/usr/bin/chromium');
  assert.equal(cleanBrowserPath('"C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe"'), 'C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe');
  assert.equal(cleanBrowserPath(' " /opt/chrome " '), '/opt/chrome');
  assert.equal(cleanBrowserPath('/opt/"odd"/chrome'), '/opt/"odd"/chrome', 'inner quotes stay');
  assert.equal(cleanBrowserPath('   '), '');
});

test('parseBridgeBrowserConfig reads the GET/PUT reply and refuses other shapes', async () => {
  const { parseBridgeBrowserConfig } = await import('../src/ui/components/browser/browserSetupGuide.ts');
  const wire = { ok: true, configured_binary: '/opt/chrome', resolved_binary: '/opt/chrome', available: true, source: 'configured', problem: '' };
  const expected = { ok: true, error: '', configuredBinary: '/opt/chrome', resolvedBinary: '/opt/chrome', available: true, source: 'configured', problem: '' };
  assert.deepEqual(parseBridgeBrowserConfig({ data: wire }), expected, 'the {data} envelope');
  assert.deepEqual(parseBridgeBrowserConfig(wire), expected, 'the bare payload');
  assert.deepEqual(
    parseBridgeBrowserConfig({ ok: false, error: 'browser binary not found', configured_binary: '', resolved_binary: '', available: false, source: 'none', problem: 'no Chromium found' }),
    { ok: false, error: 'browser binary not found', configuredBinary: '', resolvedBinary: '', available: false, source: 'none', problem: 'no Chromium found' },
  );
  assert.equal(parseBridgeBrowserConfig({ ...wire, source: 'auto' }).source, 'auto');
  assert.equal(parseBridgeBrowserConfig({ ...wire, source: 'weird' }).source, 'none', 'an unknown source is none');
  assert.equal(parseBridgeBrowserConfig({ configured_binary: '', resolved_binary: '/usr/bin/chromium', available: true }).ok, true, 'ok defaults to true');
  for (const bad of [undefined, null, {}, { data: {} }, 'text', { configured_binary: '', resolved_binary: '' }, { ...wire, available: 'yes' }, { ...wire, configured_binary: 1 }]) {
    assert.throws(() => parseBridgeBrowserConfig(bad), /did not report its browser setting/, JSON.stringify(bad));
  }
});

test('browser setting status words, save results and error texts', async () => {
  const { bridgeBrowserErrorText, bridgeBrowserSavedText, bridgeBrowserStatus, parseBridgeBrowserConfig } = await import('../src/ui/components/browser/browserSetupGuide.ts');
  const ready = parseBridgeBrowserConfig({ configured_binary: '', resolved_binary: '/usr/bin/chromium', available: true, source: 'auto', problem: '' });
  const configured = parseBridgeBrowserConfig({ configured_binary: '/opt/chrome', resolved_binary: '/opt/chrome', available: true, source: 'configured', problem: '' });
  const missing = parseBridgeBrowserConfig({ configured_binary: '', resolved_binary: '', available: false, source: 'none', problem: 'no Chromium found' });

  assert.deepEqual(bridgeBrowserStatus({ online: false, config: ready }).word, 'Offline');
  assert.equal(bridgeBrowserStatus({ online: false }).tone, 'neutral');
  assert.equal(bridgeBrowserStatus({ online: true }).word, 'Loading');
  assert.deepEqual(bridgeBrowserStatus({ online: true, loadError: 'gone' }), { word: 'Unavailable', tone: 'danger', text: 'gone' });
  assert.deepEqual(bridgeBrowserStatus({ online: true, config: ready }).word, 'Ready');
  assert.equal(bridgeBrowserStatus({ online: true, config: ready }).tone, 'success');
  assert.match(bridgeBrowserStatus({ online: true, config: configured }).text, /saved path/);
  assert.deepEqual(bridgeBrowserStatus({ online: true, config: missing }), { word: 'Not found', tone: 'warning', text: 'no Chromium found' });

  assert.deepEqual(bridgeBrowserSavedText(configured), { tone: 'success', text: 'Saved. The bridge starts /opt/chrome for the next page.' });
  assert.match(bridgeBrowserSavedText(ready).text, /finds its browser on its own and starts \/usr\/bin\/chromium/);
  assert.deepEqual(bridgeBrowserSavedText(missing), { tone: 'warning', text: 'Saved, but the bridge has no browser to start yet. no Chromium found' });

  assert.equal(bridgeBrowserErrorText({ status: 400, message: 'browser binary does not exist: /nope' }, 'x'), 'browser binary does not exist: /nope');
  for (const status of [409, 503, 504]) {
    assert.match(bridgeBrowserErrorText({ status, message: 'bridge_offline' }, 'x'), /may be offline, or need an update/, String(status));
  }
  assert.equal(bridgeBrowserErrorText({ status: 500, message: 'boom' }, 'fallback'), 'boom');
  assert.equal(bridgeBrowserErrorText(undefined, 'fallback'), 'fallback');
});

test('the bridges list carries machine_os when the Hub sends it and leaves it undefined otherwise', async () => {
  await withDom(async () => {
    (globalThis as any).fetch = async () => json([
      { bridge_id: 'brg_mac', label: 'Studio', online: true, supported: true, sessions: 0, machine_os: 'Darwin' },
      { bridge_id: 'brg_blank', label: 'Blank', online: true, supported: true, sessions: 0, machine_os: '' },
      { bridge_id: 'brg_old', label: 'Old Hub', online: true, supported: true, sessions: 0 },
    ]);
    const { listBrowserBridges } = await import('../src/ui/components/browser/browserApi.ts');
    const rows = await listBrowserBridges();
    assert.deepEqual(rows.map((row) => [row.bridgeId, row.machineOs]), [['brg_mac', 'Darwin'], ['brg_blank', undefined], ['brg_old', undefined]]);
  });
});

test('a browser_unavailable open shows install and find-path tabs on the bridge\'s OS and saves the path inline; clearing works', async () => {
  await withDom(async (dom) => {
    const copied: string[] = [];
    Object.defineProperty(dom.window.navigator, 'clipboard', { value: { writeText: async (text: string) => { copied.push(text); } }, configurable: true });
    let refusal = 'browser_unavailable';
    const puts: { path: string; body: unknown }[] = [];
    let opens = 0;
    let putReply: () => Response = () => json({ ok: true, configured_binary: 'C:\\Chrome\\chrome.exe', resolved_binary: 'C:\\Chrome\\chrome.exe', available: true, source: 'configured', problem: '' });
    (globalThis as any).fetch = async (input: string, init?: RequestInit) => {
      const url = new URL(String(input), 'http://localhost');
      if (url.pathname === '/api/v1/browser/bridges') {
        return json([
          { bridge_id: 'brg_mac', label: 'Studio', online: true, supported: true, sessions: 0, machine_os: 'Darwin' },
          { bridge_id: 'brg_win', label: 'Tower', online: true, supported: true, sessions: 0, machine_os: 'Windows' },
        ]);
      }
      if (url.pathname === '/api/v1/browser/sessions' && init?.method === 'POST') { opens++; return json({ message: refusal }, 409); }
      if (url.pathname === '/api/v1/browser/sessions') return json([]);
      if (/^\/api\/v1\/bridges\/[^/]+\/browser$/.test(url.pathname) && init?.method === 'PUT') {
        puts.push({ path: url.pathname, body: JSON.parse(String(init.body)) });
        return putReply();
      }
      // A bridge too old for the setting: the field just starts empty.
      if (/^\/api\/v1\/bridges\/[^/]+\/browser$/.test(url.pathname)) return json({ message: 'bridge does not support browser_config' }, 409);
      throw new Error(`unexpected fetch ${url.pathname}`);
    };
    const { createRoot } = await import('react-dom/client');
    const { BrowserAuxTab } = await import('../src/ui/components/browser/BrowserAuxTab.tsx');
    const inApp = await appProvider();
    const root = createRoot(dom.window.document.getElementById('root')!);
    const q = (id: string) => dom.window.document.querySelector(`[data-debug-id="${id}"]`) as any;
    const submit = () => React.act(async () => q('browser-picker-form').dispatchEvent(new dom.window.Event('submit', { bubbles: true, cancelable: true })));
    const selectedTab = () => dom.window.document.querySelector('[data-debug-id^="browser-setup-tab-"][aria-selected="true"]')?.getAttribute('data-debug-id');
    const setter = Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, 'value')!.set!;
    const type = (input: any, value: string) => React.act(async () => {
      setter.call(input, value);
      input.dispatchEvent(new dom.window.Event('input', { bubbles: true }));
    });
    try {
      await React.act(async () => root.render(inApp(React.createElement(BrowserAuxTab, {
        bridgeId: 'brg_mac', onBindSession: () => {}, onReset: () => {}, onTitle: () => {},
      }))));
      await settle();
      await submit();
      await settle();
      assert.equal(q('browser-picker-error').textContent, 'The shared browser is not available on this bridge.');
      const card = q('browser-setup-guide');
      assert.ok(card, 'the setup card follows the refusal');
      assert.equal(selectedTab(), 'browser-setup-tab-macos', 'preselected to the bridge\'s OS');
      assert.equal(dom.window.document.querySelectorAll('[role="tab"]').length, 3);
      assert.match(q('browser-setup-macos-steps').textContent, /Install a Chromium-based browser/);
      assert.match(q('browser-setup-macos-steps').textContent, /Find the executable path/);
      assert.match(card.textContent, /brew install --cask google-chrome/);
      assert.equal(q('browser-setup-macos-find-0').textContent, '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome');
      assert.doesNotMatch(q('browser-setup-macos-steps').textContent, /config\.toml|restart/i, 'no manual config.toml or restart steps');
      assert.doesNotMatch(card.textContent, /ham-bridge service restart|browser_binary =/, 'no restart command or TOML snippet');
      assert.match(q('browser-setup-troubleshooting').textContent, /browser_cdp_port/);
      assert.doesNotMatch(card.textContent, /desktop app/, 'a stream open has no desktop note');
      assert.doesNotMatch(card.textContent, /[^\x20-\x7E\n]/, 'no emoji or text glyphs');
      assert.ok(card.querySelector('svg'), 'icons are Icon glyphs');
      assert.equal(q('browser-setup-settings-link').getAttribute('href'), '#/settings/bridges?bridge=brg_mac');
      assert.equal(q('browser-setup-path-input').getAttribute('placeholder'), '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome');
      assert.equal(q('browser-setup-path-save').disabled, true, 'nothing to save yet');
      assert.equal(q('browser-setup-path-auto'), null, 'no saved path to clear');

      // Another OS's steps are a tab away; commands copy.
      await React.act(async () => q('browser-setup-tab-windows').click());
      assert.equal(selectedTab(), 'browser-setup-tab-windows');
      assert.equal(q('browser-setup-macos-find-0'), null);
      assert.equal(q('browser-setup-windows-find-0').textContent, 'C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe');
      assert.match(q('browser-setup-path-input').getAttribute('placeholder'), /chrome\.exe$/, 'the placeholder follows the tab');
      await React.act(async () => q('browser-setup-windows-install-0-copy').click());
      await settle();
      assert.deepEqual(copied, ['winget install Google.Chrome']);
      assert.equal(q('browser-setup-windows-install-0-copy').getAttribute('aria-label'), 'Copied');

      // A path the bridge refuses shows its reason on the field.
      putReply = () => json({ message: 'browser binary does not exist: /nope' }, 400);
      await type(q('browser-setup-path-input'), ' "/nope" ');
      assert.equal(q('browser-setup-path-save').disabled, false);
      await React.act(async () => q('browser-setup-path-save').click());
      await settle();
      assert.deepEqual(puts.at(-1), { path: '/api/v1/bridges/brg_mac/browser', body: { browser_binary: '/nope' } }, 'trimmed, unquoted, to this bridge');
      assert.equal(q('browser-setup-path-error').textContent, 'browser binary does not exist: /nope');
      assert.equal(q('browser-setup-path-input').getAttribute('aria-invalid'), 'true');
      assert.ok(q('browser-setup-guide'), 'the card stays');

      // Enter saves without submitting the picker form; success says what happens next.
      putReply = () => json({ ok: true, configured_binary: '/opt/chrome', resolved_binary: '/opt/chrome', available: true, source: 'configured', problem: '' });
      await type(q('browser-setup-path-input'), '/opt/chrome');
      assert.equal(q('browser-setup-path-error'), null, 'typing clears the error');
      const opensBefore = opens;
      await React.act(async () => {
        q('browser-setup-path-input').dispatchEvent(new dom.window.KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true }));
      });
      await settle();
      assert.equal(opens, opensBefore, 'Enter in the path field does not open the page');
      assert.deepEqual(puts.at(-1)?.body, { browser_binary: '/opt/chrome' });
      assert.equal(q('browser-setup-path-result').textContent, 'Saved. The bridge starts /opt/chrome for the next page.');
      assert.ok(q('browser-setup-path-auto'), 'a saved path can go back to auto-detect');

      // An offline or older bridge gets a clear message, not a crash.
      putReply = () => json({ message: 'bridge_offline' }, 503);
      await React.act(async () => q('browser-setup-path-auto').click());
      await settle();
      assert.deepEqual(puts.at(-1)?.body, { browser_binary: '' }, 'auto-detect clears the path');
      assert.match(q('browser-setup-path-error').textContent, /may be offline, or need an update/);

      // Editing the address clears the card.
      await type(q('browser-picker-url'), 'example.com');
      assert.equal(q('browser-setup-guide'), null);

      // Switching bridges clears it too; the next refusal starts on that bridge's OS.
      await submit();
      await settle();
      assert.ok(q('browser-setup-guide'));
      await React.act(async () => q('browser-picker-bridge-brg_win').querySelector('input').click());
      assert.equal(q('browser-setup-guide'), null, 'cleared when the bridge changes');
      await submit();
      await settle();
      assert.equal(selectedTab(), 'browser-setup-tab-windows');
      assert.equal(q('browser-setup-settings-link').getAttribute('href'), '#/settings/bridges?bridge=brg_win');

      // The dismiss button hides it; any other refusal shows only its message.
      await React.act(async () => q('browser-setup-dismiss').click());
      assert.equal(q('browser-setup-guide'), null);
      refusal = 'bridge_offline';
      await submit();
      await settle();
      assert.ok(q('browser-picker-error'));
      assert.equal(q('browser-setup-guide'), null, 'only browser_unavailable shows setup steps');
    } finally {
      await React.act(async () => root.unmount());
    }
  });
});

test('switching a desktop page to the stream on a bridge without a browser shows the setup card for its OS', async () => {
  await withDom(async (dom) => {
    const posts: unknown[] = [];
    (globalThis as any).fetch = async (input: string, init?: RequestInit) => {
      const url = new URL(String(input), 'http://localhost');
      if (url.pathname === '/api/v1/browser/bridges') {
        return json([{ bridge_id: LOCAL, label: 'Laptop', online: true, supported: true, desktop: true, sessions: 1, machine_os: 'Windows' }]);
      }
      if (url.pathname === '/api/v1/browser/sessions' && init?.method === 'POST') {
        posts.push(JSON.parse(String(init.body)));
        return json({ message: 'browser_unavailable' }, 409);
      }
      if (url.pathname === `/api/v1/bridges/${LOCAL}/browser`) {
        return json({ ok: true, configured_binary: 'C:/Old/chrome.exe', resolved_binary: '', available: false, source: 'none', problem: 'browser binary does not exist' });
      }
      return json({ session_id: SID, bridge_id: LOCAL, instance: '', url: 'https://example.com/', title: 'Example', loading: false,
        can_go_back: false, can_go_forward: false, control: 'none', viewers: 0, backing: 'desktop' });
    };
    const { createRoot } = await import('react-dom/client');
    const { BrowserAuxTab } = await import('../src/ui/components/browser/BrowserAuxTab.tsx');
    const inApp = await appProvider();
    const bound: unknown[][] = [];
    const root = createRoot(dom.window.document.getElementById('root')!);
    const q = (id: string) => dom.window.document.querySelector(`[data-debug-id="${id}"]`) as any;
    try {
      await React.act(async () => root.render(inApp(React.createElement(BrowserAuxTab, {
        sessionId: SID, onBindSession: (...args: unknown[]) => bound.push(args), onReset: () => {}, onTitle: () => {},
      }))));
      await settle();
      const socket = FakeSocket.instances.at(-1)!;
      await React.act(async () => {
        socket.open();
        socket.receive(hub('browser_viewer_hello', { session_id: SID, viewer: 'v1', bridge_id: LOCAL, instance: '', backing: 'desktop' }));
      });
      await settle();
      await React.act(async () => q('browser-show-as-stream').click());
      await settle();
      assert.deepEqual(posts, [{ bridge_id: LOCAL, url: 'https://example.com/' }]);
      assert.equal(bound.length, 0, 'the tab keeps its session');
      assert.equal(q('browser-notice').textContent, 'The shared browser is not available on this bridge.');
      assert.ok(q('browser-setup-guide'), 'the setup card explains how to enable the stream');
      assert.equal(q('browser-setup-tab-windows').getAttribute('aria-selected'), 'true', 'on the bridge\'s OS');
      assert.doesNotMatch(q('browser-setup-guide').textContent, /desktop app/, 'the stream needs no desktop app');
      assert.equal(q('browser-setup-path-input').value, 'C:/Old/chrome.exe', 'the field shows the path the bridge holds');
      assert.ok(q('browser-setup-path-auto'), 'and offers auto-detect instead');
      assert.equal(q('browser-setup-settings-link').getAttribute('href'), `#/settings/bridges?bridge=${LOCAL}`);

      // Editing the address clears it.
      const input = q('browser-url');
      const setter = Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, 'value')!.set!;
      await React.act(async () => {
        input.focus();
        setter.call(input, 'example.org');
        input.dispatchEvent(new dom.window.Event('input', { bubbles: true }));
      });
      assert.equal(q('browser-setup-guide'), null);
    } finally {
      await React.act(async () => root.unmount());
    }
  });
});

// ---- Settings -> Bridges: Shared browser (REQ-BRW-CFG-3) -------------------

test('Settings shows the bridge browser as Ready, Not found, Offline or Unavailable and saves or clears the path', async () => {
  await withDom(async (dom) => {
    const requests: { method: string; path: string; body?: unknown }[] = [];
    let getReply: () => Response = () => json({ ok: true, configured_binary: '', resolved_binary: '/usr/bin/chromium', available: true, source: 'auto', problem: '' });
    let putReply: (body: any) => Response = (body) => json({ ok: true, configured_binary: body.browser_binary, resolved_binary: body.browser_binary || '/usr/bin/chromium',
      available: true, source: body.browser_binary ? 'configured' : 'auto', problem: '' });
    (globalThis as any).fetch = async (input: string, init?: RequestInit) => {
      const url = new URL(String(input), 'http://localhost');
      const method = init?.method || 'GET';
      const body = init?.body ? JSON.parse(String(init.body)) : undefined;
      requests.push({ method, path: url.pathname, body });
      if (!/^\/api\/v1\/bridges\/[^/]+\/browser$/.test(url.pathname)) throw new Error(`unexpected fetch ${url.pathname}`);
      return method === 'PUT' ? putReply(body) : getReply();
    };
    const { createRoot } = await import('react-dom/client');
    const { default: BridgeBrowserSettings } = await import('../src/ui/components/settings/BridgeBrowserSettings.tsx');
    const root = createRoot(dom.window.document.getElementById('root')!);
    const q = (suffix: string) => dom.window.document.querySelector(`[data-debug-id="settings-bridge-browser-brg_1${suffix}"]`) as any;
    const render = async (props: Record<string, unknown>) => {
      await React.act(async () => root.render(React.createElement(BridgeBrowserSettings, { bridgeId: 'brg_1', bridge: { machine_os: 'Linux' }, online: true, ...props })));
      await settle();
    };
    const setter = Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, 'value')!.set!;
    const type = (value: string) => React.act(async () => {
      const input = q('-path-field-input');
      setter.call(input, value);
      input.dispatchEvent(new dom.window.Event('input', { bubbles: true }));
    });
    try {
      // Ready, auto-detected.
      await render({});
      assert.deepEqual(requests.at(-1), { method: 'GET', path: '/api/v1/bridges/brg_1/browser', body: undefined });
      assert.equal(q('-pill').textContent, 'Ready');
      assert.equal(q('').getAttribute('data-state'), 'ready');
      assert.match(q('').textContent, /Shared browser/);
      assert.equal(q('-path').textContent, '/usr/bin/chromium');
      assert.equal(q('-source').textContent, 'Auto-detected');
      assert.equal(q('-path-field-input').value, '');
      assert.equal(q('-path-field-input').getAttribute('placeholder'), '/usr/bin/chromium');
      assert.equal(q('-path-field-auto'), null, 'nothing saved to clear');
      assert.equal(q('-help'), null, 'help stays folded while the browser is ready');
      assert.equal(q('-help-toggle').textContent, 'Install and find the path (Linux)');
      await React.act(async () => q('-help-toggle').click());
      assert.match(q('-help').textContent, /sudo apt install chromium/);
      assert.match(q('-help').textContent, /which chromium/);
      await React.act(async () => q('-help-toggle').click());
      assert.equal(q('-help'), null);
      assert.doesNotMatch(q('').textContent, /[^\x20-\x7E\n]/, 'no emoji or text glyphs');

      // Save a path: the bridge reports it as the configured browser.
      await type('  "/opt/chrome/chrome"  ');
      await React.act(async () => q('-path-field-save').click());
      await settle();
      assert.deepEqual(requests.at(-1), { method: 'PUT', path: '/api/v1/bridges/brg_1/browser', body: { browser_binary: '/opt/chrome/chrome' } });
      assert.equal(q('-pill').textContent, 'Ready');
      assert.equal(q('-path').textContent, '/opt/chrome/chrome');
      assert.equal(q('-source').textContent, 'Configured');
      assert.equal(q('-path-field-input').value, '/opt/chrome/chrome');
      assert.match(q('-path-field-result').textContent, /^Saved\. The bridge starts \/opt\/chrome\/chrome/);
      assert.equal(q('-path-field-save').disabled, true, 'unchanged path: nothing to save');

      // A path the bridge refuses: its reason on the field, the setting unchanged.
      putReply = () => json({ message: 'browser binary does not exist: /nope' }, 400);
      await type('/nope');
      await React.act(async () => q('-path-field-save').click());
      await settle();
      assert.equal(q('-path-field-error').textContent, 'browser binary does not exist: /nope');
      assert.equal(q('-path').textContent, '/opt/chrome/chrome');

      // Use auto-detect clears the path.
      putReply = (body) => json({ ok: true, configured_binary: body.browser_binary, resolved_binary: '/usr/bin/chromium', available: true, source: 'auto', problem: '' });
      await React.act(async () => q('-path-field-auto').click());
      await settle();
      assert.deepEqual(requests.at(-1)?.body, { browser_binary: '' });
      assert.equal(q('-source').textContent, 'Auto-detected');
      assert.equal(q('-path-field-input').value, '');
      assert.equal(q('-path-field-auto'), null);

      // Not found on a Windows bridge: the install and find-path help opens by itself.
      getReply = () => json({ ok: true, configured_binary: '', resolved_binary: '', available: false, source: 'none', problem: 'No Chromium-based browser found.' });
      await React.act(async () => root.unmount());
      const root2 = createRoot(dom.window.document.getElementById('root')!);
      try {
        await React.act(async () => root2.render(React.createElement(BridgeBrowserSettings, { bridgeId: 'brg_1', bridge: { machine_os: 'Windows' }, online: true })));
        await settle();
        assert.equal(q('-pill').textContent, 'Not found');
        assert.equal(q('-status').textContent, 'No Chromium-based browser found.');
        assert.ok(q('-status').querySelector('svg'), 'warning icon');
        assert.equal(q('-resolved'), null);
        assert.ok(q('-help'), 'help is open');
        assert.match(q('-help').textContent, /winget install Google\.Chrome/);
        assert.match(q('-help').textContent, /where chrome/);
        assert.equal(q('-path-field-input').getAttribute('placeholder'), 'C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe');
        await React.act(async () => q('-help-toggle').click());
        assert.equal(q('-help'), null, 'and folds on request');

        // An older or unreachable bridge: Unavailable with a clear message and a retry.
        getReply = () => json({ message: 'bridge does not support browser_config' }, 409);
        await React.act(async () => root2.render(React.createElement(BridgeBrowserSettings, { bridgeId: 'brg_1', bridge: { machine_os: 'Windows' }, online: false })));
        await settle();
        assert.equal(q('-pill').textContent, 'Offline');
        assert.equal(q('-path-field'), null, 'no field while offline');
        const before = requests.length;
        await React.act(async () => root2.render(React.createElement(BridgeBrowserSettings, { bridgeId: 'brg_1', bridge: { machine_os: 'Windows' }, online: true })));
        await settle();
        assert.equal(requests.length, before + 1);
        assert.equal(q('-pill').textContent, 'Unavailable');
        assert.match(q('-status').textContent, /may be offline, or need an update/);
        getReply = () => json({ ok: true, configured_binary: '', resolved_binary: 'C:\\Chrome\\chrome.exe', available: true, source: 'auto', problem: '' });
        await React.act(async () => q('-retry').click());
        await settle();
        assert.equal(q('-pill').textContent, 'Ready');
      } finally {
        await React.act(async () => root2.unmount());
      }
    } catch (error) {
      await React.act(async () => root.unmount()).catch(() => undefined);
      throw error;
    }
  });
});

test('a saved path that arrives after the person started typing does not overwrite the field', async () => {
  await withDom(async (dom) => {
    (globalThis as any).fetch = async () => { throw new Error('no fetch expected'); };
    const { createRoot } = await import('react-dom/client');
    const { BrowserPathField } = await import('../src/ui/components/browser/BrowserSetupSteps.tsx');
    const root = createRoot(dom.window.document.getElementById('root')!);
    const q = (id: string) => dom.window.document.querySelector(`[data-debug-id="${id}"]`) as any;
    const render = (props: Record<string, unknown>) => React.act(async () => root.render(React.createElement(BrowserPathField, {
      bridgeId: 'brg_1', placeholder: '/usr/bin/chromium', debugId: 'field', ...props,
    })));
    const setter = Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, 'value')!.set!;
    try {
      await render({ configuredBinary: '' });
      await render({ configuredBinary: '/old/chrome' });
      assert.equal(q('field-input').value, '/old/chrome', 'an untouched field shows the saved path');
      await React.act(async () => {
        setter.call(q('field-input'), '/typed/chrome');
        q('field-input').dispatchEvent(new dom.window.Event('input', { bubbles: true }));
      });
      await render({ configuredBinary: '/later/chrome' });
      assert.equal(q('field-input').value, '/typed/chrome', 'typing wins over a late prefill');
      assert.ok(q('field-auto'), 'the saved path still offers auto-detect');
      await render({ bridgeId: 'brg_2', configuredBinary: '/other/chrome' });
      assert.equal(q('field-input').value, '/other/chrome', 'another bridge starts from its own path');
    } finally {
      await React.act(async () => root.unmount());
    }
  });
});
