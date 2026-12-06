import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { JSDOM } from 'jsdom';
import { authenticatedStreamUrl } from '../src/ui/api/userStreamUrl.ts';

test('streams resolve to the API cookie origin with no ticket', async () => {
  const previousWindow = (globalThis as any).window, previousDocument = (globalThis as any).document;
  const previousFetch = globalThis.fetch;
  const dom = new JSDOM('', { url: 'https://hub.test/' });
  Object.assign(globalThis, { window: dom.window, document: dom.window.document });
  let fetches = 0;
  globalThis.fetch = async () => { fetches += 1; return new Response('{}'); };
  try {
    const controller = new AbortController();
    assert.equal(await authenticatedStreamUrl('/api/v1/tool-activity/stream'),
      'wss://hub.test/api/v1/tool-activity/stream');
    assert.equal(await authenticatedStreamUrl('/api/v1/tool-activity/stream', controller.signal),
      'wss://hub.test/api/v1/tool-activity/stream');
    assert.equal(fetches, 0, 'cookie-authenticated streams mint no ticket');
  } finally {
    Object.assign(globalThis, { window: previousWindow, document: previousDocument });
    globalThis.fetch = previousFetch; dom.window.close();
  }
});

test('live voice sockets use the session cookie and expected_user, never a ws-ticket', async () => {
  const { voiceSessionStreamUrl } = await import('../src/ui/api/userStreamUrl.ts');
  const { setExpectedUserId } = await import('../src/ui/utils/expectedUser.ts');
  const previousWindow = (globalThis as any).window, previousDocument = (globalThis as any).document;
  const previousFetch = globalThis.fetch;
  const dom = new JSDOM('', { url: 'https://hub.test/' });
  Object.assign(globalThis, { window: dom.window, document: dom.window.document });
  let fetches = 0;
  globalThis.fetch = async () => { fetches += 1; return new Response('{}'); };
  try {
    setExpectedUserId('usr_alice');
    const url = new URL(await voiceSessionStreamUrl('vc_18eea004995a35d0', { deviceId: 'tab', epoch: 3, opus: true, debug: true }));
    assert.equal(url.origin + url.pathname, 'wss://hub.test/api/v1/voice/sessions/vc_18eea004995a35d0');
    assert.equal(url.searchParams.get('expected_user'), 'usr_alice');
    assert.equal(url.searchParams.get('device_id'), 'tab');
    assert.equal(url.searchParams.get('epoch'), '3');
    assert.equal(url.searchParams.get('ogg_opus'), '1');
    assert.equal(url.searchParams.get('debug_report'), '1');
    assert.equal(url.searchParams.has('ticket'), false, 'no single-use ticket can expire in a browser reconnect delay');
    const plain = new URL(await voiceSessionStreamUrl('a/b', { deviceId: 'tab', epoch: 1 }));
    assert.equal(plain.pathname, '/api/v1/voice/sessions/a%2Fb');
    assert.equal(plain.searchParams.has('ogg_opus'), false);
    assert.equal(plain.searchParams.has('debug_report'), false);
    assert.equal(fetches, 0, 'voice sockets mint no ticket');
    // Every user stream authenticates through user_ws_authenticate_with, so every
    // stream URL carries expected_user (no per-path allowlist to forget).
    for (const path of ['/api/v1/user-ws', '/api/v1/tool-activity/stream', '/api/v1/agent-instances/inst_1/stream',
      '/api/v1/shells/sh_1/stream', '/api/v1/lsp/lspui-1/stream', '/api/v1/browser/sessions/bs_1/view']) {
      const url = new URL(await authenticatedStreamUrl(path));
      assert.equal(url.pathname, path);
      assert.equal(url.searchParams.get('expected_user'), 'usr_alice', path);
      assert.equal(url.searchParams.has('ticket'), false, path);
    }
  } finally {
    setExpectedUserId('');
    Object.assign(globalThis, { window: previousWindow, document: previousDocument });
    globalThis.fetch = previousFetch; dom.window.close();
  }
});
