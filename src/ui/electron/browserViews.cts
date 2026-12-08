// Desktop webview browser tabs: one isolated web contents per shared-browser
// session, shown inside the main window where the renderer places it, and
// served to CDP clients through the scoped relay (browserRelay.cts).
//
// Security model:
// - Views live in their own persistent partition, sandboxed, with no preload,
//   no Node integration and no <webview>; they cannot reach the app's IPC.
// - A page's window.open(url, name, features) gets a real child window in the
//   same partition and sandbox (sign-in popups need window.opener), capped per
//   view and closed with it; popups are never registered with the relay.
// - Only these views' debuggers are registered with the relay. The Heimdall UI
//   renderer is never attached, so it is not listed or attachable over CDP, and
//   the app never opens an app-wide debugging port.
// - Every IPC handler goes through the caller's origin-checked registrar (the
//   main window's own document on the trusted UI origin). Focus changes go
//   back the other way only through the caller's notify, which sends to that
//   same document only.

const crypto = require('crypto');
const { BrowserRelay, relayNavigationAllowed } = require('./browserRelay.cjs');

const BROWSER_VIEW_PARTITION = 'persist:heimdall-browser';
// Matches the bridge's per-bridge limit on shared-browser sessions.
const MAX_BROWSER_VIEWS = 8;
// Live popup windows per view, nested popups included.
const MAX_POPUPS_PER_VIEW = 2;
// A popup the handler allowed holds its slot until its window exists (or, if
// the page never shows it, until this long has passed).
const POPUP_RESERVATION_MS = 10000;
const SESSION_ID_PATTERN = /^[A-Za-z0-9_-]{1,128}$/;
// Schemes a view may request; everything else (file:, chrome:, devtools:, ...)
// is cancelled in the partition's request filter.
const ALLOWED_REQUEST_SCHEMES = new Set(['http:', 'https:', 'ws:', 'wss:', 'data:', 'blob:', 'about:']);

const BROWSER_VIEW_CHANNELS = {
  create: 'heimdall-browser-view:create',
  setBounds: 'heimdall-browser-view:set-bounds',
  destroy: 'heimdall-browser-view:destroy',
  relay: 'heimdall-browser-view:relay',
  localBridges: 'heimdall-browser-view:local-bridges',
  connectBridge: 'heimdall-browser-view:connect-bridge',
  attach: 'heimdall-browser-view:attach',
  update: 'heimdall-browser-view:update',
};
// Main -> renderer: a view (or one of its popups) gained or lost focus, as
// { sessionId, focused }. Browser tab control follows it.
const BROWSER_VIEW_FOCUS_CHANNEL = 'heimdall-browser-view:focus';

// Native input that counts as a person taking control. Hovering (mouseMove,
// mouseEnter/Leave) does not; key-up and mouse-up follow a down that already
// took.
const TAKE_INPUT_TYPES = new Set(['mouseDown', 'mouseWheel', 'rawKeyDown', 'keyDown', 'char', 'touchStart', 'gestureTapDown', 'gestureScrollBegin']);
// Input events the agent's own CDP Input.* commands cause are not a person's:
// input this soon after one is ignored.
const AGENT_INPUT_QUIET_MS = 400;
// At most one take report per session in this window (a typing burst).
const TAKE_REPORT_MS = 400;
// The agent cursor overlay: a small transparent view above the page.
const CURSOR_OVERLAY_SIZE = { width: 96, height: 40 };
const CSS_COLOR_PATTERN = /^(#[0-9a-fA-F]{3,8}|rgba?\([0-9.,%\s]+\))$/;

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

function httpUrl(url: unknown): boolean {
  try { const { protocol } = new URL(String(url)); return protocol === 'http:' || protocol === 'https:'; } catch { return false; }
}

// What a view (or one of its popups) does with window.open / a target link:
// 'popup' opens a real child window, 'navigate' loads the URL in place,
// 'deny' does nothing. Only http(s) is ever opened or loaded.
function windowOpenDecision(details: any, livePopups: number): 'popup' | 'navigate' | 'deny' {
  if (!httpUrl(details?.url)) return 'deny';
  if (details?.disposition === 'new-window') return livePopups < MAX_POPUPS_PER_VIEW ? 'popup' : 'deny';
  // foreground-tab / background-tab (a target link) and anything else: no tabs
  // inside a tab, so the page follows the link itself.
  return 'navigate';
}

// A popup is as locked down as its view: same partition, sandboxed, no preload,
// no Node and no <webview>. Its opener is kept, so a sign-in popup can report
// back to the page that opened it.
function popupWindowOptions(parent: any) {
  return {
    parent,
    webPreferences: {
      partition: BROWSER_VIEW_PARTITION,
      sandbox: true,
      contextIsolation: true,
      nodeIntegration: false,
      nodeIntegrationInSubFrames: false,
      nodeIntegrationInWorker: false,
      webviewTag: false,
    },
  };
}

// The agent cursor overlay page: the pointer glyph of the app's icon set and
// an "Agent" label, updated through window.heimdallCursor(state).
const CURSOR_OVERLAY_HTML = `<!doctype html><html><head><meta charset="utf-8"><style>
html,body{margin:0;background:transparent;overflow:hidden;font:500 11px/16px system-ui,sans-serif}
#c{position:absolute;left:4px;top:4px;display:none}
svg{position:absolute;left:-4px;top:-2px;filter:drop-shadow(0 1px 1px rgba(0,0,0,.45))}
#l{position:absolute;left:12px;top:16px;padding:0 6px;border-radius:4px;white-space:nowrap}
#p{position:absolute;left:-12px;top:-12px;width:20px;height:20px;border:2px solid;border-radius:50%;opacity:0}
#p.on{animation:p .6s ease-out 1}
@keyframes p{from{transform:scale(.4);opacity:1}to{transform:scale(1.6);opacity:0}}
@media (prefers-reduced-motion:reduce){#p.on{animation:none}}
</style></head><body><div id="c"><span id="p"></span><svg viewBox="0 0 24 24" width="16" height="16"><path d="m5 3 14 10-7 1-3 7L5 3Z" fill="none" stroke="currentColor" stroke-width="2" stroke-linejoin="round"/></svg><span id="l">Agent</span></div>
<script>window.heimdallCursor=function(s){var c=document.getElementById('c'),l=document.getElementById('l'),p=document.getElementById('p');
if(!s){c.style.display='none';return}c.style.display='block';c.style.color=s.color;p.style.borderColor=s.color;l.style.background=s.color;l.style.color=s.labelColor;
if(s.click){p.classList.remove('on');void p.offsetWidth;p.classList.add('on')}};</script></body></html>`;

function cssColor(value: unknown, fallback: string): string {
  return typeof value === 'string' && CSS_COLOR_PATTERN.test(value.trim()) ? value.trim() : fallback;
}

// The renderer's view of a session for its native view: the Hub viewer id
// (native input is reported as that viewer's take) and the agent cursor.
function viewUpdate(raw: any) {
  const update: any = {};
  if (raw && typeof raw === 'object' && 'viewer' in raw) {
    update.viewer = typeof raw.viewer === 'string' && /^[A-Za-z0-9_-]{0,128}$/.test(raw.viewer) ? raw.viewer : '';
  }
  if (raw && typeof raw === 'object' && 'cursor' in raw) {
    const c = raw.cursor;
    const unit = (value: unknown) => (typeof value === 'number' && Number.isFinite(value) ? Math.min(1, Math.max(0, value)) : NaN);
    if (c && typeof c === 'object' && !Number.isNaN(unit(c.x)) && !Number.isNaN(unit(c.y))) {
      update.cursor = {
        x: unit(c.x), y: unit(c.y),
        clicks: Number.isSafeInteger(c.clicks) && c.clicks >= 0 ? c.clicks : 0,
        color: cssColor(c.color, '#7cceff'), labelColor: cssColor(c.labelColor, '#121212'),
      };
    } else {
      update.cursor = null;
    }
  }
  return update;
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
  // Bridges on this machine (browserBridgeLink.cts); without it, views are
  // never bound to a bridge session.
  bridges?: any;
  // Sends a main -> renderer message to the main window's trusted document
  // (main.cts checks its origin); without it, focus is not reported.
  notify?: (channel: string, payload: any) => void;
  now?: () => number;
  log?: (message: string) => void;
}

function installBrowserViews(deps: BrowserViewDeps) {
  const log = deps.log || ((message: string) => console.warn(`[heimdall] ${message}`));
  const now = deps.now || Date.now;
  const views = new Map<string, any>();
  let partition: any = null;
  let relay: any = null;
  let relayStarting: Promise<any> | null = null;
  let boundWindow: any = null;

  function browserSession() {
    if (partition) return partition;
    partition = deps.session.fromPartition(BROWSER_VIEW_PARTITION);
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
      bridgeId: '', viewer: '', cursor: null, overlay: null, shownClicks: 0, agentInputAt: 0, takeAt: 0, personInputAt: 0,
      popups: new Set<any>(), popupReservations: [] as any[],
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
    guardWindowOpens(entry, wc);
    const changed = () => { if (!entry.destroyed) relay?.targetInfoChanged(entry.targetId); };
    wc.on('page-title-updated', changed);
    wc.on('did-navigate', changed);
    wc.on('did-navigate-in-page', changed);
    wc.on('render-process-gone', () => { if (!entry.destroyed) log(`browser view ${entry.sessionId}: page process gone`); });
    // A person's own input in the page takes control on the bridge; focus
    // and blur go to the app.
    forwardFocus(entry, wc);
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
      send: (method: string, params: any, childSessionId?: string) => {
        if (typeof method !== 'string' || !method.startsWith('Input.')) return wc.debugger.sendCommand(method, params, childSessionId);
        // The agent's input is not a person's take: mark it before and after
        // it reaches the page.
        entry.agentInputAt = now();
        return wc.debugger.sendCommand(method, params, childSessionId).finally(() => { entry.agentInputAt = now(); });
      },
      clientsChanged: (count: number) => { if (count === 0) void resetDebugger(entry); },
    });
    entry.registered = true;
    void wc.loadURL(target).catch(() => undefined);
    return { ok: true, sessionId: entry.sessionId, targetId: entry.targetId };
  }

  // window.open policy for a view and, recursively, for its popups, which all
  // share the view's popup cap. Popups are tracked on the entry only: the
  // relay never sees them, so agents still get one page per tab.
  function guardWindowOpens(entry: any, wc: any) {
    wc.setWindowOpenHandler((details: any) => {
      const decision = entry.destroyed ? 'deny' : windowOpenDecision(details, livePopups(entry));
      if (decision === 'navigate') void wc.loadURL(details.url).catch(() => undefined);
      if (decision !== 'popup') return { action: 'deny' };
      reservePopup(entry);
      return { action: 'allow', overrideBrowserWindowOptions: popupWindowOptions(boundWindow || deps.getWindow()) };
    });
    wc.on('did-create-window', (popup: any) => trackPopup(entry, popup));
    wc.on('will-attach-webview', (event: any) => event.preventDefault());
  }

  function livePopups(entry: any): number {
    return entry.popups.size + entry.popupReservations.length;
  }

  function reservePopup(entry: any) {
    const reservation: any = {};
    reservation.timer = setTimeout(() => releaseReservation(entry, reservation), POPUP_RESERVATION_MS);
    reservation.timer.unref?.();
    entry.popupReservations.push(reservation);
  }

  function releaseReservation(entry: any, reservation?: any) {
    const index = reservation ? entry.popupReservations.indexOf(reservation) : 0;
    if (index < 0 || index >= entry.popupReservations.length) return;
    clearTimeout(entry.popupReservations[index].timer);
    entry.popupReservations.splice(index, 1);
  }

  function trackPopup(entry: any, popup: any) {
    releaseReservation(entry);
    if (entry.destroyed || entry.torndown) { closePopup(popup); return; }
    entry.popups.add(popup);
    popup.on('closed', () => entry.popups.delete(popup));
    guardWindowOpens(entry, popup.webContents);
    // A sign-in popup is part of the page: a person's input in it, or focusing
    // it, keeps or takes control. It opens focused; when the agent's click
    // opened it, that first focus is not a person's.
    forwardFocus(entry, popup.webContents, entry.agentInputAt >= entry.personInputAt);
  }

  function closePopup(popup: any) {
    try { if (!popup.isDestroyed()) popup.destroy(); } catch { /* already gone */ }
  }

  // Bounds given while the view is still being created apply once it exists.
  function applyBounds(entry: any) {
    if (!entry.view) return;
    if (entry.bounds) entry.view.setBounds(entry.bounds);
    entry.view.setVisible(shown(entry));
    applyCursor(entry);
  }

  function shown(entry: any): boolean {
    return Boolean(entry.bounds) && entry.visible && entry.bounds.width > 0 && entry.bounds.height > 0;
  }

  // Whether native input is a person's: a key or button press (not hover)
  // that is not the echo of the agent's own Input.* commands.
  function personInput(entry: any, type: unknown): boolean {
    if (entry.destroyed || typeof type !== 'string' || !TAKE_INPUT_TYPES.has(type)) return false;
    const at = now();
    if (at - entry.agentInputAt < AGENT_INPUT_QUIET_MS) return false;
    entry.personInputAt = at;
    return true;
  }

  // A person's own input takes control on the bridge.
  function nativeInput(entry: any) {
    if (!entry.bridgeId || !deps.bridges) return;
    const at = now();
    if (at - entry.takeAt < TAKE_REPORT_MS) return;
    entry.takeAt = at;
    void Promise.resolve(deps.bridges.input(entry.bridgeId, entry.sessionId, entry.viewer)).catch(() => undefined);
  }

  // The renderer cannot see focus inside a native view, so the view's (and
  // its popups') focus and blur are reported to it. A focus that is not a
  // person's (right around the agent's own Input.* commands, or the first
  // focus of a popup the agent's click opened) is held back until the
  // person's first input in that page.
  function forwardFocus(entry: any, wc: any, agentOpened = false) {
    let unreported = false;
    let first = true;
    const report = (focused: boolean) => {
      if (entry.destroyed || !deps.notify) return;
      try { deps.notify(BROWSER_VIEW_FOCUS_CHANNEL, { sessionId: entry.sessionId, focused }); } catch { /* window gone */ }
    };
    const input = (_event: any, event: any) => {
      if (!personInput(entry, event?.type)) return;
      nativeInput(entry);
      if (unreported) { unreported = false; report(true); }
    };
    wc.on('input-event', input);
    wc.on('before-input-event', input);
    wc.on('focus', () => {
      const agents = (first && agentOpened) || now() - entry.agentInputAt < AGENT_INPUT_QUIET_MS;
      first = false;
      unreported = agents;
      if (!agents) report(true);
    });
    wc.on('blur', () => { unreported = false; report(false); });
  }

  // The agent cursor is a small transparent view stacked above the page view
  // (the app's DOM cannot draw over a native view). It is created on first use
  // and hidden whenever the page view is.
  function applyCursor(entry: any) {
    const cursor = entry.cursor;
    const visible = Boolean(cursor) && shown(entry) && !entry.destroyed;
    if (!visible) {
      entry.overlay?.setVisible(false);
      return;
    }
    const win = boundWindow;
    if (!win || win.isDestroyed()) return;
    if (!entry.overlay) {
      const overlay = new deps.WebContentsView({ webPreferences: {
        sandbox: true, contextIsolation: true, nodeIntegration: false, webviewTag: false, partition: 'heimdall-browser-cursor',
      } });
      overlay.setBackgroundColor?.('#00000000');
      overlay.webContents.setWindowOpenHandler?.(() => ({ action: 'deny' }));
      overlay.webContents.on?.('will-navigate', (event: any) => event.preventDefault());
      entry.overlay = overlay;
      entry.overlayReady = overlay.webContents.loadURL(`data:text/html;charset=utf-8,${encodeURIComponent(CURSOR_OVERLAY_HTML)}`).catch(() => undefined);
    }
    // Adding again keeps the overlay on top of views created after it.
    win.contentView.addChildView(entry.overlay);
    const b = entry.bounds;
    const left = Math.round(b.x + cursor.x * b.width);
    const top = Math.round(b.y + cursor.y * b.height);
    // The overlay starts 4 px up-left of the point (the glyph's tip) and is
    // cut at the page view's right and bottom edges.
    const x = Math.max(b.x, Math.min(left - 4, b.x + b.width - 1));
    const y = Math.max(b.y, Math.min(top - 4, b.y + b.height - 1));
    entry.overlay.setBounds({
      x, y,
      width: Math.max(0, Math.min(CURSOR_OVERLAY_SIZE.width, b.x + b.width - x)),
      height: Math.max(0, Math.min(CURSOR_OVERLAY_SIZE.height, b.y + b.height - y)),
    });
    entry.overlay.setVisible(true);
    const click = cursor.clicks > entry.shownClicks;
    entry.shownClicks = cursor.clicks;
    const state = JSON.stringify({ color: cursor.color, labelColor: cursor.labelColor, click });
    const overlay = entry.overlay;
    void Promise.resolve(entry.overlayReady).then(() => {
      if (!overlay.webContents.isDestroyed?.()) return overlay.webContents.executeJavaScript(`window.heimdallCursor&&window.heimdallCursor(${state})`);
    }).catch(() => undefined);
  }

  function update(sessionId: unknown, raw: unknown) {
    if (!validSessionId(sessionId)) return { ok: false, error: 'Invalid browser session id.' };
    const entry = views.get(sessionId);
    if (!entry) return { ok: false, error: 'No desktop browser tab for that session.' };
    const next = viewUpdate(raw);
    if ('viewer' in next) entry.viewer = next.viewer;
    if ('cursor' in next) {
      entry.cursor = next.cursor;
      applyCursor(entry);
    }
    return { ok: true };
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
    while (entry.popupReservations.length) releaseReservation(entry);
    const popups = [...entry.popups];
    entry.popups.clear();
    for (const popup of popups) closePopup(popup);
    const overlay = entry.overlay;
    entry.overlay = null;
    if (overlay) {
      try { if (boundWindow && !boundWindow.isDestroyed()) boundWindow.contentView.removeChildView(overlay); } catch { /* window gone */ }
      try { if (!overlay.webContents.isDestroyed()) overlay.webContents.close(); } catch { /* already closed */ }
    }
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

  // ---- Bridge-bound views (desktop-backed sessions) ----

  async function localBridges() {
    if (!deps.bridges) return { ok: true, bridgeIds: [] };
    try {
      return { ok: true, bridgeIds: await deps.bridges.localBridges() };
    } catch (error: any) {
      return { ok: false, bridgeIds: [], error: String(error?.message || error) };
    }
  }

  // Registers the relay with a bridge on this machine, before the renderer
  // asks the Hub for a desktop session on it (the bridge refuses one without).
  async function connectBridge(bridgeId: unknown) {
    if (!deps.bridges) return { ok: false, code: 'unsupported', error: 'Desktop browser tabs are not available.' };
    const result = await deps.bridges.connect(bridgeId);
    return result.ok ? { ok: true } : { ok: false, code: result.code, error: result.error };
  }

  // Creates the session's view and binds it on the bridge. A view the bridge
  // does not accept is closed again.
  async function attach(sessionId: unknown, bridgeId: unknown, url: unknown) {
    if (!deps.bridges) return { ok: false, code: 'unsupported', error: 'Desktop browser tabs are not available.' };
    if (typeof bridgeId !== 'string' || !/^[A-Za-z0-9_.:-]{1,128}$/.test(bridgeId)) return { ok: false, code: 'invalid', error: 'Invalid bridge id.' };
    const existing = validSessionId(sessionId) ? views.get(sessionId) : undefined;
    if (existing && existing.bridgeId && existing.bridgeId !== bridgeId) return { ok: false, code: 'duplicate', error: 'That browser tab belongs to another bridge.' };
    const created = await create(sessionId, url);
    if (!created.ok) return created;
    const entry = views.get(sessionId as string);
    if (!entry || entry.destroyed) return { ok: false, error: 'The browser tab was closed.' };
    if (entry.bridgeId === bridgeId) return created;
    const bound = await deps.bridges.bind(bridgeId, sessionId, created.targetId);
    if (!bound.ok) {
      destroyEntry(entry);
      return { ok: false, code: bound.code, error: bound.error };
    }
    if (entry.destroyed) return { ok: false, error: 'The browser tab was closed.' };
    entry.bridgeId = bridgeId;
    return created;
  }

  deps.handle(BROWSER_VIEW_CHANNELS.create, (sessionId: unknown, url: unknown) => create(sessionId, url));
  deps.handle(BROWSER_VIEW_CHANNELS.setBounds, (sessionId: unknown, bounds: unknown, visible: unknown) => setBounds(sessionId, bounds, visible));
  deps.handle(BROWSER_VIEW_CHANNELS.destroy, (sessionId: unknown) => destroy(sessionId));
  deps.handle(BROWSER_VIEW_CHANNELS.relay, () => relayInfo());
  deps.handle(BROWSER_VIEW_CHANNELS.localBridges, () => localBridges());
  deps.handle(BROWSER_VIEW_CHANNELS.connectBridge, (bridgeId: unknown) => connectBridge(bridgeId));
  deps.handle(BROWSER_VIEW_CHANNELS.attach, (sessionId: unknown, bridgeId: unknown, url: unknown) => attach(sessionId, bridgeId, url));
  deps.handle(BROWSER_VIEW_CHANNELS.update, (sessionId: unknown, raw: unknown) => update(sessionId, raw));

  return {
    create, setBounds, destroy, destroyAll, relayInfo, localBridges, connectBridge, attach, update,
    views,
    get relay() { return relay; },
    async dispose() {
      destroyAll();
      await Promise.resolve(deps.bridges?.dispose()).catch(() => undefined);
      await relay?.close(); relay = null; relayStarting = null;
    },
  };
}

module.exports = {
  installBrowserViews, browserViewWebPreferences, viewBounds, requestAllowed, viewUpdate, windowOpenDecision, popupWindowOptions,
  BROWSER_VIEW_PARTITION, BROWSER_VIEW_CHANNELS, BROWSER_VIEW_FOCUS_CHANNEL, MAX_BROWSER_VIEWS, MAX_POPUPS_PER_VIEW,
};
