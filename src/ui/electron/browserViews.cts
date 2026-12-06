// Desktop webview browser tabs: one isolated web contents per shared-browser
// session, shown inside the main window where the renderer places it, and
// served to CDP clients through the scoped relay (browserRelay.cts).
//
// Security model:
// - Views live in their own persistent partition, sandboxed, with no preload,
//   no Node integration and no <webview>; they cannot reach the app's IPC.
// - Only these views' debuggers are registered with the relay. The Heimdall UI
//   renderer is never attached, so it is not listed or attachable over CDP, and
//   the app never opens an app-wide debugging port.
// - Every IPC handler goes through the caller's origin-checked registrar (the
//   main window's own document on the trusted UI origin).

const crypto = require('crypto');
const { BrowserRelay, relayNavigationAllowed } = require('./browserRelay.cjs');

const BROWSER_VIEW_PARTITION = 'persist:heimdall-browser';
// Matches the bridge's per-bridge limit on shared-browser sessions.
const MAX_BROWSER_VIEWS = 8;
const SESSION_ID_PATTERN = /^[A-Za-z0-9_-]{1,128}$/;
// Schemes a view may request; everything else (file:, chrome:, devtools:, ...)
// is cancelled in the partition's request filter.
const ALLOWED_REQUEST_SCHEMES = new Set(['http:', 'https:', 'ws:', 'wss:', 'data:', 'blob:', 'about:']);

const BROWSER_VIEW_CHANNELS = {
  create: 'heimdall-browser-view:create',
  setBounds: 'heimdall-browser-view:set-bounds',
  destroy: 'heimdall-browser-view:destroy',
  relay: 'heimdall-browser-view:relay',
};

function browserViewWebPreferences() {
  return {
    partition: BROWSER_VIEW_PARTITION,
    sandbox: true,
    contextIsolation: true,
    nodeIntegration: false,
    nodeIntegrationInSubFrames: false,
    nodeIntegrationInWorker: false,
    webviewTag: false,
    // Pages keep painting while the window is in the background, so an agent
    // driving the tab gets screenshots and screencast frames.
    backgroundThrottling: false,
  };
}

function validSessionId(value: unknown): value is string {
  return typeof value === 'string' && SESSION_ID_PATTERN.test(value);
}

// Bounds come from the renderer in CSS pixels of the main window's page; the
// view is positioned in window DIPs, so they scale by the page zoom.
function viewBounds(raw: any, zoomFactor = 1) {
  const number = (value: unknown) => (typeof value === 'number' && Number.isFinite(value) ? value : NaN);
  const x = number(raw?.x); const y = number(raw?.y); const width = number(raw?.width); const height = number(raw?.height);
  if ([x, y, width, height].some(Number.isNaN)) return null;
  const zoom = Number.isFinite(zoomFactor) && zoomFactor > 0 ? zoomFactor : 1;
  const clamp = (value: number) => Math.max(0, Math.min(100000, Math.round(value * zoom)));
  return { x: clamp(x), y: clamp(y), width: clamp(width), height: clamp(height) };
}

// The partition's user agent without the Electron and app tokens, so sites
// treat the tab as the Chromium it is.
function browserUserAgent(userAgent: string): string {
  return String(userAgent || '').replace(/\s(?:Electron|Ninjy|heimdall)\/\S+/gi, '');
}

function requestAllowed(url: unknown): boolean {
  try { return ALLOWED_REQUEST_SCHEMES.has(new URL(String(url)).protocol); } catch { return false; }
}

interface BrowserViewDeps {
  WebContentsView: any;
  session: any;
  getWindow: () => any;
  // Origin-checked IPC registrar: bridgeHandler in main.cts.
  handle: (channel: string, handler: (...args: any[]) => any) => void;
  chromeVersion: string;
  log?: (message: string) => void;
}

function installBrowserViews(deps: BrowserViewDeps) {
  const log = deps.log || ((message: string) => console.warn(`[heimdall] ${message}`));
  const views = new Map<string, any>();
  let partition: any = null;
  let relay: any = null;
  let relayStarting: Promise<any> | null = null;
  let boundWindow: any = null;

  function browserSession() {
    if (partition) return partition;
    partition = deps.session.fromPartition(BROWSER_VIEW_PARTITION);
    partition.setUserAgent(browserUserAgent(partition.getUserAgent()));
    partition.webRequest.onBeforeRequest((details: any, callback: (response: any) => void) => {
      callback({ cancel: !requestAllowed(details.url) });
    });
    // A shared tab grants no device or notification permissions.
    partition.setPermissionRequestHandler((_wc: any, _permission: string, callback: (granted: boolean) => void) => callback(false));
    partition.setPermissionCheckHandler(() => false);
    // Downloads are not part of a shared tab: cancel them instead of showing a
    // save dialog over the app.
    partition.on('will-download', (event: any, item: any) => { event.preventDefault(); try { item.cancel(); } catch { /* gone */ } });
    return partition;
  }

  async function ensureRelay() {
    if (relay) return relay;
    if (!relayStarting) {
      const next = new BrowserRelay({
        version: () => ({
          product: `Chrome/${deps.chromeVersion}`,
          userAgent: browserSession().getUserAgent(),
        }),
      });
      relayStarting = next.listen().then(() => { relay = next; return next; }, (error: any) => { relayStarting = null; throw error; });
    }
    return relayStarting;
  }

  // Detaching and re-attaching the debugger drops every domain a departed
  // client enabled (request interception, breakpoints, emulation).
  async function resetDebugger(entry: any) {
    if (entry.destroyed || entry.resetting) return;
    entry.resetting = true;
    try {
      const dbg = entry.view.webContents.debugger;
      if (dbg.isAttached()) dbg.detach();
      relay?.forgetChildSessions(entry.targetId);
      if (!entry.destroyed) dbg.attach('1.3');
    } catch (error: any) {
      log(`browser view ${entry.sessionId}: debugger reset failed: ${error?.message || error}`);
    } finally {
      entry.resetting = false;
    }
  }

  async function attachDebugger(entry: any) {
    const wc = entry.view.webContents;
    const dbg = wc.debugger;
    dbg.attach('1.3');
    dbg.on('message', (_event: any, method: string, params: any, sessionId?: string) => {
      relay?.dispatchEvent(entry.targetId, method, params, sessionId || '');
    });
    dbg.on('detach', (_event: any, reason: string) => {
      if (entry.destroyed || entry.resetting) return;
      relay?.forgetChildSessions(entry.targetId);
      log(`browser view ${entry.sessionId}: debugger detached (${reason}); re-attaching`);
      try { dbg.attach('1.3'); } catch (error: any) {
        log(`browser view ${entry.sessionId}: re-attach failed: ${error?.message || error}`);
        destroyEntry(entry);
      }
    });
    try {
      const { targetInfo } = await dbg.sendCommand('Target.getTargetInfo');
      if (typeof targetInfo?.targetId === 'string' && targetInfo.targetId) entry.targetId = targetInfo.targetId;
    } catch { /* keep the generated id */ }
  }

  function bindWindow(win: any) {
    if (boundWindow === win) return;
    boundWindow = win;
    // A reload or a new document in the main window drops the old renderer's
    // views; the new document creates its own.
    win.webContents.on('did-start-navigation', (details: any, _url?: string, isInPlace?: boolean, isMainFrame?: boolean) => {
      const mainFrame = typeof details === 'object' && details ? details.isMainFrame : isMainFrame;
      const sameDocument = typeof details === 'object' && details ? details.isSameDocument : isInPlace;
      if (mainFrame && !sameDocument) destroyAll();
    });
    win.webContents.on('render-process-gone', () => destroyAll());
    win.on('closed', () => { destroyAll(); if (boundWindow === win) boundWindow = null; });
  }

  // A session's entry is registered synchronously, before the first await,
  // so overlapping calls see it: a second create() for the same id gets the
  // first one's result, destroy() of a pending entry makes the create tear its
  // view down, and the view limit counts pending entries.
  function create(sessionId: unknown, url: unknown): Promise<any> {
    const win = deps.getWindow();
    if (!win || win.isDestroyed()) return Promise.resolve({ ok: false, error: 'The app window is not open.' });
    if (!validSessionId(sessionId)) return Promise.resolve({ ok: false, error: 'Invalid browser session id.' });
    const target = url === undefined || url === '' ? 'about:blank' : url;
    if (!relayNavigationAllowed(target)) return Promise.resolve({ ok: false, error: 'Only http(s) pages can be opened in a desktop browser tab.' });
    const existing = views.get(sessionId);
    if (existing) return existing.ready;
    if (views.size >= MAX_BROWSER_VIEWS) return Promise.resolve({ ok: false, error: `At most ${MAX_BROWSER_VIEWS} desktop browser tabs can be open.` });
    const entry: any = {
      sessionId, view: null, targetId: crypto.randomBytes(16).toString('hex').toUpperCase(),
      pending: true, destroyed: false, resetting: false, bounds: null, visible: false,
    };
    views.set(sessionId, entry);
    entry.ready = open(entry, win, target as string).then((result: any) => {
      entry.pending = false;
      return result;
    }, (error: any) => {
      entry.pending = false;
      destroyEntry(entry);
      return { ok: false, error: `Could not open the browser tab: ${error?.message || error}` };
    });
    return entry.ready;
  }

  async function open(entry: any, win: any, target: string) {
    const closed = () => ({ ok: false, error: 'The browser tab was closed.' });
    const activeRelay = await ensureRelay();
    if (entry.destroyed || win.isDestroyed()) { destroyEntry(entry); return closed(); }
    browserSession();
    bindWindow(win);
    const view = new deps.WebContentsView({ webPreferences: browserViewWebPreferences() });
    entry.view = view;
    const wc = view.webContents;
    // Popups open in the same tab (when the scheme is allowed); no new windows.
    wc.setWindowOpenHandler(({ url: popupUrl }: { url: string }) => {
      if (relayNavigationAllowed(popupUrl)) void wc.loadURL(popupUrl).catch(() => undefined);
      return { action: 'deny' };
    });
    wc.on('will-attach-webview', (event: any) => event.preventDefault());
    const changed = () => { if (!entry.destroyed) relay?.targetInfoChanged(entry.targetId); };
    wc.on('page-title-updated', changed);
    wc.on('did-navigate', changed);
    wc.on('did-navigate-in-page', changed);
    wc.on('render-process-gone', () => { if (!entry.destroyed) log(`browser view ${entry.sessionId}: page process gone`); });
    applyBounds(entry);
    win.contentView.addChildView(view);
    try {
      await attachDebugger(entry);
    } catch (error: any) {
      destroyEntry(entry);
      return { ok: false, error: `Could not attach to the browser tab: ${error?.message || error}` };
    }
    if (entry.destroyed) { destroyEntry(entry); return closed(); }
    activeRelay.addTarget({
      targetId: entry.targetId,
      info: () => (entry.destroyed ? { title: '', url: '' } : { title: wc.getTitle(), url: wc.getURL() }),
      send: (method: string, params: any, childSessionId?: string) => wc.debugger.sendCommand(method, params, childSessionId),
      clientsChanged: (count: number) => { if (count === 0) void resetDebugger(entry); },
    });
    entry.registered = true;
    void wc.loadURL(target).catch(() => undefined);
    return { ok: true, sessionId: entry.sessionId, targetId: entry.targetId };
  }

  // Bounds given while the view is still being created apply once it exists.
  function applyBounds(entry: any) {
    if (!entry.view) return;
    if (entry.bounds) entry.view.setBounds(entry.bounds);
    entry.view.setVisible(Boolean(entry.bounds) && entry.visible && entry.bounds.width > 0 && entry.bounds.height > 0);
  }

  function setBounds(sessionId: unknown, rawBounds: unknown, visible: unknown) {
    if (!validSessionId(sessionId)) return { ok: false, error: 'Invalid browser session id.' };
    const entry = views.get(sessionId);
    if (!entry) return { ok: false, error: 'No desktop browser tab for that session.' };
    const win = deps.getWindow();
    const bounds = viewBounds(rawBounds, win && !win.isDestroyed() ? win.webContents.getZoomFactor() : 1);
    if (!bounds) return { ok: false, error: 'Invalid bounds.' };
    entry.bounds = bounds;
    entry.visible = visible !== false;
    applyBounds(entry);
    return { ok: true };
  }

  // Idempotent teardown of one entry, whether its view exists yet or not. Only
  // removes the map slot if it still belongs to this entry.
  function destroyEntry(entry: any) {
    if (views.get(entry.sessionId) === entry) views.delete(entry.sessionId);
    entry.destroyed = true;
    if (entry.registered) { entry.registered = false; relay?.removeTarget(entry.targetId); }
    const view = entry.view;
    if (!view || entry.torndown) return;
    entry.torndown = true;
    const wc = view.webContents;
    try { if (wc.debugger.isAttached()) wc.debugger.detach(); } catch { /* already gone */ }
    try { if (boundWindow && !boundWindow.isDestroyed()) boundWindow.contentView.removeChildView(view); } catch { /* window gone */ }
    try { if (!wc.isDestroyed()) wc.close(); } catch { /* already closed */ }
  }

  function destroy(sessionId: unknown) {
    if (!validSessionId(sessionId)) return { ok: false, error: 'Invalid browser session id.' };
    const entry = views.get(sessionId);
    if (entry) destroyEntry(entry);
    return { ok: true };
  }

  function destroyAll() {
    for (const sessionId of [...views.keys()]) destroy(sessionId);
  }

  // The relay endpoint (loopback URL with the per-launch token) for the local
  // bridge's desktop-backed sessions.
  async function relayInfo() {
    const activeRelay = await ensureRelay();
    return { ok: true, endpoint: activeRelay.endpoint() };
  }

  deps.handle(BROWSER_VIEW_CHANNELS.create, (sessionId: unknown, url: unknown) => create(sessionId, url));
  deps.handle(BROWSER_VIEW_CHANNELS.setBounds, (sessionId: unknown, bounds: unknown, visible: unknown) => setBounds(sessionId, bounds, visible));
  deps.handle(BROWSER_VIEW_CHANNELS.destroy, (sessionId: unknown) => destroy(sessionId));
  deps.handle(BROWSER_VIEW_CHANNELS.relay, () => relayInfo());

  return {
    create, setBounds, destroy, destroyAll, relayInfo,
    views,
    get relay() { return relay; },
    async dispose() { destroyAll(); await relay?.close(); relay = null; relayStarting = null; },
  };
}

module.exports = {
  installBrowserViews, browserViewWebPreferences, viewBounds, browserUserAgent, requestAllowed,
  BROWSER_VIEW_PARTITION, BROWSER_VIEW_CHANNELS, MAX_BROWSER_VIEWS,
};
