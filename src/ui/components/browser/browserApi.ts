// Hub session API for shared-browser sessions (docs/shared-browser.md, "Hub session API").
import { apiAbsoluteUrl } from '../../api/apiBase.ts';
import { authenticatedStreamUrl } from '../../api/userStreamUrl.ts';
import { ApiError, cookieJsonFetch, cookieMutation } from '../../api/cookieFetch.ts';
import { sealBridgeOp } from '../../api/sealedOp.ts';
import { isBrowserSessionId } from './browserProtocol.ts';
import { BRIDGE_BROWSER_REJECTED_STATUS, parseBridgeBrowserConfig, type BridgeBrowserConfig } from './browserSetupGuide.ts';

export type BrowserBridge = {
  bridgeId: string;
  label: string;
  online: boolean;
  supported: boolean;
  /** The bridge also hosts desktop-backed sessions (a desktop app webview on its machine). */
  desktop: boolean;
  sessions: number;
  /** The bridge's OS as enrolled ("Linux", "Darwin", "Windows"); undefined from older Hubs or when unknown. */
  machineOs?: string;
};

/** Where a session's page is rendered: the bridge's shared browser (streamed) or a desktop app webview. */
export type BrowserBacking = 'stream' | 'desktop';

export function browserBacking(value: unknown): BrowserBacking {
  return value === 'desktop' ? 'desktop' : 'stream';
}

export type BrowserSession = {
  sessionId: string;
  bridgeId: string;
  /** Agent instance of an agent's session; empty for a person's. */
  instance: string;
  url: string;
  title: string;
  loading: boolean;
  canGoBack: boolean;
  canGoForward: boolean;
  /** Holder kind: none, viewer or agent. */
  control: string;
  viewers: number;
  backing: BrowserBacking;
};

/**
 * Pending secure forms of the agent sharing a session's tab (the Hub's
 * GET /api/v1/browser/sessions/{id}/secure-forms). Fetched by the secure-form
 * code, which sends its own owner header.
 */
export function browserSecureFormsPath(sessionId: string): string {
  return `/api/v1/browser/sessions/${sessionId}/secure-forms`;
}

export class BrowserApiError extends Error {
  readonly status: number;
  /** The bridge or Hub code the message starts with (limit, bridge_offline, ...), when present. */
  readonly code: string;
  constructor(status: number, message: string) {
    super(message || `Request failed (${status})`);
    this.status = status;
    this.code = /^([a-z_]+)\b/.exec(message)?.[1] ?? '';
  }
}

async function browserJson(path: string, init: RequestInit = {}): Promise<unknown> {
  const response = await fetch(apiAbsoluteUrl(path), { ...init, credentials: 'include', cache: 'no-store' });
  let body: any;
  try {
    body = await response.json();
  } catch {
    body = undefined;
  }
  if (!response.ok) throw new BrowserApiError(response.status, String(body?.error?.message || ''));
  return body?.data;
}

function toSession(row: any): BrowserSession | undefined {
  if (!row || !isBrowserSessionId(row.session_id) || typeof row.bridge_id !== 'string') return undefined;
  return {
    sessionId: row.session_id,
    bridgeId: row.bridge_id,
    instance: String(row.instance || ''),
    url: String(row.url || ''),
    title: String(row.title || ''),
    loading: Boolean(row.loading),
    canGoBack: Boolean(row.can_go_back),
    canGoForward: Boolean(row.can_go_forward),
    control: String(row.control || 'none'),
    viewers: Number(row.viewers) || 0,
    backing: browserBacking(row.backing),
  };
}

export async function listBrowserBridges(signal?: AbortSignal): Promise<BrowserBridge[]> {
  const rows = await browserJson('/api/v1/browser/bridges', { signal });
  if (!Array.isArray(rows)) return [];
  return rows.flatMap((row: any) => typeof row?.bridge_id === 'string' && row.bridge_id
    ? [{
        bridgeId: row.bridge_id,
        label: String(row.label || row.bridge_id),
        online: Boolean(row.online),
        supported: Boolean(row.supported),
        desktop: Boolean(row.desktop),
        sessions: Number(row.sessions) || 0,
        machineOs: typeof row.machine_os === 'string' && row.machine_os ? row.machine_os : undefined,
      }]
    : []);
}

export async function listBrowserSessions(signal?: AbortSignal): Promise<BrowserSession[]> {
  const rows = await browserJson('/api/v1/browser/sessions', { signal });
  return Array.isArray(rows) ? rows.flatMap((row) => toSession(row) ?? []) : [];
}

export async function getBrowserSession(sessionId: string, signal?: AbortSignal): Promise<BrowserSession> {
  const session = toSession(await browserJson(`/api/v1/browser/sessions/${encodeURIComponent(sessionId)}`, { signal }));
  if (!session) throw new BrowserApiError(500, 'invalid session');
  return session;
}

/** Opens a session; `backing` is sent only for a desktop-backed one (the stream request is unchanged). */
export async function openBrowserSession(bridgeId: string, url: string, signal?: AbortSignal, backing: BrowserBacking = 'stream'): Promise<BrowserSession> {
  const session = toSession(await browserJson('/api/v1/browser/sessions', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(backing === 'desktop' ? { bridge_id: bridgeId, url, backing } : { bridge_id: bridgeId, url }),
    signal,
  }));
  if (!session) throw new BrowserApiError(500, 'invalid session');
  return session;
}

export async function closeBrowserSession(sessionId: string): Promise<void> {
  await browserJson(`/api/v1/browser/sessions/${encodeURIComponent(sessionId)}`, { method: 'DELETE' });
}

// The viewer socket rides the session cookie plus expected_user; the Hub keeps the
// route Session-only and Origin-checked. No ws-ticket: see authenticatedStreamUrl.
export async function browserViewUrl(sessionId: string, signal?: AbortSignal): Promise<string> {
  const url = await authenticatedStreamUrl(`/api/v1/browser/sessions/${encodeURIComponent(sessionId)}/view`, signal);
  if (!url) throw new BrowserApiError(500, 'no browser window');
  return url;
}

// ---- Per-bridge browser setting (REQ-BRW-CFG-3/4) --------------------------
// GET/PUT /api/v1/bridges/{id}/browser: the Hub relays browser_config to the
// bridge over its WebSocket. A save applies on the bridge's next browser
// launch; no config.toml edit or restart.

function bridgeBrowserPath(bridgeId: string): string {
  return `/bridges/${encodeURIComponent(bridgeId)}/browser`;
}

/** The bridge's configured and resolved browser. Throws ApiError (409/503/504 when offline or too old). */
export async function getBridgeBrowserConfig(bridgeId: string): Promise<BridgeBrowserConfig> {
  return parseBridgeBrowserConfig(await cookieJsonFetch(bridgeBrowserPath(bridgeId)));
}

/**
 * Saves the browser executable path; `""` returns the bridge to
 * auto-detection. A path the bridge refuses throws ApiError 400 with its reason.
 */
export async function saveBridgeBrowserConfig(bridgeId: string, browserBinary: string): Promise<BridgeBrowserConfig> {
  // The bridge runs this path, so the save is sealed on this device and the bridge
  // reads the path from the seal.
  const sealed_op = await sealBridgeOp(bridgeId, 'browser_config', bridgeId, { browser_binary: browserBinary });
  const config = parseBridgeBrowserConfig(await cookieMutation(bridgeBrowserPath(bridgeId), 'PUT', { browser_binary: browserBinary, sealed_op }));
  if (!config.ok) throw new ApiError(config.error || 'The bridge did not accept this path.', BRIDGE_BROWSER_REJECTED_STATUS);
  return config;
}
