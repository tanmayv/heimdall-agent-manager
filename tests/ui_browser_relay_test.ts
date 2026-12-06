// Desktop webview browser tabs: the scoped CDP relay (browserRelay.cts) and
// the Electron view manager (browserViews.cts), with fake targets and a fake
// Electron. The real-Electron + Playwright check is recorded on the task.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import crypto from 'node:crypto';
import vm from 'node:vm';
import { createRequire } from 'node:module';
import { EventEmitter } from 'node:events';
import { transformSync } from 'esbuild';

const nodeRequire = createRequire(import.meta.url);
const read = (path: string) => fs.readFileSync(new URL(`../${path}`, import.meta.url), 'utf8');

function loadCts(name: string, modules: Record<string, any> = {}) {
  const module = { exports: {} as any };
  const require = (id: string) => (id in modules ? modules[id] : nodeRequire(id));
  vm.runInNewContext(transformSync(read(`src/ui/electron/${name}.cts`), { loader: 'ts', format: 'cjs' }).code,
    { module, exports: module.exports, require, URL, Buffer, BigInt, setTimeout, clearTimeout, setImmediate, console });
  return module.exports;
}

const relayModule = loadCts('browserRelay');
const { BrowserRelay, pageCommandRefusal, relayNavigationAllowed } = relayModule;

const VERSION = { product: 'Chrome/152.0.0.0', userAgent: 'Mozilla/5.0 Chrome/152.0.0.0' };
const UI_TARGET = 'UI0000000000000000000000000000AA';

function fakeTarget(targetId: string, url = 'https://example.test/') {
  const calls: any[] = [];
  const counts: number[] = [];
  return {
    calls, counts,
    target: {
      targetId,
      info: () => ({ title: `Title ${targetId}`, url }),
      send: async (method: string, params: any, child?: string) => {
        calls.push({ method, params, child });
        if (method === 'Fail.me') throw new Error('target said no');
        return { echoed: method };
      },
      clientsChanged: (count: number) => counts.push(count),
    },
  };
}

async function startRelay() {
  const relay = new BrowserRelay({ version: () => VERSION, token: 'tok_test_123' });
  await relay.listen();
  return relay;
}

function rawRequest(port: number, path: string, headers: Record<string, string> = {}): Promise<{ status: number; body: string }> {
  return new Promise((resolve, reject) => {
    const req = http.request({ host: '127.0.0.1', port, path, headers }, (res) => {
      let body = '';
      res.on('data', (d) => { body += d; });
      res.on('end', () => resolve({ status: res.statusCode || 0, body }));
    });
    req.on('error', reject);
    req.end();
  });
}

// A tiny CDP client over Node's WebSocket.
async function cdpClient(url: string) {
  const ws = new WebSocket(url);
  const events: any[] = [];
  const waiters: Array<{ match: (m: any) => boolean; resolve: (m: any) => void }> = [];
  const pending = new Map<number, (m: any) => void>();
  let nextId = 1;
  ws.onmessage = (event: any) => {
    const message = JSON.parse(String(event.data));
    if (message.id !== undefined && pending.has(message.id)) { pending.get(message.id)!(message); pending.delete(message.id); return; }
    events.push(message);
    for (const waiter of [...waiters]) if (waiter.match(message)) { waiters.splice(waiters.indexOf(waiter), 1); waiter.resolve(message); }
  };
  const closed = new Promise<void>((resolve) => { ws.onclose = () => resolve(); });
  await new Promise<void>((resolve, reject) => { ws.onopen = () => resolve(); ws.onerror = () => reject(new Error(`could not open ${url}`)); });
  return {
    events, closed,
    send(method: string, params: any = {}, sessionId?: string): Promise<any> {
      const id = nextId++;
      return new Promise((resolve) => {
        pending.set(id, resolve);
        ws.send(JSON.stringify(sessionId ? { id, method, params, sessionId } : { id, method, params }));
      });
    },
    waitFor(match: (m: any) => boolean): Promise<any> {
      const found = events.find(match);
      if (found) return Promise.resolve(found);
      return new Promise((resolve) => waiters.push({ match, resolve }));
    },
    close() { ws.close(); return closed; },
  };
}

// Objects built inside the vm context have that context's prototypes.
const plain = (value: any) => (value === undefined ? undefined : JSON.parse(JSON.stringify(value)));
const same = (actual: any, expected: any, message?: string) => assert.deepEqual(plain(actual), plain(expected), message);

const tick = () => new Promise((resolve) => setTimeout(resolve, 20));

test('relay binds loopback only and requires the per-launch token', async () => {
  const relay = await startRelay();
  try {
    assert.equal(relay.server.address().address, '127.0.0.1');
    assert.match(relay.endpoint(), /^http:\/\/127\.0\.0\.1:\d+\/tok_test_123\/$/);
    const port = relay.port;
    assert.equal((await rawRequest(port, '/tok_test_123/json/version')).status, 200);
    assert.equal((await rawRequest(port, '/json/version')).status, 404);
    assert.equal((await rawRequest(port, '/wrong_token/json/version')).status, 404);
    // A web page (Origin header) or a rebound host name is refused even with the token.
    assert.equal((await rawRequest(port, '/tok_test_123/json/version', { Origin: 'https://evil.test' })).status, 403);
    assert.equal((await rawRequest(port, '/tok_test_123/json/version', { Host: `evil.test:${port}` })).status, 403);
    // The WebSocket endpoint needs the token too.
    const browserPath = `/devtools/browser/${relay.browserId}`;
    await assert.rejects(cdpClient(`ws://127.0.0.1:${port}${browserPath}`));
    await assert.rejects(cdpClient(`ws://127.0.0.1:${port}/nope${browserPath}`));
    // A random token is generated per relay when none is given.
    const other = new BrowserRelay({ version: () => VERSION });
    assert.ok(other.token.length >= 40 && other.token !== relay.token);
    const version = JSON.parse((await rawRequest(port, '/tok_test_123/json/version')).body);
    assert.equal(version.webSocketDebuggerUrl, `ws://127.0.0.1:${port}/tok_test_123${browserPath}`);
    assert.equal(version.Browser, VERSION.product);
  } finally { await relay.close(); }
});

test('relay lists and attaches only registered browser views, never the UI', async () => {
  const relay = await startRelay();
  const view = fakeTarget('VIEW1');
  relay.addTarget(view.target);
  try {
    const list = JSON.parse((await rawRequest(relay.port, '/tok_test_123/json/list')).body);
    same(list.map((t: any) => t.id), ['VIEW1']);
    assert.equal(list[0].webSocketDebuggerUrl, `ws://127.0.0.1:${relay.port}/tok_test_123/devtools/page/VIEW1`);
    // No page endpoint for an unregistered target such as the UI renderer.
    await assert.rejects(cdpClient(`ws://127.0.0.1:${relay.port}/tok_test_123/devtools/page/${UI_TARGET}`));

    const client = await cdpClient(relay.endpoint().replace('http://', 'ws://') + `devtools/browser/${relay.browserId}`);
    const version = await client.send('Browser.getVersion');
    assert.equal(version.result.product, VERSION.product);
    const targets = await client.send('Target.getTargets');
    same(targets.result.targetInfos.map((t: any) => [t.targetId, t.type]), [['VIEW1', 'page']]);
    assert.ok(targets.result.targetInfos[0].browserContextId, 'pages need a browserContextId for Playwright');
    assert.match((await client.send('Target.attachToTarget', { targetId: UI_TARGET, flatten: true })).error.message, /No target/);
    assert.match((await client.send('Target.getTargetInfo', { targetId: UI_TARGET })).error.message, /No target/);
    assert.match((await client.send('Target.attachToBrowserTarget')).error.message, /not available/);
    assert.match((await client.send('Target.createTarget', { url: 'about:blank' })).error.message, /cannot create/);
    assert.match((await client.send('Target.closeTarget', { targetId: 'VIEW1' })).error.message, /cannot close/);
    assert.match((await client.send('Target.attachToTarget', { targetId: 'VIEW1' })).error.message, /flatten/);
    assert.equal((await client.send('Target.getTargetInfo')).result.targetInfo.type, 'browser');

    // Auto-attach synthesizes a session per view, in flatten mode only.
    assert.match((await client.send('Target.setAutoAttach', { autoAttach: true, waitForDebuggerOnStart: true })).error.message, /flatten/);
    same((await client.send('Target.setAutoAttach', { autoAttach: true, waitForDebuggerOnStart: true, flatten: true })).result, {});
    const attached = await client.waitFor((m) => m.method === 'Target.attachedToTarget');
    assert.equal(attached.params.targetInfo.targetId, 'VIEW1');
    assert.equal(attached.params.waitingForDebugger, false);
    const sessionId = attached.params.sessionId;
    same(view.counts, [1]);

    // Commands on the synthesized session reach the view's own debugger session.
    const reply = await client.send('Runtime.evaluate', { expression: '1+1' }, sessionId);
    same(reply.result, { echoed: 'Runtime.evaluate' });
    assert.equal(reply.sessionId, sessionId);
    same(view.calls.at(-1), { method: 'Runtime.evaluate', params: { expression: '1+1' }, child: undefined });
    assert.equal((await client.send('Fail.me', {}, sessionId)).error.message, 'target said no');
    assert.match((await client.send('Runtime.evaluate', {}, 'NOT_A_SESSION')).error.message, /No session/);

    // Events from the view's root session arrive under the synthesized id.
    relay.dispatchEvent('VIEW1', 'Page.loadEventFired', { timestamp: 1 });
    const loaded = await client.waitFor((m) => m.method === 'Page.loadEventFired');
    assert.equal(loaded.sessionId, sessionId);

    // A child the view auto-attached (an iframe) is addressable by its own id.
    relay.dispatchEvent('VIEW1', 'Target.attachedToTarget', { sessionId: 'CHILD1', targetInfo: { targetId: 'IFRAME1', type: 'iframe' }, waitingForDebugger: true });
    const child = await client.waitFor((m) => m.method === 'Target.attachedToTarget' && m.params.sessionId === 'CHILD1');
    assert.equal(child.sessionId, sessionId);
    await client.send('Runtime.runIfWaitingForDebugger', {}, 'CHILD1');
    same(view.calls.at(-1), { method: 'Runtime.runIfWaitingForDebugger', params: {}, child: 'CHILD1' });
    relay.dispatchEvent('VIEW1', 'Runtime.executionContextCreated', { context: { id: 7 } }, 'CHILD1');
    assert.equal((await client.waitFor((m) => m.method === 'Runtime.executionContextCreated')).sessionId, 'CHILD1');
    relay.dispatchEvent('VIEW1', 'Target.detachedFromTarget', { sessionId: 'CHILD1' }, '');
    await client.waitFor((m) => m.method === 'Target.detachedFromTarget' && m.params.sessionId === 'CHILD1');
    assert.match((await client.send('Runtime.evaluate', {}, 'CHILD1')).error.message, /No session/);

    // Page sessions cannot reach other targets or browser-level domains.
    const callsBefore = view.calls.length;
    for (const [method, params] of [
      ['Target.getTargets', {}], ['Target.attachToTarget', { targetId: UI_TARGET, flatten: true }],
      ['Target.createTarget', { url: 'about:blank' }], ['Target.exposeDevToolsProtocol', { targetId: UI_TARGET }],
      ['Target.getTargetInfo', { targetId: UI_TARGET }], ['Browser.close', {}], ['Browser.getVersion', {}],
      ['Page.navigate', { url: 'file:///etc/passwd' }], ['Page.navigate', { url: 'chrome://settings' }],
      ['Page.setDownloadBehavior', { behavior: 'allow', downloadPath: '/tmp' }],
    ] as const) {
      const refused = await client.send(method, params, sessionId);
      assert.ok(refused.error, `${method} should be refused in a page session`);
    }
    assert.equal(view.calls.length, callsBefore, 'refused commands never reach the debugger');
    await client.send('Page.navigate', { url: 'https://example.test/next' }, sessionId);
    assert.equal(view.calls.at(-1).method, 'Page.navigate');

    // Detach, then disconnect: the view hears the client count drop to zero.
    await client.send('Target.detachFromTarget', { sessionId });
    await client.waitFor((m) => m.method === 'Target.detachedFromTarget' && m.params.sessionId === sessionId);
    same(view.counts, [1, 0]);
    await client.close();
  } finally { await relay.close(); }
});

test('relay announces views added and removed while a client is attached', async () => {
  const relay = await startRelay();
  try {
    const client = await cdpClient(`ws://127.0.0.1:${relay.port}/tok_test_123/devtools/browser/${relay.browserId}`);
    await client.send('Target.setDiscoverTargets', { discover: true });
    await client.send('Target.setAutoAttach', { autoAttach: true, waitForDebuggerOnStart: true, flatten: true });
    const view = fakeTarget('VIEW2');
    relay.addTarget(view.target);
    assert.equal((await client.waitFor((m) => m.method === 'Target.targetCreated')).params.targetInfo.targetId, 'VIEW2');
    const attached = await client.waitFor((m) => m.method === 'Target.attachedToTarget');
    relay.targetInfoChanged('VIEW2');
    await client.waitFor((m) => m.method === 'Target.targetInfoChanged');
    relay.removeTarget('VIEW2');
    const detached = await client.waitFor((m) => m.method === 'Target.detachedFromTarget');
    assert.equal(detached.params.sessionId, attached.params.sessionId);
    await client.waitFor((m) => m.method === 'Target.targetDestroyed');
    same((await client.send('Target.getTargets')).result.targetInfos, []);
    // Disconnecting resets nothing on a removed view.
    await client.close();
    await tick();
    same(view.counts, [1]);
  } finally { await relay.close(); }
});

test('page WebSocket is bound to its view and closes when the view goes', async () => {
  const relay = await startRelay();
  const view = fakeTarget('VIEW3');
  relay.addTarget(view.target);
  try {
    const page = await cdpClient(`ws://127.0.0.1:${relay.port}/tok_test_123/devtools/page/VIEW3`);
    same(view.counts, [1]);
    same((await page.send('DOM.getDocument')).result, { echoed: 'DOM.getDocument' });
    assert.match((await page.send('Target.getTargets')).error.message, /not available/);
    relay.dispatchEvent('VIEW3', 'Page.frameNavigated', { frame: {} });
    assert.equal((await page.waitFor((m) => m.method === 'Page.frameNavigated')).sessionId, undefined);
    relay.removeTarget('VIEW3');
    await page.closed;
  } finally { await relay.close(); }
});

test('relay WebSocket accepts fragmented and large messages and answers pings', async () => {
  const relay = await startRelay();
  const view = fakeTarget('VIEW4');
  relay.addTarget(view.target);
  try {
    const socket = net.connect(relay.port, '127.0.0.1');
    await new Promise((resolve) => socket.once('connect', resolve));
    const key = crypto.randomBytes(16).toString('base64');
    socket.write(`GET /tok_test_123/devtools/page/VIEW4 HTTP/1.1\r\nHost: 127.0.0.1:${relay.port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: ${key}\r\nSec-WebSocket-Version: 13\r\n\r\n`);
    let received = Buffer.alloc(0);
    socket.on('error', () => {});
    socket.on('data', (chunk) => { received = Buffer.concat([received, chunk]); });
    const frame = (opcode: number, payload: Buffer, fin = true) => {
      const mask = crypto.randomBytes(4);
      const masked = Buffer.from(payload.map((byte, i) => byte ^ mask[i & 3]));
      let header: Buffer;
      if (payload.length < 126) header = Buffer.from([(fin ? 0x80 : 0) | opcode, 0x80 | payload.length]);
      else if (payload.length < 65536) { header = Buffer.from([(fin ? 0x80 : 0) | opcode, 0x80 | 126, 0, 0]); header.writeUInt16BE(payload.length, 2); }
      else { header = Buffer.alloc(10); header[0] = (fin ? 0x80 : 0) | opcode; header[1] = 0x80 | 127; header.writeBigUInt64BE(BigInt(payload.length), 2); }
      return Buffer.concat([header, mask, masked]);
    };
    const big = 'x'.repeat(200_000);
    const text = Buffer.from(JSON.stringify({ id: 1, method: 'Runtime.evaluate', params: { expression: big } }));
    // Split across a text frame, a ping and a continuation, in one write.
    socket.write(Buffer.concat([frame(0x1, text.subarray(0, 70_000), false), frame(0x9, Buffer.from('hi')), frame(0x0, text.subarray(70_000), true)]));
    for (let i = 0; i < 100 && !received.includes(Buffer.from('"echoed"')); i++) await tick();
    assert.ok(received.includes(Buffer.from('HTTP/1.1 101')), 'upgrade accepted');
    assert.ok(received.includes(Buffer.from([0x8a, 0x02, 0x68, 0x69])), 'pong echoes the ping payload');
    assert.ok(received.includes(Buffer.from('{"id":1,"result":{"echoed":"Runtime.evaluate"}}')));
    assert.equal(view.calls[0].params.expression.length, big.length);
    // An unmasked client frame is a protocol error: the relay closes.
    const closed = new Promise((resolve) => socket.once('close', resolve));
    socket.write(Buffer.from([0x81, 0x02, 0x7b, 0x7d]));
    await closed;
  } finally { await relay.close(); }
});

test('page command and navigation filters', () => {
  assert.equal(relayNavigationAllowed('https://example.test/'), true);
  assert.equal(relayNavigationAllowed('http://127.0.0.1:3000/x'), true);
  assert.equal(relayNavigationAllowed('about:blank'), true);
  for (const url of ['file:///etc/passwd', 'chrome://gpu', 'devtools://devtools/x', 'javascript:alert(1)', 'about:config', '', 42]) {
    assert.equal(relayNavigationAllowed(url), false, String(url));
  }
  assert.equal(pageCommandRefusal('Target.setAutoAttach', { autoAttach: true, flatten: true }), '');
  assert.equal(pageCommandRefusal('Target.getTargetInfo', {}), '');
  assert.equal(pageCommandRefusal('Runtime.evaluate', {}), '');
  for (const method of ['Target.getTargets', 'Target.attachToTarget', 'Target.attachToBrowserTarget', 'Target.sendMessageToTarget',
    'Target.setDiscoverTargets', 'Target.createBrowserContext', 'Browser.close', 'Browser.setDownloadBehavior', 'SystemInfo.getInfo', 'Tethering.bind', 'Tracing.start']) {
    assert.notEqual(pageCommandRefusal(method, {}), '', method);
  }
});

// ---------------------------------------------------------------------------
// browserViews.cts with a fake Electron
// ---------------------------------------------------------------------------

function fakeElectron() {
  const partitions = new Map<string, any>();
  const createdViews: any[] = [];
  const session = {
    fromPartition(name: string) {
      if (!partitions.has(name)) {
        let ua = 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Ninjy/0.5.124 Chrome/152.0.7977.169 Electron/44.10.0 Safari/537.36';
        const ses: any = {
          name, requestFilter: null, permissionRequest: null, permissionCheck: null,
          getUserAgent: () => ua, setUserAgent: (value: string) => { ua = value; },
          webRequest: { onBeforeRequest: (fn: any) => { ses.requestFilter = fn; } },
          setPermissionRequestHandler: (fn: any) => { ses.permissionRequest = fn; },
          setPermissionCheckHandler: (fn: any) => { ses.permissionCheck = fn; },
          handlers: {} as Record<string, Function>,
          on: (name: string, fn: Function) => { ses.handlers[name] = fn; },
        };
        partitions.set(name, ses);
      }
      return partitions.get(name);
    },
  };
  let nextTarget = 1;
  // hold() keeps the next debugger attach unanswered until release().
  const gate: any = { wait: Promise.resolve(), release: () => {} };
  gate.hold = () => { gate.wait = new Promise<void>((resolve) => { gate.release = () => { gate.wait = Promise.resolve(); resolve(); }; }); };
  class WebContentsView {
    options: any; bounds: any = null; visible = true; webContents: any;
    constructor(options: any) {
      this.options = options;
      const wc: any = new EventEmitter();
      const dbg: any = new EventEmitter();
      const targetId = `REAL${nextTarget++}`;
      dbg.attached = false; dbg.attachCount = 0; dbg.commands = [];
      dbg.attach = () => { if (dbg.attached) throw new Error('already attached'); dbg.attached = true; dbg.attachCount++; };
      dbg.detach = () => { dbg.attached = false; };
      dbg.isAttached = () => dbg.attached;
      dbg.sendCommand = async (method: string, params: any, sessionId?: string) => {
        dbg.commands.push({ method, params, sessionId });
        if (method === 'Target.getTargetInfo') {
          await gate.wait;
          return { targetInfo: { targetId, type: 'page' } };
        }
        return {};
      };
      wc.debugger = dbg;
      wc.loaded = [] as string[];
      wc.loadURL = async (url: string) => { wc.loaded.push(url); };
      wc.getTitle = () => 'Page'; wc.getURL = () => wc.loaded.at(-1) || '';
      wc.setWindowOpenHandler = (fn: any) => { wc.openHandler = fn; };
      wc.closed = false; wc.close = () => { wc.closed = true; }; wc.isDestroyed = () => wc.closed;
      this.webContents = wc;
      createdViews.push(this);
    }
    setBounds(bounds: any) { this.bounds = bounds; }
    setVisible(visible: boolean) { this.visible = visible; }
  }
  const uiContents: any = new EventEmitter();
  uiContents.zoom = 1;
  uiContents.getZoomFactor = () => uiContents.zoom;
  const win: any = new EventEmitter();
  win.destroyed = false;
  win.isDestroyed = () => win.destroyed;
  win.webContents = uiContents;
  win.children = [] as any[];
  win.contentView = {
    addChildView: (view: any) => win.children.push(view),
    removeChildView: (view: any) => { win.children = win.children.filter((v: any) => v !== view); },
  };
  return { session, WebContentsView, win, partitions, createdViews, gate };
}

function installViews(electron = fakeElectron()) {
  const handlers = new Map<string, Function>();
  const views = loadCts('browserViews', { './browserRelay.cjs': relayModule }).installBrowserViews({
    WebContentsView: electron.WebContentsView, session: electron.session, getWindow: () => electron.win,
    handle: (channel: string, fn: Function) => handlers.set(channel, fn), chromeVersion: '152.0.7977.169', log: () => {},
  });
  return { electron, handlers, views };
}

test('browser views: isolated partition, sandboxed, no preload or node', async () => {
  const { electron, handlers, views } = installViews();
  try {
    same([...handlers.keys()].sort(), [
      'heimdall-browser-view:create', 'heimdall-browser-view:destroy', 'heimdall-browser-view:relay', 'heimdall-browser-view:set-bounds',
    ]);
    const created = await handlers.get('heimdall-browser-view:create')!('bs_123', 'https://example.test/');
    same(created, { ok: true, sessionId: 'bs_123', targetId: 'REAL1' });
    const view = electron.createdViews[0];
    const prefs = view.options.webPreferences;
    assert.equal(prefs.partition, 'persist:heimdall-browser');
    assert.equal(prefs.sandbox, true);
    assert.equal(prefs.contextIsolation, true);
    assert.equal(prefs.nodeIntegration, false);
    assert.equal(prefs.nodeIntegrationInSubFrames, false);
    assert.equal(prefs.webviewTag, false);
    assert.equal('preload' in prefs, false);
    same(view.webContents.loaded, ['https://example.test/']);
    assert.equal(view.webContents.debugger.isAttached(), true);
    assert.equal(electron.win.children.length, 1);
    assert.equal(view.visible, false, 'hidden until the renderer positions it');

    // The partition drops the Electron/app tokens, refuses file: and every permission.
    const ses = electron.partitions.get('persist:heimdall-browser');
    assert.doesNotMatch(ses.getUserAgent(), /Electron|Ninjy/);
    assert.match(ses.getUserAgent(), /Chrome\/152/);
    const decide = (url: string) => { let out: any; ses.requestFilter({ url }, (r: any) => { out = r; }); return out.cancel; };
    assert.equal(decide('https://example.test/a.js'), false);
    assert.equal(decide('wss://example.test/socket'), false);
    assert.equal(decide('file:///etc/passwd'), true);
    assert.equal(decide('chrome://settings'), true);
    let granted: any; ses.permissionRequest(null, 'media', (g: boolean) => { granted = g; });
    assert.equal(granted, false);
    assert.equal(ses.permissionCheck(), false);
    let prevented = false; let cancelled = false;
    ses.handlers['will-download']({ preventDefault: () => { prevented = true; } }, { cancel: () => { cancelled = true; } });
    assert.ok(prevented && cancelled, 'page-started downloads are cancelled, no save dialog');

    // Popups never open windows; allowed URLs load in the same tab.
    same(view.webContents.openHandler({ url: 'https://example.test/popup' }), { action: 'deny' });
    same(view.webContents.openHandler({ url: 'file:///etc/passwd' }), { action: 'deny' });
    same(view.webContents.loaded, ['https://example.test/', 'https://example.test/popup']);

    // The relay sees exactly this view.
    same([...views.relay.targets.keys()], ['REAL1']);
    const relay = await handlers.get('heimdall-browser-view:relay')!();
    assert.equal(relay.ok, true);
    assert.match(relay.endpoint, /^http:\/\/127\.0\.0\.1:\d+\/[A-Za-z0-9_-]{40,}\/$/);
  } finally { await views.dispose(); }
});

test('browser views: input validation, limits, bounds and teardown', async () => {
  const { electron, handlers, views } = installViews();
  const create = handlers.get('heimdall-browser-view:create')!;
  const setBounds = handlers.get('heimdall-browser-view:set-bounds')!;
  const destroy = handlers.get('heimdall-browser-view:destroy')!;
  try {
    assert.equal((await create('../evil', 'https://example.test/')).ok, false);
    assert.equal((await create('', 'https://example.test/')).ok, false);
    assert.equal((await create({}, 'https://example.test/')).ok, false);
    assert.equal((await create('bs_file', 'file:///etc/passwd')).ok, false);
    assert.equal((await create('bs_js', 'javascript:alert(1)')).ok, false);
    assert.equal(electron.createdViews.length, 0);
    assert.equal((await create('bs_blank')).ok, true);
    same(electron.createdViews[0].webContents.loaded, ['about:blank']);
    // Creating the same session again reuses its view.
    assert.equal((await create('bs_blank', 'https://example.test/')).targetId, 'REAL1');
    assert.equal(electron.createdViews.length, 1);
    for (let i = 1; i < 8; i++) assert.equal((await create(`bs_${i}`, 'https://example.test/')).ok, true);
    assert.match((await create('bs_9', 'https://example.test/')).error, /At most 8/);

    // Bounds are CSS pixels scaled by the window zoom; zero size hides the view.
    electron.win.webContents.zoom = 1.25;
    same(await setBounds('bs_blank', { x: 10, y: 20, width: 400, height: 300 }, true), { ok: true });
    const view = electron.createdViews[0];
    same(view.bounds, { x: 13, y: 25, width: 500, height: 375 });
    assert.equal(view.visible, true);
    await setBounds('bs_blank', { x: 10, y: 20, width: 400, height: 300 }, false);
    assert.equal(view.visible, false);
    await setBounds('bs_blank', { x: 0, y: 0, width: 0, height: 0 }, true);
    assert.equal(view.visible, false);
    assert.equal((await setBounds('bs_blank', { x: 'a', y: 0, width: 1, height: 1 })).ok, false);
    assert.equal((await setBounds('bs_blank', { x: Infinity, y: 0, width: 1, height: 1 })).ok, false);
    assert.equal((await setBounds('bs_missing', { x: 0, y: 0, width: 1, height: 1 })).ok, false);

    // A departed client's debugger state is dropped by detach + re-attach.
    const dbg = view.webContents.debugger;
    const relayTarget = views.relay.targets.get('REAL1');
    relayTarget.clientsChanged(1);
    assert.equal(dbg.attachCount, 1);
    relayTarget.clientsChanged(0);
    await tick();
    assert.equal(dbg.attachCount, 2);
    assert.equal(dbg.isAttached(), true);

    // Debugger events reach the relay under the view's target id.
    let seen: any = null;
    const original = views.relay.dispatchEvent.bind(views.relay);
    views.relay.dispatchEvent = (...args: any[]) => { seen = args; return original(...args); };
    dbg.emit('message', {}, 'Page.loadEventFired', { timestamp: 2 }, '');
    same(seen, ['REAL1', 'Page.loadEventFired', { timestamp: 2 }, '']);

    // Destroy closes the page, detaches the debugger and unregisters it.
    same(await destroy('bs_blank'), { ok: true });
    assert.equal(view.webContents.closed, true);
    assert.equal(dbg.isAttached(), false);
    assert.equal(views.relay.targets.has('REAL1'), false);
    assert.equal(electron.win.children.includes(view), false);
    same(await destroy('bs_blank'), { ok: true });

    // A new document in the app window drops every remaining view; a hash
    // route change does not.
    electron.win.webContents.emit('did-start-navigation', { isMainFrame: true, isSameDocument: true, url: 'https://ui.test/#/x' });
    assert.equal(views.views.size, 7);
    electron.win.webContents.emit('did-start-navigation', { isMainFrame: false, isSameDocument: false, url: 'https://frame.test/' });
    assert.equal(views.views.size, 7);
    electron.win.webContents.emit('did-start-navigation', { isMainFrame: true, isSameDocument: false, url: 'https://ui.test/' });
    assert.equal(views.views.size, 0);
    assert.equal(views.relay.targets.size, 0);
    assert.ok(electron.createdViews.every((v: any) => v.webContents.closed));
  } finally { await views.dispose(); }
});

test('browser views: overlapping creates for one session make one view and one target', async () => {
  const { electron, handlers, views } = installViews();
  const create = handlers.get('heimdall-browser-view:create')!;
  try {
    const [first, second] = await Promise.all([create('bs_dup', 'https://example.test/'), create('bs_dup', 'https://example.test/')]);
    assert.equal(first.ok, true);
    same(second, first);
    assert.equal(electron.createdViews.length, 1);
    assert.equal(electron.win.children.length, 1);
    same([...views.relay.targets.keys()], [first.targetId]);
    // After destroy nothing is left in the window or on the relay.
    same(await handlers.get('heimdall-browser-view:destroy')!('bs_dup'), { ok: true });
    assert.equal(electron.win.children.length, 0);
    assert.equal(views.relay.targets.size, 0);
    assert.ok(electron.createdViews[0].webContents.closed);
    // Overlapping creates for different sessions cannot get past the limit.
    const results = await Promise.all(Array.from({ length: 10 }, (_, i) => create(`bs_many_${i}`, 'https://example.test/')));
    assert.equal(results.filter((r: any) => r.ok).length, 8);
    assert.equal(views.relay.targets.size, 8);
    assert.equal(electron.win.children.length, 8);
  } finally { await views.dispose(); }
});

test('browser views: destroy while create is pending leaves no view and no target', async () => {
  const { electron, handlers, views } = installViews();
  const create = handlers.get('heimdall-browser-view:create')!;
  const destroy = handlers.get('heimdall-browser-view:destroy')!;
  try {
    const pending = create('bs_race', 'https://example.test/');
    same(destroy('bs_race'), { ok: true });
    const result = await pending;
    assert.equal(result.ok, false);
    assert.equal(views.views.size, 0);
    assert.equal(views.relay.targets.size, 0);
    assert.equal(electron.win.children.length, 0);
    assert.ok(electron.createdViews.every((v: any) => v.webContents.closed));

    // Destroy after the view exists but before the debugger answers.
    const before = electron.createdViews.length;
    electron.gate.hold();
    const slow = create('bs_race2', 'https://example.test/');
    await tick();
    const view = electron.createdViews.at(-1);
    assert.equal(electron.createdViews.length, before + 1, 'view created, debugger not answered yet');
    destroy('bs_race2');
    electron.gate.release();
    assert.equal((await slow).ok, false);
    assert.equal(views.relay.targets.size, 0);
    assert.equal(electron.win.children.length, 0);
    assert.equal(view.webContents.closed, true);
    assert.equal(view.webContents.debugger.isAttached(), false);

    // The session id can be opened again afterwards; bounds set while it is
    // pending apply when the view exists.
    const again = create('bs_race', 'https://example.test/');
    same(handlers.get('heimdall-browser-view:set-bounds')!('bs_race', { x: 1, y: 2, width: 30, height: 40 }, true), { ok: true });
    assert.equal((await again).ok, true);
    const reopened = electron.createdViews.at(-1);
    same(reopened.bounds, { x: 1, y: 2, width: 30, height: 40 });
    assert.equal(reopened.visible, true);
    assert.equal(views.relay.targets.size, 1);
  } finally { await views.dispose(); }
});

test('main process registers browser views through the origin-checked bridgeHandler', () => {
  const main = read('src/ui/electron/main.cts');
  assert.match(main, /installBrowserViews\(\{[\s\S]*?handle: bridgeHandler,[\s\S]*?\}\)/);
  // No app-wide debugging port or pipe, ever.
  assert.doesNotMatch(main, /remote-debugging/);
  for (const name of ['browserViews', 'browserRelay']) assert.doesNotMatch(read(`src/ui/electron/${name}.cts`), /remote-debugging-(port|pipe)['"]/);
  // The preload only forwards to the four fixed channels.
  const preload = read('src/ui/electron/preload.cts');
  const channels = [...preload.matchAll(/'(heimdall-browser-view:[a-z-]+)'/g)].map((m) => m[1]).sort();
  same(channels, ['heimdall-browser-view:create', 'heimdall-browser-view:destroy', 'heimdall-browser-view:relay', 'heimdall-browser-view:set-bounds']);
});
