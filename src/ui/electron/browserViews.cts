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
        destroy(entry.sessionId);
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

  async function create(sessionId: unknown, url: unknown) {
    const win = deps.getWindow();
    if (!win || win.isDestroyed()) return { ok: false, error: 'The app window is not open.' };
    if (!validSessionId(sessionId)) return { ok: false, error: 'Invalid browser session id.' };
    const target = url === undefined || url === '' ? 'about:blank' : url;
    if (!relayNavigationAllowed(target)) return { ok: false, error: 'Only http(s) pages can be opened in a desktop browser tab.' };
    if (views.has(sessionId)) return { ok: true, sessionId, targetId: views.get(sessionId).targetId };
    if (views.size >= MAX_BROWSER_VIEWS) return { ok: false, error: `At most ${MAX_BROWSER_VIEWS} desktop browser tabs can be open.` };
    const activeRelay = await ensureRelay();
    browserSession();
    bindWindow(win);
    const view = new deps.WebContentsView({ webPreferences: browserViewWebPreferences() });
    const entry: any = { sessionId, view, targetId: crypto.randomBytes(16).toString('hex').toUpperCase(), destroyed: false, resetting: false };
    views.set(sessionId, entry);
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
    wc.on('render-process-gone', () => { if (!entry.destroyed) log(`browser view ${sessionId}: page process gone`); });
    view.setVisible(false);
    win.contentView.addChildView(view);
    try {
      await attachDebugger(entry);
    } catch (error: any) {
      destroy(sessionId);
      return { ok: false, error: `Could not attach to the browser tab: ${error?.message || error}` };
    }
    if (entry.destroyed) return { ok: false, error: 'The browser tab was closed.' };
    activeRelay.addTarget({
      targetId: entry.targetId,
      info: () => (entry.destroyed ? { title: '', url: '' } : { title: wc.getTitle(), url: wc.getURL() }),
      send: (method: string, params: any, childSessionId?: string) => wc.debugger.sendCommand(method, params, childSessionId),
      clientsChanged: (count: number) => { if (count === 0) void resetDebugger(entry); },
    });
    void wc.loadURL(target).catch(() => undefined);
    return { ok: true, sessionId, targetId: entry.targetId };
  }

  function setBounds(sessionId: unknown, rawBounds: unknown, visible: unknown) {
    if (!validSessionId(sessionId)) return { ok: false, error: 'Invalid browser session id.' };
    const entry = views.get(sessionId);
    if (!entry) return { ok: false, error: 'No desktop browser tab for that session.' };
    const win = deps.getWindow();
    const bounds = viewBounds(rawBounds, win && !win.isDestroyed() ? win.webContents.getZoomFactor() : 1);
    if (!bounds) return { ok: false, error: 'Invalid bounds.' };
    entry.view.setBounds(bounds);
    entry.view.setVisible(visible !== false && bounds.width > 0 && bounds.height > 0);
    return { ok: true };
  }

  function destroy(sessionId: unknown) {
    if (!validSessionId(sessionId)) return { ok: false, error: 'Invalid browser session id.' };
    const entry = views.get(sessionId);
    if (!entry) return { ok: true };
    views.delete(sessionId);
    entry.destroyed = true;
    relay?.removeTarget(entry.targetId);
    const wc = entry.view.webContents;
    try { if (wc.debugger.isAttached()) wc.debugger.detach(); } catch { /* already gone */ }
    try { if (boundWindow && !boundWindow.isDestroyed()) boundWindow.contentView.removeChildView(entry.view); } catch { /* window gone */ }
    try { if (!wc.isDestroyed()) wc.close(); } catch { /* already closed */ }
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
