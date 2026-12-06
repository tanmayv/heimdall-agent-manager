// Scoped Chrome DevTools Protocol relay for desktop webview browser tabs.
//
// The desktop app never opens an app-wide debugging port. Instead, each
// desktop-backed browser tab is a separate web contents whose debugger the
// main process attaches to, and this relay serves those debuggers - and only
// those - on a loopback port behind a per-launch token. It synthesizes the
// browser-level Target domain, so a client such as Playwright connectOverCDP
// sees an ordinary browser whose pages are exactly the registered tabs. The
// Heimdall UI renderer is never registered, so it can never be listed,
// attached or driven through here.
//
// Pure Node (http, crypto, a minimal WebSocket server): the Electron side
// registers targets through RelayHost (see browserViews.cts), which keeps this
// module testable without Electron.

const http = require('http');
const crypto = require('crypto');

// A registered page target. `send` drives the tab's debugger; `childSessionId`
// addresses a child session (iframe, worker) the tab's debugger auto-attached.
interface RelayTarget {
  targetId: string;
  info(): { title: string; url: string };
  send(method: string, params: any, childSessionId?: string): Promise<any>;
  // Called with the number of relay sessions attached to this target. At zero
  // the host resets the debugger so a departed client leaves no domain state
  // (request interception, paused scripts) behind.
  clientsChanged?(count: number): void;
}

interface RelayVersion { product: string; userAgent: string; revision?: string; jsVersion?: string }

interface RelayOptions {
  version: () => RelayVersion;
  // Test hook: a fixed token instead of a random one.
  token?: string;
  // Largest WebSocket message accepted from a client.
  maxMessageBytes?: number;
}

const DEFAULT_MAX_MESSAGE_BYTES = 32 * 1024 * 1024;
// A client that stops reading is dropped rather than buffering without bound.
const MAX_BUFFERED_OUTPUT_BYTES = 128 * 1024 * 1024;
const WS_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';

// Navigation through the relay is limited to the schemes a shared browser tab
// may show; the view's session also refuses file: requests (browserViews.cts).
function relayNavigationAllowed(url: unknown): boolean {
  if (typeof url !== 'string') return false;
  if (url === 'about:blank') return true;
  try {
    const parsed = new URL(url);
    return parsed.protocol === 'http:' || parsed.protocol === 'https:';
  } catch { return false; }
}

// Commands a page session may send. Browser-level domains and every Target
// command that could reach beyond the tab are refused here even though the
// tab's own debugger session is already limited to auto-attach by Chromium.
const PAGE_TARGET_METHODS = new Set(['Target.setAutoAttach', 'Target.detachFromTarget', 'Target.getTargetInfo']);
function pageCommandRefusal(method: string, params: any): string {
  if (typeof method !== 'string' || !method) return 'Invalid method';
  const domain = method.split('.')[0];
  if (domain === 'Target' && !PAGE_TARGET_METHODS.has(method)) return `${method} is not available in a desktop browser tab`;
  if (domain === 'Target' && method === 'Target.getTargetInfo' && params?.targetId) return 'Target.getTargetInfo with a targetId is not available in a desktop browser tab';
  if (['Browser', 'SystemInfo', 'Tethering', 'Tracing'].includes(domain)) return `${method} is not available in a desktop browser tab`;
  // Downloads are cancelled in the tab's partition; no client picks a folder.
  if (method === 'Page.setDownloadBehavior') return `${method} is not available in a desktop browser tab`;
  if (method === 'Page.navigate' && !relayNavigationAllowed(params?.url)) return 'Only http(s) and about:blank can be opened in a desktop browser tab';
  return '';
}

function sha256(value: string): Buffer {
  return crypto.createHash('sha256').update(value).digest();
}

function tokenMatches(candidate: string, token: string): boolean {
  return crypto.timingSafeEqual(sha256(candidate), sha256(token));
}

// ---------------------------------------------------------------------------
// Minimal RFC 6455 server side: text frames, fragmentation, ping/pong, close.
// ---------------------------------------------------------------------------

class WsConnection {
  socket: any;
  maxMessageBytes: number;
  buffer: Buffer = Buffer.alloc(0);
  fragments: Buffer[] = [];
  fragmentBytes = 0;
  closed = false;
  onMessage: (text: string) => void = () => {};
  onClose: () => void = () => {};

  constructor(socket: any, maxMessageBytes: number) {
    this.socket = socket;
    this.maxMessageBytes = maxMessageBytes;
    socket.setNoDelay?.(true);
    socket.on('data', (chunk: Buffer) => this.receive(chunk));
    socket.on('close', () => this.finish());
    socket.on('error', () => this.finish());
  }

  finish() {
    if (this.closed) return;
    this.closed = true;
    try { this.socket.destroy(); } catch { /* already gone */ }
    this.onClose();
  }

  close(code = 1000) {
    if (this.closed) return;
    const payload = Buffer.alloc(2);
    payload.writeUInt16BE(code, 0);
    try { this.socket.end(this.frame(0x8, payload)); } catch { /* socket gone */ }
    this.finish();
  }

  frame(opcode: number, payload: Buffer): Buffer {
    let header: Buffer;
    if (payload.length < 126) {
      header = Buffer.from([0x80 | opcode, payload.length]);
    } else if (payload.length < 65536) {
      header = Buffer.alloc(4);
      header[0] = 0x80 | opcode; header[1] = 126; header.writeUInt16BE(payload.length, 2);
    } else {
      header = Buffer.alloc(10);
      header[0] = 0x80 | opcode; header[1] = 127; header.writeBigUInt64BE(BigInt(payload.length), 2);
    }
    return Buffer.concat([header, payload]);
  }

  send(text: string) {
    if (this.closed) return;
    if (this.socket.writableLength > MAX_BUFFERED_OUTPUT_BYTES) { this.close(1008); return; }
    this.socket.write(this.frame(0x1, Buffer.from(text, 'utf8')));
  }

  receive(chunk: Buffer) {
    if (this.closed) return;
    this.buffer = this.buffer.length ? Buffer.concat([this.buffer, chunk]) : chunk;
    while (!this.closed && this.buffer.length >= 2) {
      const first = this.buffer[0];
      const second = this.buffer[1];
      const fin = (first & 0x80) !== 0;
      const opcode = first & 0x0f;
      if (first & 0x70) { this.close(1002); return; }
      if ((second & 0x80) === 0) { this.close(1002); return; } // clients must mask
      let length = second & 0x7f;
      let offset = 2;
      if (length === 126) {
        if (this.buffer.length < 4) return;
        length = this.buffer.readUInt16BE(2); offset = 4;
      } else if (length === 127) {
        if (this.buffer.length < 10) return;
        const big = this.buffer.readBigUInt64BE(2);
        if (big > BigInt(this.maxMessageBytes)) { this.close(1009); return; }
        length = Number(big); offset = 10;
      }
      if (length > this.maxMessageBytes) { this.close(1009); return; }
      if (this.buffer.length < offset + 4 + length) return;
      const mask = this.buffer.subarray(offset, offset + 4);
      const payload = Buffer.from(this.buffer.subarray(offset + 4, offset + 4 + length));
      for (let i = 0; i < payload.length; i++) payload[i] ^= mask[i & 3];
      this.buffer = this.buffer.subarray(offset + 4 + length);
      this.handleFrame(fin, opcode, payload);
    }
  }

  handleFrame(fin: boolean, opcode: number, payload: Buffer) {
    if (opcode === 0x8) { this.close(1000); return; }
    if (opcode === 0x9) { if (!this.closed) this.socket.write(this.frame(0xA, payload)); return; }
    if (opcode === 0xA) return;
    if (opcode === 0x2) { this.close(1003); return; } // CDP is text only
    if (opcode === 0x1) {
      if (this.fragments.length) { this.close(1002); return; }
    } else if (opcode === 0x0) {
      if (!this.fragments.length) { this.close(1002); return; }
    } else { this.close(1002); return; }
    this.fragments.push(payload);
    this.fragmentBytes += payload.length;
    if (this.fragmentBytes > this.maxMessageBytes) { this.close(1009); return; }
    if (!fin) return;
    const message = Buffer.concat(this.fragments).toString('utf8');
    this.fragments = [];
    this.fragmentBytes = 0;
    this.onMessage(message);
  }
}

// ---------------------------------------------------------------------------
// Relay clients. A browser client sees the synthesized browser target and
// attaches to pages by session; a page client is bound to one target.
// ---------------------------------------------------------------------------

interface RelayClient {
  ws: WsConnection;
  kind: 'browser' | 'page';
  // page clients: the bound target
  targetId?: string;
  // browser clients: synthetic session id -> target id
  sessions: Map<string, string>;
  autoAttach: boolean;
  discover: boolean;
}

class RelayError extends Error {
  code: number;
  constructor(message: string, code = -32000) { super(message); this.code = code; }
}

class BrowserRelay {
  token: string;
  browserId = crypto.randomUUID();
  browserContextId = crypto.randomBytes(16).toString('hex').toUpperCase();
  options: RelayOptions;
  targets = new Map<string, RelayTarget>();
  // child session id (from a target's own auto-attach) -> target id
  childSessions = new Map<string, string>();
  clients = new Set<RelayClient>();
  server: any = null;
  port = 0;

  constructor(options: RelayOptions) {
    this.options = options;
    this.token = options.token || crypto.randomBytes(32).toString('base64url');
  }

  // Loopback only; the port is chosen by the OS for each launch.
  async listen(): Promise<{ port: number }> {
    if (this.server) return { port: this.port };
    const server = http.createServer((req: any, res: any) => this.handleHttp(req, res));
    server.on('upgrade', (req: any, socket: any, head: Buffer) => this.handleUpgrade(req, socket, head));
    server.on('clientError', (_err: any, socket: any) => { try { socket.destroy(); } catch { /* gone */ } });
    await new Promise<void>((resolve, reject) => {
      server.once('error', reject);
      server.listen(0, '127.0.0.1', () => { server.off('error', reject); resolve(); });
    });
    this.server = server;
    this.port = server.address().port;
    return { port: this.port };
  }

  // The base URL a CDP client is given, e.g. for connectOverCDP.
  endpoint(): string {
    return `http://127.0.0.1:${this.port}/${this.token}/`;
  }

  async close() {
    for (const client of [...this.clients]) client.ws.close(1001);
    this.clients.clear();
    const server = this.server;
    this.server = null;
    if (server) await new Promise<void>((resolve) => server.close(() => resolve()));
  }

  // --- targets ------------------------------------------------------------

  targetInfo(target: RelayTarget) {
    const { title, url } = target.info();
    return {
      targetId: target.targetId, type: 'page', title: title || '', url: url || '', attached: true,
      canAccessOpener: false, browserContextId: this.browserContextId,
    };
  }

  addTarget(target: RelayTarget) {
    if (this.targets.has(target.targetId)) throw new Error(`duplicate relay target ${target.targetId}`);
    this.targets.set(target.targetId, target);
    for (const client of this.clients) {
      if (client.kind !== 'browser') continue;
      if (client.discover) this.sendEvent(client, 'Target.targetCreated', { targetInfo: this.targetInfo(target) });
      if (client.autoAttach) this.attach(client, target);
    }
  }

  removeTarget(targetId: string) {
    const target = this.targets.get(targetId);
    if (!target) return;
    for (const [child, owner] of [...this.childSessions]) if (owner === targetId) this.childSessions.delete(child);
    for (const client of [...this.clients]) {
      if (client.kind === 'page') {
        if (client.targetId === targetId) {
          this.sendEvent(client, 'Inspector.detached', { reason: 'target_closed' });
          client.ws.close(1000);
        }
        continue;
      }
      for (const [sessionId, owner] of [...client.sessions]) {
        if (owner !== targetId) continue;
        client.sessions.delete(sessionId);
        this.sendEvent(client, 'Target.detachedFromTarget', { sessionId, targetId });
      }
      if (client.discover) this.sendEvent(client, 'Target.targetDestroyed', { targetId });
    }
    this.targets.delete(targetId);
  }

  targetInfoChanged(targetId: string) {
    const target = this.targets.get(targetId);
    if (!target) return;
    for (const client of this.clients) {
      if (client.kind === 'browser' && client.discover) this.sendEvent(client, 'Target.targetInfoChanged', { targetInfo: this.targetInfo(target) });
    }
  }

  // An event from a target's debugger. `childSessionId` is empty for the
  // tab's own session.
  dispatchEvent(targetId: string, method: string, params: any, childSessionId = '') {
    if (!this.targets.has(targetId)) return;
    if (childSessionId && !this.childSessions.has(childSessionId)) return;
    if (method === 'Target.attachedToTarget' && params?.sessionId) this.childSessions.set(params.sessionId, targetId);
    for (const client of this.clients) {
      if (client.kind === 'page') {
        if (client.targetId === targetId) this.sendEvent(client, method, params, childSessionId || undefined);
        continue;
      }
      if (childSessionId) {
        if ([...client.sessions.values()].includes(targetId)) this.sendEvent(client, method, params, childSessionId);
        continue;
      }
      for (const [sessionId, owner] of client.sessions) {
        if (owner === targetId) this.sendEvent(client, method, params, sessionId);
      }
    }
    if (method === 'Target.detachedFromTarget' && params?.sessionId) this.childSessions.delete(params.sessionId);
  }

  // The tab's debugger went away (reset or crash): its child sessions are gone.
  forgetChildSessions(targetId: string) {
    for (const [child, owner] of [...this.childSessions]) if (owner === targetId) this.childSessions.delete(child);
  }

  attachedCount(targetId: string): number {
    let count = 0;
    for (const client of this.clients) {
      if (client.kind === 'page') { if (client.targetId === targetId) count++; continue; }
      for (const owner of client.sessions.values()) if (owner === targetId) count++;
    }
    return count;
  }

  notifyClients(targetIds: Iterable<string>) {
    for (const targetId of new Set(targetIds)) this.targets.get(targetId)?.clientsChanged?.(this.attachedCount(targetId));
  }

  attach(client: RelayClient, target: RelayTarget): string {
    const sessionId = crypto.randomBytes(16).toString('hex').toUpperCase();
    client.sessions.set(sessionId, target.targetId);
    this.sendEvent(client, 'Target.attachedToTarget', { sessionId, targetInfo: this.targetInfo(target), waitingForDebugger: false });
    this.notifyClients([target.targetId]);
    return sessionId;
  }

  // --- transport ----------------------------------------------------------

  // Every request must be addressed to 127.0.0.1/localhost on our port (no
  // DNS rebinding), must not come from a web page (no Origin header), and must
  // carry the token as its first path segment. Anything else is a bare 404.
  authorize(req: any): { ok: boolean; status: number; rest: string } {
    const host = String(req.headers?.host || '');
    if (host !== `127.0.0.1:${this.port}` && host !== `localhost:${this.port}`) return { ok: false, status: 403, rest: '' };
    if (req.headers?.origin !== undefined) return { ok: false, status: 403, rest: '' };
    const rawPath = String(req.url || '').split('?')[0];
    const match = /^\/([^/]+)(\/.*)?$/.exec(rawPath);
    if (!match || !tokenMatches(match[1], this.token)) return { ok: false, status: 404, rest: '' };
    return { ok: true, status: 200, rest: (match[2] || '/').replace(/\/+$/, '') || '/' };
  }

  wsUrl(path: string): string {
    return `ws://127.0.0.1:${this.port}/${this.token}${path}`;
  }

  handleHttp(req: any, res: any) {
    const send = (status: number, body: any) => {
      const text = typeof body === 'string' ? body : JSON.stringify(body, null, 2);
      // An explicit length: without it Node answers chunked, which plain
      // DevTools clients (and the bridge proxy before it decoded chunks) don't expect.
      res.writeHead(status, {
        'Content-Type': typeof body === 'string' ? 'text/plain' : 'application/json; charset=UTF-8',
        'Content-Length': Buffer.byteLength(text),
        'Cache-Control': 'no-store',
      });
      res.end(text);
    };
    const auth = this.authorize(req);
    if (!auth.ok) { send(auth.status, 'Not found'); return; }
    if (req.method !== 'GET') { send(405, 'Method not allowed'); return; }
    const version = this.options.version();
    if (auth.rest === '/json/version') {
      send(200, {
        Browser: version.product, 'Protocol-Version': '1.3', 'User-Agent': version.userAgent,
        'V8-Version': version.jsVersion || '', 'WebKit-Version': '',
        webSocketDebuggerUrl: this.wsUrl(`/devtools/browser/${this.browserId}`),
      });
      return;
    }
    if (auth.rest === '/json' || auth.rest === '/json/list') {
      send(200, [...this.targets.values()].map((target) => {
        const { title, url } = target.info();
        return {
          description: '', id: target.targetId, title: title || '', type: 'page', url: url || '',
          webSocketDebuggerUrl: this.wsUrl(`/devtools/page/${target.targetId}`),
        };
      }));
      return;
    }
    send(404, 'Not found');
  }

  handleUpgrade(req: any, socket: any, head?: Buffer) {
    const refuse = (status: number) => {
      try { socket.end(`HTTP/1.1 ${status} ${status === 403 ? 'Forbidden' : 'Not Found'}\r\nConnection: close\r\nContent-Length: 0\r\n\r\n`); } catch { /* gone */ }
    };
    const auth = this.authorize(req);
    if (!auth.ok) { refuse(auth.status); return; }
    const key = req.headers['sec-websocket-key'];
    if (String(req.headers.upgrade || '').toLowerCase() !== 'websocket' || typeof key !== 'string' || !key) { refuse(404); return; }
    let client: RelayClient;
    const page = /^\/devtools\/page\/([^/]+)$/.exec(auth.rest);
    if (auth.rest === `/devtools/browser/${this.browserId}`) {
      client = { ws: null as any, kind: 'browser', sessions: new Map(), autoAttach: false, discover: false };
    } else if (page && this.targets.has(page[1])) {
      client = { ws: null as any, kind: 'page', targetId: page[1], sessions: new Map(), autoAttach: false, discover: false };
    } else { refuse(404); return; }
    const accept = crypto.createHash('sha1').update(key + WS_GUID).digest('base64');
    socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`);
    client.ws = new WsConnection(socket, this.options.maxMessageBytes || DEFAULT_MAX_MESSAGE_BYTES);
    client.ws.onMessage = (text) => { void this.handleMessage(client, text); };
    client.ws.onClose = () => this.dropClient(client);
    this.clients.add(client);
    if (client.kind === 'page') this.notifyClients([client.targetId!]);
    // Frames the client sent right behind its handshake arrive with it.
    if (head?.length) client.ws.receive(Buffer.from(head));
  }

  dropClient(client: RelayClient) {
    if (!this.clients.delete(client)) return;
    const touched = client.kind === 'page' ? [client.targetId!] : [...client.sessions.values()];
    client.sessions.clear();
    this.notifyClients(touched);
  }

  sendEvent(client: RelayClient, method: string, params: any, sessionId?: string) {
    client.ws.send(JSON.stringify(sessionId ? { method, params, sessionId } : { method, params }));
  }

  // --- commands -----------------------------------------------------------

  async handleMessage(client: RelayClient, text: string) {
    let message: any;
    try { message = JSON.parse(text); } catch { client.ws.close(1007); return; }
    if (!message || typeof message !== 'object' || !Number.isInteger(message.id) || typeof message.method !== 'string') {
      client.ws.send(JSON.stringify({ id: message?.id ?? null, error: { code: -32600, message: 'Invalid request' } }));
      return;
    }
    const { id, method } = message;
    const params = message.params && typeof message.params === 'object' ? message.params : {};
    const sessionId = typeof message.sessionId === 'string' && message.sessionId ? message.sessionId : '';
    const reply = (body: any) => client.ws.send(JSON.stringify(sessionId ? { id, ...body, sessionId } : { id, ...body }));
    try {
      const result = await this.route(client, method, params, sessionId);
      reply({ result: result ?? {} });
    } catch (error: any) {
      reply({ error: { code: Number.isInteger(error?.code) ? error.code : -32000, message: String(error?.message || error) } });
    }
  }

  async route(client: RelayClient, method: string, params: any, sessionId: string): Promise<any> {
    if (client.kind === 'page') {
      const target = this.targets.get(client.targetId!);
      if (!target) throw new RelayError('Target closed');
      if (sessionId && this.childSessions.get(sessionId) !== target.targetId) throw new RelayError(`No session with given id`);
      return this.toTarget(target, method, params, sessionId);
    }
    if (!sessionId) return this.browserCommand(client, method, params);
    const synthetic = client.sessions.get(sessionId);
    if (synthetic) {
      const target = this.targets.get(synthetic);
      if (!target) throw new RelayError('Target closed');
      if (method === 'Target.detachFromTarget' && (!params.sessionId || params.sessionId === sessionId)) return this.detach(client, sessionId);
      return this.toTarget(target, method, params, '');
    }
    const owner = this.childSessions.get(sessionId);
    if (owner && [...client.sessions.values()].includes(owner)) {
      const target = this.targets.get(owner);
      if (target) return this.toTarget(target, method, params, sessionId);
    }
    throw new RelayError('No session with given id');
  }

  async toTarget(target: RelayTarget, method: string, params: any, childSessionId: string) {
    const refusal = pageCommandRefusal(method, params);
    if (refusal) throw new RelayError(refusal);
    if (method === 'Target.detachFromTarget' && params.sessionId && this.childSessions.get(params.sessionId) !== target.targetId) {
      throw new RelayError('No session with given id');
    }
    return target.send(method, params, childSessionId || undefined);
  }

  detach(client: RelayClient, sessionId: string) {
    const targetId = client.sessions.get(sessionId);
    if (!targetId) throw new RelayError('No session with given id');
    client.sessions.delete(sessionId);
    this.sendEvent(client, 'Target.detachedFromTarget', { sessionId, targetId });
    this.notifyClients([targetId]);
    return {};
  }

  browserTargetInfo() {
    return { targetId: this.browserId, type: 'browser', title: '', url: '', attached: true, canAccessOpener: false };
  }

  browserCommand(client: RelayClient, method: string, params: any): any {
    switch (method) {
      case 'Browser.getVersion': {
        const version = this.options.version();
        return { protocolVersion: '1.3', product: version.product, revision: version.revision || '', userAgent: version.userAgent, jsVersion: version.jsVersion || '' };
      }
      case 'Target.setDiscoverTargets': {
        const discover = params.discover === true;
        if (discover && !client.discover) {
          for (const target of this.targets.values()) this.sendEvent(client, 'Target.targetCreated', { targetInfo: this.targetInfo(target) });
        }
        client.discover = discover;
        return {};
      }
      case 'Target.setAutoAttach': {
        if (params.flatten !== true) throw new RelayError('Only flatten mode is supported');
        const autoAttach = params.autoAttach === true;
        if (autoAttach && !client.autoAttach) {
          client.autoAttach = true;
          const attached = new Set(client.sessions.values());
          for (const target of this.targets.values()) if (!attached.has(target.targetId)) this.attach(client, target);
        }
        client.autoAttach = autoAttach;
        return {};
      }
      case 'Target.getTargets':
        return { targetInfos: [...this.targets.values()].map((target) => this.targetInfo(target)) };
      case 'Target.getTargetInfo': {
        if (!params.targetId || params.targetId === this.browserId) return { targetInfo: this.browserTargetInfo() };
        const target = this.targets.get(params.targetId);
        if (!target) throw new RelayError('No target with given id found');
        return { targetInfo: this.targetInfo(target) };
      }
      case 'Target.attachToTarget': {
        if (params.flatten !== true) throw new RelayError('Only flatten mode is supported');
        const target = this.targets.get(params.targetId);
        if (!target) throw new RelayError('No target with given id found');
        return { sessionId: this.attach(client, target) };
      }
      case 'Target.detachFromTarget':
        return this.detach(client, String(params.sessionId || ''));
      case 'Target.activateTarget':
        if (!this.targets.has(params.targetId)) throw new RelayError('No target with given id found');
        return {};
      case 'Target.getBrowserContexts':
        return { browserContextIds: [] };
      // The tab's settings stay the desktop app's; these are accepted so a
      // client's default context setup succeeds, and have no effect.
      case 'Browser.setDownloadBehavior':
      case 'Browser.grantPermissions':
      case 'Browser.resetPermissions':
        return {};
      case 'Browser.close':
        // Closing the relay connection, never the app or its tabs.
        setImmediate(() => client.ws.close(1000));
        return {};
      case 'Target.createTarget':
        throw new RelayError('Tabs are opened from Heimdall; the desktop browser relay cannot create them');
      case 'Target.closeTarget':
        throw new RelayError('Tabs are closed from Heimdall; the desktop browser relay cannot close them');
      default:
        throw new RelayError(`${method} is not available through the desktop browser relay`, -32601);
    }
  }
}

module.exports = { BrowserRelay, pageCommandRefusal, relayNavigationAllowed };
