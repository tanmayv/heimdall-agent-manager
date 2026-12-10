// Settings > Integrations: connect GitHub for delivery (src/contracts/forge_wire.odin).
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_github_connection_test.ts

import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { JSDOM } from 'jsdom';
import React, { act } from 'react';
import { createRoot } from 'react-dom/client';

const { GitHubConnection } = await import('../src/ui/components/settings/GitHubConnection.tsx');
const { gitHubConnectResult } = await import('../src/ui/api/endpoints/forge.ts');

const flush = () => new Promise((resolve) => setTimeout(resolve, 0));

async function harness(hash: string, status: unknown) {
  const dom = new JSDOM('<div id="root"></div>', { url: `https://hub.example.test/${hash}`, pretendToBeVisual: true });
  const saved = new Map<string, PropertyDescriptor | undefined>();
  for (const [key, value] of Object.entries({ window: dom.window, document: dom.window.document,
    HTMLElement: dom.window.HTMLElement, Node: dom.window.Node, Event: dom.window.Event, IS_REACT_ACT_ENVIRONMENT: true })) {
    saved.set(key, Object.getOwnPropertyDescriptor(globalThis, key));
    Object.defineProperty(globalThis, key, { value, writable: true, configurable: true });
  }
  const requests: Array<{ method: string; path: string; body: any }> = [];
  const assigned: string[] = [];
  const previousFetch = globalThis.fetch;
  globalThis.fetch = (async (input: any, init: any = {}) => {
    const path = new URL(String(input), 'https://hub.example.test').pathname;
    const method = init.method || 'GET';
    requests.push({ method, path, body: init.body ? JSON.parse(init.body) : undefined });
    if (path === '/api/v1/forge/github' && method === 'GET') return new Response(JSON.stringify({ data: status }), { status: 200 });
    if (path === '/api/v1/forge/github/connect') return new Response(JSON.stringify({ data: { url: 'https://github.com/login/oauth/authorize?client_id=x&state=s' } }), { status: 200 });
    if (path.startsWith('/api/v1/forge/github/installations/')) return new Response(JSON.stringify({ data: { unlinked: true } }), { status: 200 });
    return new Response('not found', { status: 404 });
  }) as typeof fetch;
  const root = createRoot(dom.window.document.getElementById('root')!);
  await act(async () => root.render(React.createElement(GitHubConnection, { navigate: (u: string) => { assigned.push(u); } })));
  for (let i = 0; i < 5; i += 1) await act(async () => { await flush(); });
  const query = (id: string) => dom.window.document.querySelector(`[data-debug-id="${id}"]`) as HTMLElement | null;
  async function restore() {
    await act(async () => root.unmount());
    globalThis.fetch = previousFetch;
    dom.window.close();
    for (const [key, descriptor] of saved) {
      if (descriptor) Object.defineProperty(globalThis, key, descriptor);
      else delete (globalThis as any)[key];
    }
  }
  return { dom, requests, assigned, query, restore };
}

test('the callback outcome is read from the settings route', () => {
  assert.equal(gitHubConnectResult('#/settings/integrations?github=connected'), 'connected');
  assert.equal(gitHubConnectResult('#/settings/integrations?github=bogus'), null);
  assert.equal(gitHubConnectResult('#/settings/integrations'), null);
});

test('connect sends the browser to GitHub and lists linked installations', async () => {
  const h = await harness('#/settings/integrations?github=connected', {
    configured: true, app_slug: 'ninjy',
    installations: [{ installation_id: 42, account_login: 'acme', account_type: 'Organization', repository_selection: 'selected',
      manage_url: 'https://github.com/organizations/acme/settings/installations/42' }],
  });
  try {
    assert.match(h.query('settings-github-result')?.textContent ?? '', /GitHub connected/);
    assert.match(h.query('settings-github-installation-42')?.textContent ?? '', /acme.*Organization.*selected repositories/s);
    assert.ok(h.query('settings-github-manage-42'), 'a link to choose repositories on GitHub');
    await act(async () => { h.query('settings-github-connect')!.click(); });
    for (let i = 0; i < 5; i += 1) await act(async () => { await flush(); });
    const connect = h.requests.find(r => r.path === '/api/v1/forge/github/connect');
    assert.deepEqual(connect?.body, { mode: 'authorize' });
    assert.deepEqual(h.assigned, ['https://github.com/login/oauth/authorize?client_id=x&state=s']);
    await act(async () => { h.query('settings-github-disconnect-42')!.click(); });
    for (let i = 0; i < 5; i += 1) await act(async () => { await flush(); });
    assert.ok(h.requests.some(r => r.method === 'DELETE' && r.path === '/api/v1/forge/github/installations/42'));
  } finally { await h.restore(); }
});

test('an unconfigured hub explains the operator step instead of a connect button', async () => {
  const h = await harness('#/settings/integrations', { configured: false, app_slug: '', installations: [] });
  try {
    assert.ok(h.query('settings-github-unconfigured'));
    assert.equal(h.query('settings-github-connect'), null);
  } finally { await h.restore(); }
});
