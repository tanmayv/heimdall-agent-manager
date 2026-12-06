// Guardrail: every browser WebSocket authenticates with the Hub session cookie plus
// expected_user (authenticatedStreamUrl). A 30s single-use /api/v1/me/ws-ticket
// expires while Firefox holds the upgrade in its per-host reconnect delay
// (network.websocket.delay-failed-reconnects), and the 401 then feeds that delay:
// the voice-call death spiral of chain_18ee9c8d1598161e. This scan fails if any UI
// source mints a ticket again, or opens a socket outside the known stream modules.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';
import { join, relative, sep } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = fileURLToPath(new URL('..', import.meta.url));
const UI = join(ROOT, 'src', 'ui');

// Each module allowed to open a WebSocket, and the cookie URL builder it must use.
const STREAM_MODULES: Record<string, RegExp> = {
  'src/ui/api/useUserWebSocket.ts': /authenticatedStreamUrl\('\/api\/v1\/user-ws'\)/,
  'src/ui/api/useToolActivityStream.ts': /authenticatedStreamUrl\('\/api\/v1\/tool-activity\/stream'/,
  'src/ui/components/voice/CallProvider.tsx': /voiceSessionStreamUrl\(/,
  'src/ui/components/browser/useBrowserSession.ts': /browserViewUrl\(/,
  'src/ui/lsp/lspClient.ts': /authenticatedStreamUrl\(`\/api\/v1\/lsp\//,
  'src/ui/components/chat/useAgentStream.ts': /authenticatedStreamUrl\(`\/api\/v1\/agent-instances\//,
  'src/ui/components/shells/useShellStream.ts': /authenticatedStreamUrl\(`\/api\/v1\/shells\//,
};

const SOURCE = /\.(?:ts|tsx|js|jsx|mjs|cjs)$/;
const TEST_FILE = /\.test\.(?:ts|tsx|js|jsx|mjs|cjs)$/;
// A ws-ticket inside a string or template literal (comments may still explain why it is gone).
const TICKET_LITERAL = /['"`][^'"`\n]*ws-ticket/;
const SOCKET_OPEN = /new\s+(?:[\w$.]+\.)?WebSocket\s*\(/;

function uiSources(dir: string): string[] {
  return readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
    const path = join(dir, entry.name);
    if (entry.isDirectory()) return entry.name === 'node_modules' ? [] : uiSources(path);
    return SOURCE.test(entry.name) && !TEST_FILE.test(entry.name) ? [path] : [];
  });
}

const rel = (path: string) => relative(ROOT, path).split(sep).join('/');

export function ticketMints(text: string): string[] {
  return text.split('\n').filter((line) => TICKET_LITERAL.test(line)).map((line) => line.trim());
}

export function opensSocket(text: string): boolean {
  return SOCKET_OPEN.test(text);
}

test('the guardrail patterns catch a reintroduced ticket and a raw socket', () => {
  assert.deepEqual(ticketMints("await fetch(apiAbsoluteUrl('/api/v1/me/ws-ticket'), { method: 'POST' });").length, 1);
  assert.deepEqual(ticketMints('const path = `/api/v1/me/ws-ticket`;').length, 1);
  assert.deepEqual(ticketMints('// No 30s ws-ticket: see authenticatedStreamUrl.'), []);
  assert.equal(opensSocket('const s = new WebSocket(url);'), true);
  assert.equal(opensSocket('const s = new window.WebSocket(url);'), true);
  assert.equal(opensSocket('socket.readyState === WebSocket.OPEN'), false);
});

test('no UI source mints a /me/ws-ticket', () => {
  const offenders = uiSources(UI).flatMap((path) => ticketMints(readFileSync(path, 'utf8')).map((line) => `${rel(path)}: ${line}`));
  assert.deepEqual(offenders, [], 'browser WebSockets must use authenticatedStreamUrl (cookie + expected_user), not a 30s ws-ticket');
});

test('only the known stream modules open a WebSocket, each through the cookie URL builder', () => {
  const sources = uiSources(UI);
  const opening = sources.filter((path) => opensSocket(readFileSync(path, 'utf8'))).map(rel).sort();
  assert.deepEqual(opening, Object.keys(STREAM_MODULES).sort(),
    'a new WebSocket client must build its URL with authenticatedStreamUrl and be added to STREAM_MODULES here');
  for (const [path, builder] of Object.entries(STREAM_MODULES)) {
    assert.match(readFileSync(join(ROOT, path), 'utf8'), builder, `${path} builds its socket URL with the cookie URL builder`);
  }
  const browserApi = readFileSync(join(UI, 'components', 'browser', 'browserApi.ts'), 'utf8');
  assert.match(browserApi, /authenticatedStreamUrl\(`\/api\/v1\/browser\/sessions\/\$\{encodeURIComponent\(sessionId\)\}\/view`/);
  const streamUrl = readFileSync(join(UI, 'api', 'userStreamUrl.ts'), 'utf8');
  assert.match(streamUrl, /voiceSessionStreamUrl[\s\S]*authenticatedStreamUrl\(VOICE_SESSION_PREFIX/);
});
