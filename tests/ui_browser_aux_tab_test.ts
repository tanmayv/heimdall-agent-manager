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
    { type: 'hello', sessionId: SID, viewer: 'v1', bridgeId: 'brg_1', instance: '' },
  );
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

function pointer(dom: any, node: Element, type: string, x: number, y: number) {
  const event = new dom.window.MouseEvent(type, { bubbles: true, cancelable: true, clientX: x, clientY: y, button: 0, buttons: type === 'pointerup' ? 0 : 1 });
  Object.assign(event, { pointerId: 1, isPrimary: true, pointerType: 'mouse' });
  node.dispatchEvent(event);
}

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
      if (url.pathname === '/api/v1/me/ws-ticket') return json({ ticket: 'tkt' });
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
      assert.match(socket.url, new RegExp(`/api/v1/browser/sessions/${SID}/view\\?ticket=tkt$`));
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

      // Without control, pointer input goes nowhere.
      const viewport = q('browser-viewport');
      await React.act(async () => pointer(dom, viewport, 'pointerdown', 100, 50));
      assert.equal(socket.sentOf('browser_viewer_input').length, 0);

      // Take control: the request goes out, input waits for the Hub's confirmation.
      const toggle = q('browser-control-toggle');
      assert.equal(toggle.textContent, 'Take control');
      await React.act(async () => toggle.click());
      assert.deepEqual(socket.sentOf('browser_viewer_control').map((m) => m.payload.action), ['take']);
      await React.act(async () => pointer(dom, viewport, 'pointerdown', 100, 50));
      assert.equal(socket.sentOf('browser_viewer_input').length, 0, 'no input before control is confirmed');

      await React.act(async () => socket.receive(hub('browser_viewer_control_state', { control: 'you' })));
      assert.equal(q('browser-control-toggle').textContent, 'Release');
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

test('closing the tab closes its viewer socket and nothing more is sent', async () => {
  await withDom(async (dom) => {
    (globalThis as any).fetch = async (input: string) => {
      const url = new URL(String(input), 'http://localhost');
      if (url.pathname === '/api/v1/me/ws-ticket') return json({ ticket: 'tkt' });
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
      assert.deepEqual(bound.at(-1), [SID, 'brg_1', 'Agent page']);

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
      assert.deepEqual(posts, [{ bridge_id: 'brg_1', url: 'https://example.com/' }]);
      assert.deepEqual(bound.at(-1), [SID2, 'brg_1', 'example.com']);
    } finally {
      await React.act(async () => root.unmount());
    }
  });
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
