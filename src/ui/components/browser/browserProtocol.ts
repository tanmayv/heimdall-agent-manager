// Shared browser: the viewer WebSocket between the UI and the Hub
// (GET /api/v1/browser/sessions/{id}/view). Contract: src/contracts/browser_viewer.odin
// and docs/shared-browser.md. Every message uses the browser_* envelope with
// exactly the listed payload members; the Hub rejects anything else.
import type { InputPacerLimits, StreamInputEvent } from '../streams/streamInput.ts';

export const BROWSER_PROTOCOL_VERSION = 1;
/** BROWSER_WIRE_KIND_FRAME: frames use the stream piece layout under this kind. */
export const BROWSER_WIRE_KIND_FRAME = 0x06;
/** BROWSER_MAX_FRAME_BYTES. */
export const BROWSER_MAX_FRAME_BYTES = 1_400_000;
/** BROWSER_MAX_ATTACH_DIMENSION: largest viewport the Hub accepts, in device pixels. */
export const BROWSER_MAX_VIEWPORT = 16384;
export const BROWSER_MAX_FRAME_SEQ = 2 ** 53 - 1;
const SESSION_ID = /^[0-9a-f]{32}$/;

/**
 * The Hub relays at most 120 input messages per viewer per second. Each paced
 * batch is one message, so at most 100 events per second (60 of them motion)
 * stays clear of that limit while keeping pointer motion smooth.
 */
export const BROWSER_INPUT_LIMITS: InputPacerLimits = { windowMs: 1000, maxTotal: 100, maxContinuous: 60, continuousInterval: 16 };

/** This viewer's view of who holds control (BROWSER_CONTROL_VIEW_*). */
export type BrowserControl = 'you' | 'another-viewer' | 'agent' | 'unclaimed';

export type BrowserTabState = {
  url: string;
  title: string;
  loading: boolean;
  canGoBack: boolean;
  canGoForward: boolean;
};

export type BrowserCursor = { x: number; y: number; kind: 'move' | 'click' };

export type BrowserViewerEvent =
  | { type: 'hello'; sessionId: string; viewer: string; bridgeId: string; instance: string; backing: 'stream' | 'desktop' }
  | ({ type: 'tab' } & BrowserTabState)
  | { type: 'control'; control: BrowserControl }
  | ({ type: 'cursor' } & BrowserCursor)
  | { type: 'result'; ref: string; command: string; ok: boolean; code: string }
  | { type: 'ended'; reason: string };

export function isBrowserSessionId(id: unknown): id is string {
  return typeof id === 'string' && SESSION_ID.test(id);
}

/**
 * The link to a Browser tab, as its Copy link button gives it: it opens the
 * tab for its owner (SharedTabLink.tsx), and every `ham-ctl browser` command
 * takes it in place of the session id.
 */
export function browserTabLink(sessionId: string, origin: string): string {
  return `${origin.replace(/\/+$/, '')}/#/streams/${sessionId}`;
}

function envelope(type: string, payload: Record<string, unknown>) {
  return JSON.stringify({ type, protocol_version: BROWSER_PROTOCOL_VERSION, payload });
}

export const browserMessages = {
  ack: (frameSeq: number) => envelope('browser_viewer_ack', { frame_seq: frameSeq }),
  input: (events: StreamInputEvent[]) => envelope('browser_viewer_input', { events }),
  control: (action: 'take' | 'release') => envelope('browser_viewer_control', { action }),
  navigate: (url: string, ref = '') => envelope('browser_viewer_navigate', { ref, url }),
  history: (action: 'back' | 'forward' | 'reload', ref = '') => envelope('browser_viewer_history', { ref, action }),
  viewport: (maxWidth: number, maxHeight: number, visible: boolean) =>
    envelope('browser_viewer_viewport', { max_width: maxWidth, max_height: maxHeight, visible }),
};

const str = (v: unknown) => (typeof v === 'string' ? v : undefined);
const bool = (v: unknown) => (typeof v === 'boolean' ? v : undefined);
const unit = (v: unknown) => (typeof v === 'number' && Number.isFinite(v) ? Math.min(1, Math.max(0, v)) : undefined);
const CONTROLS: readonly string[] = ['you', 'another-viewer', 'agent', 'unclaimed'];

/**
 * Decodes one Hub text message for `sessionId`. Unknown types, other versions,
 * other sessions' state and malformed payloads return undefined.
 */
export function decodeBrowserViewerMessage(raw: string, sessionId: string): BrowserViewerEvent | undefined {
  let message: any;
  try {
    message = JSON.parse(raw);
  } catch {
    return undefined;
  }
  if (!message || message.protocol_version !== BROWSER_PROTOCOL_VERSION) return undefined;
  const p = message.payload;
  if (!p || typeof p !== 'object' || Array.isArray(p)) return undefined;
  switch (message.type) {
    case 'browser_viewer_hello': {
      const [id, viewer, bridgeId, instance] = [str(p.session_id), str(p.viewer), str(p.bridge_id), str(p.instance)];
      if (id !== sessionId || viewer === undefined || bridgeId === undefined || instance === undefined) return undefined;
      // backing: absent from Hubs older than desktop-backed sessions (stream).
      return { type: 'hello', sessionId: id, viewer, bridgeId, instance, backing: p.backing === 'desktop' ? 'desktop' : 'stream' };
    }
    case 'browser_tab_state': {
      const [url, title] = [str(p.url), str(p.title)];
      const [loading, canGoBack, canGoForward] = [bool(p.loading), bool(p.can_go_back), bool(p.can_go_forward)];
      if (p.session_id !== sessionId || url === undefined || title === undefined ||
          loading === undefined || canGoBack === undefined || canGoForward === undefined) return undefined;
      return { type: 'tab', url, title, loading, canGoBack, canGoForward };
    }
    case 'browser_viewer_control_state':
      return CONTROLS.includes(p.control) ? { type: 'control', control: p.control } : undefined;
    case 'browser_cursor': {
      const [x, y] = [unit(p.x), unit(p.y)];
      if (p.session_id !== sessionId || x === undefined || y === undefined || (p.kind !== 'move' && p.kind !== 'click')) return undefined;
      return { type: 'cursor', x, y, kind: p.kind };
    }
    case 'browser_viewer_result': {
      const [ref, command, code, ok] = [str(p.ref), str(p.command), str(p.code), bool(p.ok)];
      if (ref === undefined || command === undefined || code === undefined || ok === undefined) return undefined;
      return { type: 'result', ref, command, ok, code };
    }
    case 'browser_viewer_ended': {
      const reason = str(p.reason);
      return reason === undefined ? undefined : { type: 'ended', reason };
    }
    default:
      return undefined;
  }
}

/**
 * Turns what a person typed in the URL bar into a URL the bridge accepts
 * (http(s) with a host, or about:blank). A bare host gets https://.
 * Returns undefined for anything else (file:, javascript:, ...).
 */
export function normalizeBrowserUrl(input: string): string | undefined {
  const text = input.trim();
  if (!text) return undefined;
  if (text.toLowerCase() === 'about:blank') return 'about:blank';
  const hasScheme = /^[a-z][a-z0-9+.-]*:/i.test(text) && !/^[^/:]+:\d+(\/|$)/.test(text);
  let url: URL;
  try {
    url = new URL(hasScheme ? text : `https://${text}`);
  } catch {
    return undefined;
  }
  if ((url.protocol !== 'http:' && url.protocol !== 'https:') || !url.hostname) return undefined;
  if (!hasScheme && !url.hostname.includes('.') && url.hostname !== 'localhost') return undefined;
  return url.toString();
}

export type Box = { width: number; height: number };

/** The size a frame of `frame` px takes when contained in `box` (letterboxed, never upscaled past the box). */
export function containSize(box: Box, frame: Box): Box {
  if (box.width <= 0 || box.height <= 0 || frame.width <= 0 || frame.height <= 0) return { width: 0, height: 0 };
  const scale = Math.min(box.width / frame.width, box.height / frame.height);
  return { width: Math.floor(frame.width * scale), height: Math.floor(frame.height * scale) };
}

/** Viewport to ask the Hub for: the box in device pixels, within the accepted range. */
export function viewportForBox(box: Box, devicePixelRatio = 1): Box {
  const dpr = Number.isFinite(devicePixelRatio) && devicePixelRatio > 0 ? devicePixelRatio : 1;
  const clamp = (n: number) => Math.max(0, Math.min(BROWSER_MAX_VIEWPORT, Math.round(n * dpr)));
  return { width: clamp(box.width), height: clamp(box.height) };
}

/** Toolbar wording for who holds control. */
export function browserControlLabel(control: BrowserControl | undefined): string {
  switch (control) {
    case 'you':
      return 'You have control';
    case 'agent':
      return 'Agent has control';
    case 'another-viewer':
      return 'Someone else has control';
    default:
      return 'View only';
  }
}

/** The control indicator's tooltip and accessible name: who has control, and what a click does. */
export function browserControlIndicatorLabel(control: BrowserControl | undefined): string {
  return `${browserControlLabel(control)}. ${control === 'you' ? 'Release' : 'Take control'}`;
}

const RESULT_MESSAGES: Record<string, string> = {
  invalid: 'That address cannot be opened.',
  navigation_failed: 'The page could not be loaded.',
  no_history: 'There is no page to go to.',
  timeout: 'The bridge did not answer in time.',
  bridge_offline: 'The bridge is offline.',
  busy: 'Too many requests are waiting. Try again.',
  browser_unavailable: 'The shared browser is not available on this bridge.',
  source_error: 'The shared browser stopped responding.',
  not_found: 'This browser session no longer exists.',
  limit: 'Too many browser sessions are open.',
  unauthorized: 'You cannot use this browser session.',
};

export function browserErrorMessage(code: string): string {
  return RESULT_MESSAGES[code] || 'Something went wrong in the shared browser.';
}

const END_MESSAGES: Record<string, string> = {
  closed: 'This browser session was closed.',
  tab_closed: 'The tab was closed in the shared browser.',
  browser_exited: 'The shared browser stopped.',
  source_error: 'The shared browser stopped responding.',
  instance_ended: 'The agent that opened this session has stopped.',
  not_found: 'This browser session no longer exists.',
  bridge_offline: 'The bridge went offline.',
};

export function browserEndedMessage(reason: string): string {
  return END_MESSAGES[reason] || 'This browser session ended.';
}

/** Tab-strip title for a browser tab: the page title, else its host, else "Browser". */
export function browserTabTitle(tab: Pick<BrowserTabState, 'title' | 'url'> | undefined): string {
  const title = tab?.title.trim();
  if (title) return title;
  try {
    const host = tab?.url ? new URL(tab.url).host : '';
    if (host) return host;
  } catch {
    // Not a parseable URL (scheme-only reports): fall through.
  }
  return 'Browser';
}
