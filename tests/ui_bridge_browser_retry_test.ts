// REQ-BRR-4: after Restart bridge, Settings › Bridges › Shared browser recovers by
// itself. The bridge row can read online a moment before the bridge answers
// commands, so the hub replies 409 bridge_offline; the section asks again.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_bridge_browser_retry_test.ts

import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { JSDOM } from 'jsdom';
import React, { act } from 'react';
import { createRoot } from 'react-dom/client';

const { default: BridgeBrowserSettings, BROWSER_NOT_READY_RETRIES } = await import('../src/ui/components/settings/BridgeBrowserSettings.tsx');

const reply = (status: number, body: unknown) => new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });
const offline = () => reply(409, { error: { code: 'bridge_offline', message: 'bridge is not connected', class: 'retriable' } });
const ready = () => reply(200, { data: { ok: true, configured_binary: '', resolved_binary: '/usr/bin/chromium', available: true, source: 'auto', problem: '' } });
const oldBridge = () => reply(409, { error: { message: 'bridge does not support browser_config' } });

async function withSection(replies: Array<() => Response>, check: (q: (suffix: string) => Element | null, gets: () => number) => Promise<void>) {
  const dom = new JSDOM('<!doctype html><div id="root"></div>', { url: 'http://localhost/' });
  const g = globalThis as any;
  const prev = { window: g.window, document: g.document, fetch: g.fetch, HTMLElement: g.HTMLElement };
  g.window = dom.window;
  g.document = dom.window.document;
  g.HTMLElement = dom.window.HTMLElement;
  g.IS_REACT_ACT_ENVIRONMENT = true;
  let gets = 0;
  g.fetch = async (input: string) => {
    const url = new URL(String(input), 'http://localhost');
    assert.match(url.pathname, /^\/api\/v1\/bridges\/brg_1\/browser$/);
    gets++;
    return (replies.shift() ?? offline)();
  };
  const root = createRoot(dom.window.document.getElementById('root')!);
  try {
    await act(async () => root.render(React.createElement(BridgeBrowserSettings, { bridgeId: 'brg_1', bridge: { machine_os: 'Linux' }, online: true, retryMs: 5 })));
    for (let i = 0; i < 8; i++) await act(async () => { await new Promise((resolve) => setTimeout(resolve, 20)); });
    await check((suffix) => dom.window.document.querySelector(`[data-debug-id="settings-bridge-browser-brg_1${suffix}"]`), () => gets);
  } finally {
    await act(async () => root.unmount());
    dom.window.close();
    Object.assign(g, prev);
  }
}

test('bridge_offline right after a restart: asked again, then Ready with no error in between', async () => {
  await withSection([offline, offline, ready], async (q, gets) => {
    assert.equal(gets(), 3);
    assert.equal(q('-pill')?.textContent, 'Ready');
    assert.equal(q('-retry'), null);
  });
});

test('still bridge_offline after every retry: Unavailable, with Check again', async () => {
  await withSection([], async (q, gets) => {
    assert.equal(gets(), BROWSER_NOT_READY_RETRIES + 1);
    assert.equal(q('-pill')?.textContent, 'Unavailable');
    assert.match(q('-status')?.textContent || '', /may be offline, or need an update/);
    assert.ok(q('-retry'));
  });
});

test('an older bridge (409 that is not bridge_offline) is final at once', async () => {
  await withSection([oldBridge], async (q, gets) => {
    assert.equal(gets(), 1);
    assert.equal(q('-pill')?.textContent, 'Unavailable');
  });
});
