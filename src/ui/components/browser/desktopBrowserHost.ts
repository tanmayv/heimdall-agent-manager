// Desktop webview Browser tabs: in the desktop app, a session on a bridge that
// runs on this machine is shown in a native view (src/ui/electron/browserViews.cts)
// placed over the tab, instead of streamed frames. Everything here is a no-op
// on the web UI, on phones and in apps without the desktop-session API: those
// keep the stream (docs/shared-browser.md, "Desktop webview Browser tabs").
import { desktopCapabilities, type DesktopBrowserCursor, type DesktopBrowserFocusEvent, type DesktopBrowserViewBounds } from '../../bridge/desktopBridge.ts';
import { closeBrowserSession, openBrowserSession, type BrowserBacking, type BrowserSession } from './browserApi.ts';

/** The desktop-session part of the app's browser-view API, present only when complete. */
export interface DesktopBrowserHost {
  localBridges(): Promise<{ ok: boolean; bridgeIds?: string[]; error?: string }>;
  connectBridge(bridgeId: string): Promise<{ ok: boolean; code?: string; error?: string }>;
  attach(sessionId: string, bridgeId: string, url?: string): Promise<{ ok: boolean; targetId?: string; code?: string; error?: string }>;
  setBounds(sessionId: string, bounds: DesktopBrowserViewBounds, visible?: boolean): Promise<{ ok: boolean; error?: string }>;
  update(sessionId: string, update: { viewer?: string; cursor?: DesktopBrowserCursor | null }): Promise<{ ok: boolean; error?: string }>;
  destroy(sessionId: string): Promise<{ ok: boolean; error?: string }>;
  /** The native view's focus and blur (control follows focus); absent in older apps. */
  onFocus?(callback: (event: DesktopBrowserFocusEvent) => void): () => void;
}

const HOST_METHODS = ['localBridges', 'connectBridge', 'attach', 'setBounds', 'update', 'destroy'] as const;

/** The desktop app's browser-view host, or null (web UI, phone, or an older app). */
export function desktopBrowserHost(): DesktopBrowserHost | null {
  const views: any = desktopCapabilities().browserViews;
  return views && HOST_METHODS.every((name) => typeof views[name] === 'function') ? views as DesktopBrowserHost : null;
}

/**
 * The backing a new page on a bridge gets: desktop only in the desktop app,
 * for a bridge that runs on this machine and hosts desktop sessions, unless
 * the tab was switched to the stream. Everything else streams.
 */
export function chooseBrowserBacking(input: { host: boolean; local: boolean; bridgeDesktop: boolean; preferStream: boolean }): BrowserBacking {
  return input.host && input.local && input.bridgeDesktop && !input.preferStream ? 'desktop' : 'stream';
}

const LOCAL_CACHE_MS = 10_000;
let localCache: { at: number; host: DesktopBrowserHost; value: Promise<ReadonlySet<string>> } | undefined;

/** Ids of the bridges running on this machine (cached briefly); empty without a host. */
export function localBrowserBridges(host: DesktopBrowserHost | null, now = Date.now()): Promise<ReadonlySet<string>> {
  if (!host) return Promise.resolve(new Set());
  if (!localCache || localCache.host !== host || now - localCache.at > LOCAL_CACHE_MS) {
    const value = host.localBridges()
      .then((reply) => new Set(reply?.ok && Array.isArray(reply.bridgeIds) ? reply.bridgeIds.filter((id) => typeof id === 'string') : []))
      .catch(() => new Set<string>());
    localCache = { at: now, host, value };
  }
  return localCache.value;
}

export function resetLocalBrowserBridges() {
  localCache = undefined;
}

// ---- Views this renderer hosts ------------------------------------------

// Session id -> bridge id of every desktop view this window created. The dock
// mounts only the active tab, so a view outlives its tab's mount (it is hidden
// while the tab is not shown) and is torn down when no open tab shows its
// session any more (retainDesktopBrowserViews).
const hosted = new Map<string, string>();

export function noteDesktopBrowserView(sessionId: string, bridgeId: string) {
  hosted.set(sessionId, bridgeId);
}

export function hostedDesktopBrowserViews(): ReadonlyMap<string, string> {
  return hosted;
}

/**
 * Tears down the desktop views of sessions no open Browser tab shows any more
 * (the tab was closed, switched to the stream or opened another page) and
 * closes their sessions: a desktop session cannot outlive its view.
 */
export function retainDesktopBrowserViews(
  open: ReadonlySet<string>,
  host: Pick<DesktopBrowserHost, 'destroy'> | null = desktopBrowserHost(),
  close: (sessionId: string) => Promise<void> = closeBrowserSession,
): string[] {
  const dropped: string[] = [];
  for (const sessionId of [...hosted.keys()]) {
    if (open.has(sessionId)) continue;
    hosted.delete(sessionId);
    dropped.push(sessionId);
    void host?.destroy(sessionId).catch(() => undefined);
    void close(sessionId).catch(() => undefined);
  }
  return dropped;
}

// ---- Placement ----------------------------------------------------------

type Rect = { left: number; top: number; width: number; height: number };

/** Elements that float over the page (menus, dialogs, popovers, tooltips). A native view would cover them. */
export const FLOATING_UI_SELECTOR = '[role="menu"],[role="listbox"],[role="dialog"],[role="alertdialog"],[role="tooltip"],[aria-modal="true"],[data-floating-ui-portal]';

function intersects(a: Rect, b: Rect): boolean {
  return a.width > 0 && a.height > 0 && b.width > 0 && b.height > 0 &&
    a.left < b.left + b.width && b.left < a.left + a.width && a.top < b.top + b.height && b.top < a.top + a.height;
}

/**
 * True when a menu, dialog or popover overlaps `rect`. The native view is
 * drawn above the app page, so it hides while one is open over it.
 */
export function coveredByFloatingUi(rect: Rect, root: ParentNode | undefined, inside?: Node | null): boolean {
  if (!root) return false;
  for (const node of Array.from(root.querySelectorAll(FLOATING_UI_SELECTOR))) {
    if (inside && inside.contains(node)) continue;
    const box = (node as HTMLElement).getBoundingClientRect?.();
    if (box && intersects(rect, box)) return true;
  }
  return false;
}

/**
 * Where the native view goes for the tab's page area: its rectangle in CSS
 * pixels of the app page, and whether it is shown. It hides while the area has
 * no size (tab or pane hidden), the window is hidden, the session is not live
 * (the state card must show) or floating UI covers it.
 */
export function desktopViewPlacement(rect: Rect | undefined, state: { pageVisible: boolean; live: boolean; covered: boolean }): { bounds: DesktopBrowserViewBounds; visible: boolean } {
  const bounds = rect
    ? { x: Math.round(rect.left), y: Math.round(rect.top), width: Math.max(0, Math.round(rect.width)), height: Math.max(0, Math.round(rect.height)) }
    : { x: 0, y: 0, width: 0, height: 0 };
  const visible = bounds.width > 0 && bounds.height > 0 && state.pageVisible && state.live && !state.covered;
  return { bounds, visible };
}

export function placementKey(placement: { bounds: DesktopBrowserViewBounds; visible: boolean }): string {
  const { x, y, width, height } = placement.bounds;
  return `${x},${y},${width},${height},${placement.visible ? 1 : 0}`;
}

/** Token colors for the agent cursor drawn over a native view (it cannot read the app's CSS). */
export function agentCursorColors(doc: Document | undefined = typeof document === 'undefined' ? undefined : document): { color: string; labelColor: string } {
  const fallback = { color: '#7cceff', labelColor: '#121212' };
  try {
    if (!doc?.documentElement || !doc.defaultView) return fallback;
    const style = doc.defaultView.getComputedStyle(doc.documentElement);
    return {
      color: style.getPropertyValue('--color-info').trim() || fallback.color,
      labelColor: style.getPropertyValue('--color-accent-fg').trim() || fallback.labelColor,
    };
  } catch {
    return fallback;
  }
}

// ---- Opening URLs -------------------------------------------------------

// The bridge never navigates a desktop view: the view loads the address the
// session was opened with. The opener records it here for the tab's view.
const openingUrls = new Map<string, string>();

export function noteDesktopOpeningUrl(sessionId: string, url: string) {
  openingUrls.set(sessionId, url);
}

/** The address a new desktop session's view loads (once), else the page's current one. */
export function takeDesktopOpeningUrl(sessionId: string, current: string | undefined): string {
  const url = openingUrls.get(sessionId);
  openingUrls.delete(sessionId);
  return url || current || 'about:blank';
}

/**
 * Opens a page on a bridge with the chosen backing. A desktop open first
 * registers the app's relay with the bridge; if that or the desktop open
 * fails (an older bridge or Hub, the bridge restarted), the page opens as a
 * stream instead.
 */
export async function openBrowserPage(bridgeId: string, url: string, backing: BrowserBacking, host: DesktopBrowserHost | null = desktopBrowserHost()): Promise<BrowserSession> {
  if (backing === 'desktop' && host) {
    const linked = await host.connectBridge(bridgeId).catch(() => ({ ok: false }));
    if (linked.ok) {
      try {
        const session = await openBrowserSession(bridgeId, url, undefined, 'desktop');
        noteDesktopOpeningUrl(session.sessionId, url);
        return session;
      } catch {
        // Fall through to the stream.
      }
    }
  }
  return openBrowserSession(bridgeId, url);
}
