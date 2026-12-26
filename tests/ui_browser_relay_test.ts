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
    { module, exports: module.exports, require, URL, Buffer, BigInt, setTimeout, clearTimeout, setImmediate, console, process });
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

function rawRequest(port: number, path: string, headers: Record<string, string> = {}): Promise<{ status: number; body: string; headers: http.IncomingHttpHeaders }> {
  return new Promise((resolve, reject) => {
    const req = http.request({ host: '127.0.0.1', port, path, headers }, (res) => {
      let body = '';
      res.on('data', (d) => { body += d; });
      res.on('end', () => resolve({ status: res.statusCode || 0, body, headers: res.headers }));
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
    const versionReply = await rawRequest(port, '/tok_test_123/json/version');
    assert.equal(versionReply.status, 200);
    // A plain length, never chunked: DevTools clients and the bridge proxy read it.
    assert.equal(versionReply.headers['content-length'], String(Buffer.byteLength(versionReply.body)));
    assert.equal(versionReply.headers['transfer-encoding'], undefined);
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
          userAgentSet: false, getUserAgent: () => ua, setUserAgent: (value: string) => { ua = value; ses.userAgentSet = true; },
          webRequest: {
            onBeforeRequest: (fn: any) => { ses.requestFilter = fn; },
            onBeforeSendHeaders: (_filter: any, fn: any) => { ses.sendHeaders = fn; },
          },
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
      wc.scripts = [] as string[];
      wc.executeJavaScript = async (code: string) => { wc.scripts.push(code); };
      wc.closed = false; wc.close = () => { wc.closed = true; }; wc.isDestroyed = () => wc.closed;
      this.webContents = wc;
      createdViews.push(this);
    }
    background = '';
    setBounds(bounds: any) { this.bounds = bounds; }
    setVisible(visible: boolean) { this.visible = visible; }
    setBackgroundColor(color: string) { this.background = color; }
  }
  // A window.open popup as Electron hands it to did-create-window.
  const popups: any[] = [];
  const popup = () => {
    const win: any = new EventEmitter();
    const wc: any = new EventEmitter();
    wc.loaded = [] as string[];
    wc.loadURL = async (url: string) => { wc.loaded.push(url); };
    wc.setWindowOpenHandler = (fn: any) => { wc.openHandler = fn; };
    win.webContents = wc;
    win.destroyed = false;
    win.isDestroyed = () => win.destroyed;
    win.destroy = () => { if (win.destroyed) return; win.destroyed = true; win.emit('closed'); };
    popups.push(win);
    return win;
  };
  const uiContents: any = new EventEmitter();
  uiContents.zoom = 1;
  uiContents.getZoomFactor = () => uiContents.zoom;
  const win: any = new EventEmitter();
  win.destroyed = false;
  win.isDestroyed = () => win.destroyed;
  win.webContents = uiContents;
  win.children = [] as any[];
  win.contentView = {
    // Adding a child again moves it to the top, like Electron.
    addChildView: (view: any) => { win.children = win.children.filter((v: any) => v !== view); win.children.push(view); },
    removeChildView: (view: any) => { win.children = win.children.filter((v: any) => v !== view); },
  };
  return { session, WebContentsView, win, partitions, createdViews, gate, popup, popups };
}

function installViews(electron = fakeElectron(), extra: Record<string, any> = {}) {
  const handlers = new Map<string, Function>();
  const views = loadCts('browserViews', { './browserRelay.cjs': relayModule }).installBrowserViews({
    WebContentsView: electron.WebContentsView, session: electron.session, getWindow: () => electron.win,
    handle: (channel: string, fn: Function) => handlers.set(channel, fn), chromeVersion: '152.0.7977.169', log: () => {},
    ...extra,
  });
  return { electron, handlers, views };
}

test('browser views: isolated partition, sandboxed, no preload or node', async () => {
  const { electron, handlers, views } = installViews();
  try {
    same([...handlers.keys()].sort(), [
      'heimdall-browser-view:attach', 'heimdall-browser-view:connect-bridge', 'heimdall-browser-view:create', 'heimdall-browser-view:destroy',
      'heimdall-browser-view:local-bridges', 'heimdall-browser-view:relay', 'heimdall-browser-view:set-bounds', 'heimdall-browser-view:update',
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

    // The partition refuses file: and every permission.
    const ses = electron.partitions.get('persist:heimdall-browser');
    // The user agent is Electron's native one, untouched: sign-in pages accept
    // it, and a rewritten one is refused.
    assert.equal(ses.getUserAgent(), 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Ninjy/0.5.124 Chrome/152.0.7977.169 Electron/44.10.0 Safari/537.36');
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

    // Target links load in the same tab; other schemes do nothing (popups:
    // see the popup tests).
    same(view.webContents.openHandler({ url: 'https://example.test/popup', disposition: 'foreground-tab' }), { action: 'deny' });
    same(view.webContents.openHandler({ url: 'file:///etc/passwd', disposition: 'new-window' }), { action: 'deny' });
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

const viewsModule = loadCts('browserViews', { './browserRelay.cjs': relayModule });

test('browser views: no request header rewriting, and the relay reports the partition\'s native user agent', async () => {
  const { electron, handlers, views } = installViews();
  try {
    assert.equal((await handlers.get('heimdall-browser-view:create')!('bs_ua', 'https://example.test/')).ok, true);
    const ses = electron.partitions.get('persist:heimdall-browser');
    assert.equal(ses.userAgentSet, false, 'the partition keeps its own user agent');
    assert.equal(ses.sendHeaders, undefined, 'no onBeforeSendHeaders hook');
    const ua = ses.getUserAgent();
    assert.match(ua, /Chrome\/152\.0\.7977\.169 Electron\/44\.10\.0/);
    const { endpoint } = await handlers.get('heimdall-browser-view:relay')!();
    const url = new URL(endpoint);
    const version = JSON.parse((await rawRequest(Number(url.port), `${url.pathname}json/version`)).body);
    assert.equal(version['User-Agent'], ua);
    const client = await cdpClient(`ws://127.0.0.1:${url.port}${url.pathname}devtools/browser/${views.relay.browserId}`);
    try { assert.equal((await client.send('Browser.getVersion')).result.userAgent, ua); } finally { await client.close(); }
  } finally { await views.dispose(); }
});

test('browser views: popup decisions for every disposition', () => {
  const { windowOpenDecision, popupWindowOptions, MAX_POPUPS_PER_VIEW } = viewsModule;
  assert.equal(MAX_POPUPS_PER_VIEW, 2);
  const url = 'https://accounts.example.test/o/oauth2/auth';
  assert.equal(windowOpenDecision({ url, disposition: 'new-window' }, 0), 'popup');
  assert.equal(windowOpenDecision({ url: 'http://127.0.0.1:3000/cb', disposition: 'new-window' }, 1), 'popup');
  assert.equal(windowOpenDecision({ url, disposition: 'new-window' }, 2), 'deny', 'over the cap');
  assert.equal(windowOpenDecision({ url, disposition: 'foreground-tab' }, 0), 'navigate');
  assert.equal(windowOpenDecision({ url, disposition: 'background-tab' }, 0), 'navigate');
  assert.equal(windowOpenDecision({ url, disposition: 'foreground-tab', postBody: { data: [] } }, 0), 'navigate');
  assert.equal(windowOpenDecision({ url, disposition: 'other' }, 0), 'navigate');
  assert.equal(windowOpenDecision({ url, disposition: 'default' }, 2), 'navigate', 'in place is not a popup');
  for (const bad of ['file:///etc/passwd', 'about:blank', 'javascript:alert(1)', 'chrome://gpu', 'data:text/html,x', '']) {
    for (const disposition of ['new-window', 'foreground-tab', 'background-tab', 'other']) {
      assert.equal(windowOpenDecision({ url: bad, disposition }, 0), 'deny', `${disposition} ${bad}`);
    }
  }
  const parent = { id: 'main' };
  const options = popupWindowOptions(parent);
  assert.equal(options.parent, parent);
  same(options.webPreferences, {
    partition: 'persist:heimdall-browser', sandbox: true, contextIsolation: true, nodeIntegration: false,
    nodeIntegrationInSubFrames: false, nodeIntegrationInWorker: false, webviewTag: false,
  });
  assert.equal('preload' in options.webPreferences, false);
  assert.equal('noopener' in options, false);
});

test('browser views: sign-in popups are real windows, capped per view, closed with it and hidden from the relay', async () => {
  const { electron, handlers, views } = installViews();
  try {
    assert.equal((await handlers.get('heimdall-browser-view:create')!('bs_pop', 'https://example.test/')).ok, true);
    const wc = electron.createdViews[0].webContents;
    const open = (opener: any, url: string, disposition = 'new-window') => plain(opener.openHandler({ url, disposition, frameName: '', features: '' }));
    const allowed = open(wc, 'https://accounts.example.test/signin');
    assert.equal(allowed.action, 'allow');
    same(allowed.overrideBrowserWindowOptions.webPreferences.partition, 'persist:heimdall-browser');
    assert.equal(allowed.overrideBrowserWindowOptions.webPreferences.sandbox, true);
    same(wc.loaded, ['https://example.test/'], 'the tab stays on its page');
    const first = electron.popup();
    wc.emit('did-create-window', first, { url: 'https://accounts.example.test/signin' });
    assert.equal(views.views.get('bs_pop').popups.size, 1);

    // The popup has the same policy and shares the view's cap: one nested
    // popup fits, a third is refused anywhere in the tree.
    assert.equal(typeof first.webContents.openHandler, 'function');
    let prevented = false;
    first.webContents.emit('will-attach-webview', { preventDefault: () => { prevented = true; } });
    assert.ok(prevented, 'no <webview> in a popup');
    assert.equal(open(first.webContents, 'https://accounts.example.test/nested').action, 'allow');
    same(open(wc, 'https://example.test/third'), { action: 'deny' }, 'a reserved slot counts before the window exists');
    const nested = electron.popup();
    first.webContents.emit('did-create-window', nested, {});
    assert.equal(views.views.get('bs_pop').popups.size, 2);
    same(open(wc, 'https://example.test/third'), { action: 'deny' });
    same(open(nested.webContents, 'https://example.test/third'), { action: 'deny' });
    // In a popup, a target link loads in the popup and other schemes do nothing.
    same(open(first.webContents, 'https://accounts.example.test/next', 'foreground-tab'), { action: 'deny' });
    same(first.webContents.loaded, ['https://accounts.example.test/next']);
    same(open(first.webContents, 'file:///etc/passwd'), { action: 'deny' });
    same(first.webContents.loaded, ['https://accounts.example.test/next']);

    // A popup that closes itself frees its slot.
    nested.destroy();
    assert.equal(views.views.get('bs_pop').popups.size, 1);
    assert.equal(open(wc, 'https://example.test/again').action, 'allow');
    const again = electron.popup();
    wc.emit('did-create-window', again, {});

    // The relay still sees one page for the tab.
    same([...views.relay.targets.keys()], ['REAL1']);
    const { endpoint } = await handlers.get('heimdall-browser-view:relay')!();
    const url = new URL(endpoint);
    const list = JSON.parse((await rawRequest(Number(url.port), `${url.pathname}json/list`)).body);
    same(list.map((t: any) => t.id), ['REAL1']);
    const client = await cdpClient(`ws://127.0.0.1:${url.port}${url.pathname}devtools/browser/${views.relay.browserId}`);
    try { same((await client.send('Target.getTargets')).result.targetInfos.map((t: any) => t.targetId), ['REAL1']); } finally { await client.close(); }

    // Destroying the tab closes its popups; a popup created after that is closed at once.
    same(await handlers.get('heimdall-browser-view:destroy')!('bs_pop'), { ok: true });
    assert.equal(first.isDestroyed(), true);
    assert.equal(again.isDestroyed(), true);
    const late = electron.popup();
    wc.emit('did-create-window', late, {});
    assert.equal(late.isDestroyed(), true);
    same(open(wc, 'https://example.test/after'), { action: 'deny' });
  } finally { await views.dispose(); }
});

test('browser views: a reload of the app window closes every popup', async () => {
  const { electron, handlers, views } = installViews();
  try {
    assert.equal((await handlers.get('heimdall-browser-view:create')!('bs_a', 'https://example.test/')).ok, true);
    const wc = electron.createdViews[0].webContents;
    assert.equal(wc.openHandler({ url: 'https://example.test/p', disposition: 'new-window' }).action, 'allow');
    const popup = electron.popup();
    wc.emit('did-create-window', popup, {});
    electron.win.webContents.emit('did-start-navigation', { isMainFrame: true, isSameDocument: false, url: 'https://ui.test/' });
    assert.equal(popup.isDestroyed(), true);
    assert.equal(views.views.size, 0);
  } finally { await views.dispose(); }
});

test('main process registers browser views through the origin-checked bridgeHandler', () => {
  const main = read('src/ui/electron/main.cts');
  assert.match(main, /installBrowserViews\(\{[\s\S]*?handle: bridgeHandler,[\s\S]*?\}\)/);
  // No app-wide debugging port or pipe, ever.
  assert.doesNotMatch(main, /remote-debugging/);
  for (const name of ['browserViews', 'browserRelay']) assert.doesNotMatch(read(`src/ui/electron/${name}.cts`), /remote-debugging-(port|pipe)['"]/);
  // The preload only forwards to the fixed channels.
  const preload = read('src/ui/electron/preload.cts');
  const channels = [...preload.matchAll(/ipcRenderer\.invoke\('(heimdall-browser-view:[a-z-]+)'/g)].map((m) => m[1]).sort();
  same(channels, [
    'heimdall-browser-view:attach', 'heimdall-browser-view:connect-bridge', 'heimdall-browser-view:create', 'heimdall-browser-view:destroy',
    'heimdall-browser-view:local-bridges', 'heimdall-browser-view:relay', 'heimdall-browser-view:set-bounds', 'heimdall-browser-view:update',
  ]);
  // The one main -> renderer channel is focus, listened to (never invoked),
  // and main sends it only to the main window's trusted document.
  const pushed = [...preload.matchAll(/ipcRenderer\.(?:on|removeListener)\('(heimdall-browser-view:[a-z-]+)'/g)].map((m) => m[1]);
  same([...new Set(pushed)], ['heimdall-browser-view:focus']);
  assert.equal([...preload.matchAll(/'heimdall-browser-view:[a-z-]+'/g)].length, channels.length + pushed.length, 'no other channel use');
  assert.match(main, /installBrowserViews\(\{[\s\S]*?notify: notifyTrustedUi,[\s\S]*?\}\)/);
  assert.match(main, /function notifyTrustedUi\([\s\S]*?trustedIpcSender\(mainWindow\.webContents\.getURL\(\), true, trustedUiOrigins\(\)\)[\s\S]*?mainWindow\.webContents\.send\(channel, payload\)/);
  // The bridge link gets its control files from installed profiles, and the
  // views get the link: the tokens never reach the renderer.
  assert.match(main, /createBridgeLink\(\{[\s\S]*?bridgeManager\.listProfiles\(\)[\s\S]*?\}\)/);
  assert.match(main, /installBrowserViews\(\{[\s\S]*?bridges: browserBridgeLink,[\s\S]*?\}\)/);
  const viewsApi = preload.slice(preload.indexOf('browserViews: {'), preload.indexOf('pickDirectory'));
  assert.ok(viewsApi.includes('attach'));
  assert.doesNotMatch(viewsApi, /token/i);
});

// ---------------------------------------------------------------------------
// browserBridgeLink.cts: bridges on this machine (desktop-backed sessions)
// ---------------------------------------------------------------------------

const linkModule = loadCts('browserBridgeLink');
const HEX_TOKEN = 'a'.repeat(64);
const RELAY = 'http://127.0.0.1:41234/relaytoken0123456789abcdef/';

test('bridge link: control files are parsed strictly and must be private and loopback', () => {
  const { parseControl, endpointAddress, controlFileTrusted, extraControlFiles } = linkModule;
  const good = { v: 1, endpoint: 'unix:/run/user/1000/heimdall/bridge.sock', token: HEX_TOKEN, pid: 4242, bridge_id: 'brg_local' };
  same(parseControl(JSON.stringify(good), '/s/desktop-browser.json'),
    { bridgeId: 'brg_local', endpoint: good.endpoint, token: HEX_TOKEN, pid: 4242, file: '/s/desktop-browser.json' });
  for (const bad of [
    { ...good, v: 2 }, { ...good, token: 'short' }, { ...good, token: 'has space in it 0123' }, { ...good, pid: 0 },
    { ...good, bridge_id: '' }, { ...good, bridge_id: '../x' }, { ...good, endpoint: 'tcp:10.0.0.5:7000' },
    { ...good, endpoint: 'unix:relative.sock' }, { ...good, endpoint: 'http://127.0.0.1:7000' },
  ]) assert.equal(parseControl(JSON.stringify(bad), 'f'), null, JSON.stringify(bad));
  assert.equal(parseControl('not json', 'f'), null);
  same(endpointAddress('tcp:127.0.0.1:7000'), { host: '127.0.0.1', port: 7000 });
  same(endpointAddress('tcp:localhost:7000'), { host: '127.0.0.1', port: 7000 });
  assert.equal(endpointAddress('tcp:127.0.0.1:0'), null);
  assert.equal(endpointAddress('tcp:example.com:7000'), null);
  const stat = (mode: number, uid = 1000, file = true) => ({ isFile: () => file, mode, uid });
  assert.equal(controlFileTrusted(stat(0o100600), 'linux', 1000), true);
  assert.equal(controlFileTrusted(stat(0o100644), 'linux', 1000), false, 'readable by others');
  assert.equal(controlFileTrusted(stat(0o100600, 0), 'linux', 1000), false, 'another user\'s file');
  assert.equal(controlFileTrusted(stat(0o100600, 1000, false), 'linux', 1000), false, 'not a regular file');
  assert.equal(controlFileTrusted(stat(0o100666), 'win32', -1), true);
  same(extraControlFiles({ HEIMDALL_DESKTOP_BROWSER_CONTROL: ' /a/desktop-browser.json:relative.json: ' }), ['/a/desktop-browser.json']);
});

test('bridge link: on Windows a unix: endpoint is refused (Node dials it as a named pipe); tcp loopback is used', async () => {
  const { endpointAddress, parseControl, callEndpoint } = linkModule;
  same(endpointAddress('unix:/run/a.sock', 'linux'), { path: '/run/a.sock' });
  same(endpointAddress('unix:/run/a.sock', 'darwin'), { path: '/run/a.sock' });
  assert.equal(endpointAddress('unix:/run/a.sock', 'win32'), null);
  assert.equal(endpointAddress('unix:C:\\Users\\u\\AppData\\Local\\heimdall\\run\\bridge.sock', 'win32'), null);
  same(endpointAddress('tcp:127.0.0.1:49324', 'win32'), { host: '127.0.0.1', port: 49324 });
  assert.equal(endpointAddress('tcp:10.0.0.5:49324', 'win32'), null, 'still loopback only');
  const control = { v: 1, endpoint: 'unix:/run/a.sock', token: HEX_TOKEN, pid: 7, bridge_id: 'brg_win' };
  assert.equal(parseControl(JSON.stringify(control), 'f', 'win32'), null);
  assert.equal(parseControl(JSON.stringify({ ...control, endpoint: 'tcp:127.0.0.1:49324' }), 'f', 'win32')?.endpoint, 'tcp:127.0.0.1:49324');
  // callEndpoint never dials a unix: endpoint on Windows.
  let dialed = false;
  const reply = await callEndpoint({ bridgeId: 'brg_win', endpoint: 'unix:/run/a.sock', token: HEX_TOKEN, pid: 7, file: '' }, 'desktop.browser.register', {},
    { platform: 'win32', connect: () => { dialed = true; throw new Error('dialed'); } });
  assert.equal(dialed, false);
  assert.equal(reply.error.code, 'invalid');
});

test('bridge link: on Windows an older bridge\'s unix: control file is not local, and the reason is logged once', async () => {
  const logs: string[] = [];
  const { link } = fakeLink({ platform: 'win32', log: (message: string) => logs.push(message) });
  // brg_local publishes unix:; brg_dev publishes tcp:. The loose (0644) file is
  // trusted on Windows, where the state dir is per-user.
  same((await link.localBridges()).sort(), ['brg_dev', 'brg_loose']);
  await link.localBridges();
  const unusable = logs.filter((m) => m.includes('cannot be dialed on Windows'));
  assert.equal(unusable.length, 1, logs.join('\n'));
  assert.match(unusable[0], /\/state\/default\/desktop-browser\.json/);
  same(await link.connect('brg_local'), { ok: false, code: 'not_local', error: 'That bridge is not running on this computer.' });
  for (const message of logs) assert.ok(!message.includes(HEX_TOKEN), 'the token is never logged');
});

test('bridge link: a failed relay registration logs the endpoint and reason in main, never the token', async () => {
  const logs: string[] = [];
  const devToken = 'c'.repeat(64);
  const { link, replies } = fakeLink({ log: (message: string) => logs.push(message) });
  replies['desktop.browser.register'] = { ok: false, error: { code: 'unavailable', message: `connect EACCES (sent ${devToken})` } };
  // The renderer gets the reason with the token redacted too.
  same(await link.connect('brg_dev'), { ok: false, code: 'unavailable', error: 'connect EACCES (sent <token>)' });
  assert.equal(logs.length, 1, logs.join('\n'));
  assert.match(logs[0], /bridge brg_dev: relay registration failed at tcp:127\.0\.0\.1:7002 \(unavailable: connect EACCES/);
  assert.ok(!logs[0].includes(devToken), logs[0]);
  assert.match(logs[0], /<token>/);

  // A throwing transport or relay is reported, not swallowed.
  const thrown: string[] = [];
  const { link: throwing } = fakeLink({
    log: (message: string) => thrown.push(message),
    call: async () => { throw new Error('socket hang up'); },
  });
  same(await throwing.connect('brg_dev'), { ok: false, code: 'unavailable', error: 'socket hang up' });
  assert.match(thrown.join('\n'), /relay registration failed at tcp:127\.0\.0\.1:7002 \(unavailable: socket hang up\)/);
});

function fakeLink(overrides: Record<string, any> = {}) {
  const files: Record<string, any> = {
    '/state/default/desktop-browser.json': { v: 1, endpoint: 'unix:/run/a.sock', token: HEX_TOKEN, pid: 11, bridge_id: 'brg_local' },
    '/state/account-2/desktop-browser.json': { v: 1, endpoint: 'tcp:127.0.0.1:7001', token: 'b'.repeat(64), pid: 22, bridge_id: 'brg_dead' },
    '/dev/desktop-browser.json': { v: 1, endpoint: 'tcp:127.0.0.1:7002', token: 'c'.repeat(64), pid: 33, bridge_id: 'brg_dev' },
    '/state/loose/desktop-browser.json': { v: 1, endpoint: 'tcp:127.0.0.1:7003', token: 'd'.repeat(64), pid: 44, bridge_id: 'brg_loose' },
  };
  const calls: any[] = [];
  let listed = 0;
  const replies: Record<string, any> = {};
  const link = linkModule.createBridgeLink({
    stateDirs: async () => { listed++; return ['/state/default', '/state/account-2', '/state/loose', '/state/missing']; },
    relayEndpoint: async () => RELAY,
    extraControlFiles: ['/dev/desktop-browser.json'],
    readFile: (file: string) => { if (!(file in files)) throw new Error('ENOENT'); return JSON.stringify(files[file]); },
    statFile: (file: string) => {
      if (!(file in files)) throw new Error('ENOENT');
      return { isFile: () => true, mode: file.includes('loose') ? 0o100644 : 0o100600, uid: typeof process.getuid === 'function' ? process.getuid() : 0 };
    },
    alive: (pid: number) => pid !== 22,
    call: async (control: any, method: string, params: any) => {
      calls.push({ bridge: control.bridgeId, token: control.token, method, params });
      return replies[method] || { ok: true, data: {} };
    },
    log: () => {},
    ...overrides,
  });
  return { link, calls, replies, files, listed: () => listed };
}

test('bridge link: local bridges are live control files; register, bind, input and unregister speak the desktop methods', async () => {
  const { link, calls, replies, listed } = fakeLink();
  same((await link.localBridges()).sort(), ['brg_dev', 'brg_local'], 'dead pid and group-readable file are not local');
  await link.localBridges();
  assert.equal(listed(), 1, 'the profile list is cached');

  same(await link.connect('brg_remote'), { ok: false, code: 'not_local', error: 'That bridge is not running on this computer.' });
  assert.equal(calls.length, 0, 'nothing is sent to a bridge that is not here');
  assert.equal((await link.connect('../etc')).code, 'invalid');

  assert.equal((await link.connect('brg_local')).ok, true);
  same(calls.at(-1), { bridge: 'brg_local', token: HEX_TOKEN, method: 'desktop.browser.register', params: { relay: RELAY } });
  // Connecting again registers again (a no-op on the bridge, a re-register
  // after the bridge dropped the relay).
  await link.connect('brg_local');
  assert.equal(calls.filter((c) => c.method === 'desktop.browser.register').length, 2);

  same(await link.bind('brg_local', 'bs_1', 'TARGET1'), { ok: true });
  same(calls.at(-1).params, { session_id: 'bs_1', target_id: 'TARGET1' });
  same(await link.input('brg_local', 'bs_1', 'v_7'), { ok: true });
  same(calls.at(-1), { bridge: 'brg_local', token: HEX_TOKEN, method: 'desktop.browser.input', params: { session_id: 'bs_1', viewer: 'v_7' } });
  await link.input('brg_local', 'bs_1', '');
  same(calls.at(-1).params, { session_id: 'bs_1' }, 'no viewer: the bridge uses its desktop holder');

  replies['desktop.browser.bind'] = { ok: false, error: { code: 'duplicate', message: 'already bound' } };
  same(await link.bind('brg_local', 'bs_2', 'TARGET1'), { ok: false, code: 'duplicate', error: 'already bound' });

  replies['desktop.browser.register'] = { ok: false, error: { code: 'unavailable', message: 'relay did not answer' } };
  same(await link.connect('brg_dev'), { ok: false, code: 'unavailable', error: 'relay did not answer' });

  await link.dispose();
  same(calls.filter((c) => c.method === 'desktop.browser.unregister').map((c) => c.bridge), ['brg_local'], 'only registered bridges are told');
});

test('bridge link: one JSONL request per call over the local endpoint, with the reply id checked', async () => {
  const { callEndpoint } = linkModule;
  const seen: any[] = [];
  const server = net.createServer((socket) => {
    let buffer = '';
    socket.on('data', (chunk) => {
      buffer += chunk;
      if (!buffer.includes('\n')) return;
      const request = JSON.parse(buffer.slice(0, buffer.indexOf('\n')));
      seen.push(request);
      if (request.method === 'desktop.browser.unregister') socket.end(`${JSON.stringify({ v: 1, id: 'someone-else', ok: true, data: {} })}\n`);
      else if (request.method === 'desktop.browser.input') { /* never answers */ }
      else socket.end(`${JSON.stringify({ v: 1, id: request.id, ok: true, data: { registered: true, generation: 3 } })}\n`);
    });
  });
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
  const port = (server.address() as any).port;
  const control = { bridgeId: 'brg_local', endpoint: `tcp:127.0.0.1:${port}`, token: HEX_TOKEN, pid: 1, file: '' };
  try {
    const reply = await callEndpoint(control, 'desktop.browser.register', { relay: RELAY });
    same(reply.data, { registered: true, generation: 3 });
    same({ ...seen[0], id: 'x' }, { v: 1, id: 'x', token: HEX_TOKEN, method: 'desktop.browser.register', params: { relay: RELAY } });
    assert.equal((await callEndpoint(control, 'desktop.browser.unregister', {})).error.code, 'invalid', 'a reply to another request is refused');
    assert.equal((await callEndpoint(control, 'desktop.browser.input', { session_id: 'bs' }, { timeoutMs: 100 })).error.code, 'timeout');
    assert.equal((await callEndpoint({ ...control, endpoint: 'tcp:127.0.0.1:1' }, 'desktop.browser.register', {})).ok, false);
  } finally {
    server.close();
  }
});

// ---------------------------------------------------------------------------
// browserViews.cts: views bound to desktop-backed sessions
// ---------------------------------------------------------------------------

function fakeBridges(overrides: Record<string, any> = {}) {
  const calls: any[] = [];
  return {
    calls,
    localBridges: async () => ['brg_local'],
    connect: async (bridgeId: string) => { calls.push(['connect', bridgeId]); return bridgeId === 'brg_local' ? { ok: true } : { ok: false, code: 'not_local', error: 'not here' }; },
    bind: async (bridgeId: string, sessionId: string, targetId: string) => { calls.push(['bind', bridgeId, sessionId, targetId]); return { ok: true }; },
    input: async (bridgeId: string, sessionId: string, viewer: string) => { calls.push(['input', bridgeId, sessionId, viewer]); return { ok: true }; },
    dispose: async () => { calls.push(['dispose']); },
    ...overrides,
  };
}

test('browser views: attach binds the view on the bridge, and a refused bind closes it', async () => {
  const bridges = fakeBridges();
  const { electron, handlers, views } = installViews(fakeElectron(), { bridges });
  const attach = handlers.get('heimdall-browser-view:attach')!;
  try {
    same(await handlers.get('heimdall-browser-view:local-bridges')!(), { ok: true, bridgeIds: ['brg_local'] });
    same(await handlers.get('heimdall-browser-view:connect-bridge')!('brg_local'), { ok: true });
    same(await handlers.get('heimdall-browser-view:connect-bridge')!('brg_far'), { ok: false, code: 'not_local', error: 'not here' });

    same(await attach('bs_one', 'brg_local', 'https://example.test/a'), { ok: true, sessionId: 'bs_one', targetId: 'REAL1' });
    same(bridges.calls.at(-1), ['bind', 'brg_local', 'bs_one', 'REAL1']);
    same(electron.createdViews[0].webContents.loaded, ['https://example.test/a']);
    // Attaching again (the tab remounted) reuses the view without binding again.
    same(await attach('bs_one', 'brg_local', 'https://example.test/other'), { ok: true, sessionId: 'bs_one', targetId: 'REAL1' });
    assert.equal(bridges.calls.filter((c) => c[0] === 'bind').length, 1);
    assert.equal(electron.createdViews.length, 1);
    assert.equal((await attach('bs_one', 'brg_other', '')).code, 'duplicate', 'a view belongs to one bridge');
    assert.equal((await attach('bs_two', '../x', '')).code, 'invalid');

    bridges.bind = async () => ({ ok: false, code: 'not_found', error: 'no live desktop-backed session with that id' });
    same(await attach('bs_gone', 'brg_local', 'https://example.test/'), { ok: false, code: 'not_found', error: 'no live desktop-backed session with that id' });
    const refused = electron.createdViews.at(-1);
    assert.equal(refused.webContents.closed, true, 'the unbound view is closed');
    assert.equal(views.views.has('bs_gone'), false);
    assert.equal(views.relay.targets.has('REAL2'), false, 'and unregistered from the relay');
  } finally {
    await views.dispose();
  }
  assert.deepEqual(bridges.calls.at(-1), ['dispose'], 'quitting unregisters from the bridges');
});

test('browser views: a person\'s native input takes control; hovering and the agent\'s own input do not', async () => {
  let clock = 1_000;
  const bridges = fakeBridges();
  const { electron, handlers, views } = installViews(fakeElectron(), { bridges, now: () => clock });
  try {
    await handlers.get('heimdall-browser-view:attach')!('bs_a', 'brg_local', 'https://a.test/');
    await handlers.get('heimdall-browser-view:attach')!('bs_b', 'brg_local', 'https://b.test/');
    same(handlers.get('heimdall-browser-view:update')!('bs_a', { viewer: 'v_hub_1' }), { ok: true });
    assert.equal(handlers.get('heimdall-browser-view:update')!('bs_missing', { viewer: 'x' }).ok, false);
    const [a, b] = electron.createdViews;
    const inputs = () => bridges.calls.filter((c) => c[0] === 'input');

    a.webContents.emit('input-event', {}, { type: 'mouseMove' });
    a.webContents.emit('input-event', {}, { type: 'mouseEnter' });
    assert.equal(inputs().length, 0, 'hovering is not a take');

    a.webContents.emit('input-event', {}, { type: 'mouseDown' });
    same(inputs(), [['input', 'brg_local', 'bs_a', 'v_hub_1']], 'a click takes control as this window\'s Hub viewer');
    a.webContents.emit('before-input-event', {}, { type: 'keyDown' });
    assert.equal(inputs().length, 1, 'one report per burst');
    clock += 500;
    a.webContents.emit('before-input-event', {}, { type: 'keyDown' });
    assert.equal(inputs().length, 2);

    // Other sessions' views are separate: input in b reports b, without a's viewer.
    clock += 500;
    b.webContents.emit('input-event', {}, { type: 'mouseWheel' });
    same(inputs().at(-1), ['input', 'brg_local', 'bs_b', '']);

    // Input events right around the agent's own Input.* commands are not a person's.
    clock += 1000;
    const target = views.relay.targets.get('REAL1');
    await target.send('Input.dispatchMouseEvent', { type: 'mousePressed', x: 1, y: 1 });
    a.webContents.emit('input-event', {}, { type: 'mouseDown' });
    assert.equal(inputs().length, 3, 'agent input is not reported as a take');
    await target.send('Runtime.evaluate', { expression: '1' });
    clock += 1000;
    a.webContents.emit('input-event', {}, { type: 'mouseDown' });
    assert.equal(inputs().length, 4, 'a person\'s click later is');
  } finally {
    await views.dispose();
  }
});

test('browser views: focus and blur of a view and its sign-in popups are forwarded to the app, never around agent input', async () => {
  let clock = 1_000;
  const notes: any[] = [];
  const bridges = fakeBridges();
  const { electron, handlers, views } = installViews(fakeElectron(), {
    bridges, now: () => clock, notify: (channel: string, payload: any) => notes.push([channel, payload]),
  });
  try {
    assert.equal(viewsModule.BROWSER_VIEW_FOCUS_CHANNEL, 'heimdall-browser-view:focus');
    assert.ok(![...handlers.keys()].includes('heimdall-browser-view:focus'), 'a push channel, not a renderer-callable handler');
    await handlers.get('heimdall-browser-view:attach')!('bs_f', 'brg_local', 'https://f.test/');
    await handlers.get('heimdall-browser-view:attach')!('bs_g', 'brg_local', 'https://g.test/');
    const [f, g] = electron.createdViews;

    f.webContents.emit('focus');
    f.webContents.emit('blur');
    g.webContents.emit('focus');
    same(notes, [
      ['heimdall-browser-view:focus', { sessionId: 'bs_f', focused: true }],
      ['heimdall-browser-view:focus', { sessionId: 'bs_f', focused: false }],
      ['heimdall-browser-view:focus', { sessionId: 'bs_g', focused: true }],
    ], 'each view reports its own session');

    // A focus right around the agent's own Input.* commands is not a person's; a blur still is reported.
    clock += 1000;
    await views.relay.targets.get('REAL1').send('Input.dispatchMouseEvent', { type: 'mousePressed', x: 1, y: 1 });
    f.webContents.emit('focus');
    f.webContents.emit('blur');
    same(notes.slice(3), [['heimdall-browser-view:focus', { sessionId: 'bs_f', focused: false }]]);
    clock += 1000;
    f.webContents.emit('focus');
    same(notes.at(-1), ['heimdall-browser-view:focus', { sessionId: 'bs_f', focused: true }]);

    // A held-back focus is reported at the person's first input in the page.
    f.webContents.emit('blur');
    await views.relay.targets.get('REAL1').send('Input.dispatchMouseEvent', { type: 'mousePressed', x: 1, y: 1 });
    f.webContents.emit('focus');
    same(notes.at(-1), ['heimdall-browser-view:focus', { sessionId: 'bs_f', focused: false }]);
    clock += 1000;
    f.webContents.emit('input-event', {}, { type: 'mouseMove' });
    same(notes.at(-1), ['heimdall-browser-view:focus', { sessionId: 'bs_f', focused: false }], 'hover is not a person taking the page');
    f.webContents.emit('input-event', {}, { type: 'mouseDown' });
    same(notes.at(-1), ['heimdall-browser-view:focus', { sessionId: 'bs_f', focused: true }]);

    // A sign-in popup the person's click opened is part of its tab's page.
    assert.equal(f.webContents.openHandler({ url: 'https://accounts.f.test/signin', disposition: 'new-window' }).action, 'allow');
    const popup = electron.popup();
    f.webContents.emit('did-create-window', popup, {});
    f.webContents.emit('blur');
    popup.webContents.emit('focus');
    same(notes.at(-1), ['heimdall-browser-view:focus', { sessionId: 'bs_f', focused: true }]);

    // A popup the agent's click opened is shown focused, but that focus is not
    // a person's: it neither takes nor is reported until the person's own input
    // in the popup, which takes control like input in the page.
    popup.webContents.emit('blur');
    clock += 1000;
    await views.relay.targets.get('REAL1').send('Input.dispatchMouseEvent', { type: 'mousePressed', x: 1, y: 1 });
    clock += 1000;
    assert.equal(f.webContents.openHandler({ url: 'https://accounts.f.test/signin', disposition: 'new-window' }).action, 'allow');
    const agents = electron.popup();
    f.webContents.emit('did-create-window', agents, {});
    const takes = () => bridges.calls.filter((c: any[]) => c[0] === 'input' && c[2] === 'bs_f').length;
    const before = { notes: notes.length, takes: takes() };
    agents.webContents.emit('focus');
    assert.equal(notes.length, before.notes, 'the agent-opened popup\'s first focus is not reported');
    agents.webContents.emit('input-event', {}, { type: 'mouseDown' });
    same(notes.at(-1), ['heimdall-browser-view:focus', { sessionId: 'bs_f', focused: true }]);
    assert.equal(takes(), before.takes + 1, 'a person\'s input in the popup takes control');
    agents.webContents.emit('blur');
    agents.webContents.emit('focus');
    same(notes.at(-1), ['heimdall-browser-view:focus', { sessionId: 'bs_f', focused: true }], 'later focuses are the person\'s');

    // A closed tab reports nothing more.
    const count = notes.length;
    handlers.get('heimdall-browser-view:destroy')!('bs_f');
    f.webContents.emit('focus');
    popup.webContents.emit('blur');
    assert.equal(notes.length, count);
  } finally {
    await views.dispose();
  }
});

test('browser views: without a notifier focus is not reported and nothing throws', async () => {
  const { electron, handlers, views } = installViews(fakeElectron(), { bridges: fakeBridges() });
  try {
    await handlers.get('heimdall-browser-view:attach')!('bs_h', 'brg_local', 'https://h.test/');
    electron.createdViews[0].webContents.emit('focus');
    electron.createdViews[0].webContents.emit('blur');
  } finally {
    await views.dispose();
  }
});

test('browser views: the agent cursor is a transparent overlay above its own view, hidden with it', async () => {
  const bridges = fakeBridges();
  const { electron, handlers, views } = installViews(fakeElectron(), { bridges });
  const update = handlers.get('heimdall-browser-view:update')!;
  const setBounds = handlers.get('heimdall-browser-view:set-bounds')!;
  try {
    await handlers.get('heimdall-browser-view:attach')!('bs_c', 'brg_local', 'https://c.test/');
    const page = electron.createdViews[0];
    // No overlay until there is a cursor, and none while the view is hidden.
    update('bs_c', { cursor: { x: 0.5, y: 0.5, clicks: 0, color: '#7cceff', labelColor: '#121212' } });
    assert.equal(electron.createdViews.length, 1, 'hidden view: no overlay yet');
    setBounds('bs_c', { x: 100, y: 50, width: 400, height: 300 }, true);
    const overlay = electron.createdViews[1];
    assert.ok(overlay, 'overlay created once the view shows');
    assert.equal(overlay.background, '#00000000');
    assert.equal(overlay.options.webPreferences.sandbox, true);
    assert.equal('preload' in overlay.options.webPreferences, false);
    assert.notEqual(overlay.options.webPreferences.partition, 'persist:heimdall-browser', 'not the browsing partition');
    assert.equal(overlay.visible, true);
    same(overlay.bounds, { x: 296, y: 196, width: 96, height: 40 });
    assert.equal(electron.win.children.at(-1), overlay, 'stacked above the page view');
    assert.match(overlay.webContents.loaded[0], /^data:text\/html/);
    await tick();
    assert.match(overlay.webContents.scripts.at(-1), /"click":false/);

    update('bs_c', { cursor: { x: 1, y: 1, clicks: 1, color: 'url(javascript:x)', labelColor: '#121212' } });
    await tick();
    same(overlay.bounds, { x: 496, y: 346, width: 4, height: 4 }, 'cut at the view edge');
    assert.match(overlay.webContents.scripts.at(-1), /"click":true/);
    assert.match(overlay.webContents.scripts.at(-1), /"color":"#7cceff"/, 'non-color values fall back to the token default');

    setBounds('bs_c', { x: 100, y: 50, width: 400, height: 300 }, false);
    assert.equal(page.visible, false);
    assert.equal(overlay.visible, false, 'hidden with the page view');
    setBounds('bs_c', { x: 100, y: 50, width: 400, height: 300 }, true);
    assert.equal(overlay.visible, true);
    update('bs_c', { cursor: null });
    assert.equal(overlay.visible, false, 'an idle cursor hides');

    handlers.get('heimdall-browser-view:destroy')!('bs_c');
    assert.equal(overlay.webContents.closed, true);
    assert.equal(electron.win.children.length, 0);
  } finally {
    await views.dispose();
  }
});
