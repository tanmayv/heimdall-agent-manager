import { apiAbsoluteUrl } from './apiBase';
import { getExpectedUserId } from '../utils/expectedUser';

const VOICE_SESSION_PREFIX = '/api/v1/voice/sessions/';

// Streams the Hub authenticates with user_ws_authenticate, which applies
// expected_user_gate to the query (REQ-SWFIX-STALE-1).
function expectsUser(path: string): boolean {
  return path === '/api/v1/user-ws' || (path.startsWith(VOICE_SESSION_PREFIX) && path.length > VOICE_SESSION_PREFIX.length);
}

// Browsers and the packaged Electron app (which loads the Hub UI origin) both
// authenticate stream upgrades with the Hub session cookie.
export async function authenticatedStreamUrl(path: string, _signal?: AbortSignal): Promise<string> {
  if (typeof window === 'undefined') return '';
  // Built from the API base so a preview build's socket follows the same path
  // prefix as its fetches, rather than silently attaching to whatever hub happens
  // to own the origin the preview is framed in.
  const url = new URL(apiAbsoluteUrl(path));
  url.protocol = url.protocol === 'https:' ? 'wss:' : 'ws:';
  // Browsers cannot set headers on an upgrade: REQ-SWFIX-STALE-1 carries the expected user in the query.
  const expected = getExpectedUserId();
  if (expected && expectsUser(path)) url.searchParams.set('expected_user', expected);
  return url.toString();
}

export interface VoiceSessionAttachment {
  deviceId: string;
  epoch: number;
  opus?: boolean;
  debug?: boolean;
}

// The live voice socket rides the session cookie (Origin-checked by the Hub) plus
// expected_user. It deliberately mints no 30s ws-ticket: Firefox can hold a
// WebSocket upgrade in its per-host reconnect delay for longer than that, and the
// expired ticket's 401 then feeds the delay further.
export async function voiceSessionStreamUrl(sessionId: string, attachment: VoiceSessionAttachment): Promise<string> {
  const resolved = await authenticatedStreamUrl(VOICE_SESSION_PREFIX + encodeURIComponent(sessionId));
  if (!resolved) return '';
  const url = new URL(resolved);
  url.searchParams.set('device_id', attachment.deviceId);
  url.searchParams.set('epoch', String(attachment.epoch));
  if (attachment.opus) url.searchParams.set('ogg_opus', '1');
  if (attachment.debug) url.searchParams.set('debug_report', '1');
  return url.toString();
}
