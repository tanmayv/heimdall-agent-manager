// Real posthog-js (1.444) under jsdom with the app's init options: after opt-in it makes no
// /flags or remote-config request, and its events carry no campaign, click-id, referrer or
// $initial_* properties (docs/telemetry.md "What is sent"). Network is stubbed; nothing leaves.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_analytics_posthog_test.ts

import { after, test } from 'node:test';
import assert from 'node:assert/strict';
import { gunzipSync } from 'node:zlib';
import { JSDOM } from 'jsdom';

import type { AnalyticsClient } from '../src/ui/analytics/analytics.ts';

// A landing URL and referrer full of what posthog-js would record by default.
const dom = new JSDOM('<!doctype html><body></body>', {
  url: 'https://web.ninjy.ai/?utm_source=news&utm_campaign=launch&gclid=g1&fbclid=f1&msclkid=m1#/device/add?code=SECRET',
  referrer: 'https://www.google.com/search?q=ninjy',
});
after(() => dom.window.close());

// posthog-js arms long timers (a 30-minute session idle timeout, retry polling). Unref every
// timer so they cannot keep this test process alive; flush() below keeps its own ref'd one.
const refSetTimeout = globalThis.setTimeout;
for (const name of ['setTimeout', 'setInterval'] as const) {
  const original = globalThis[name] as (...args: unknown[]) => { unref?: () => void };
  (globalThis as Record<string, unknown>)[name] = (...args: unknown[]) => {
    const timer = original(...args);
    timer?.unref?.();
    return timer;
  };
}

interface SentRequest { url: string; body: unknown }
const requests: SentRequest[] = [];

class RecordingXHR {
  url = '';
  status = 200;
  responseText = '{}';
  readyState = 4;
  withCredentials = false;
  onreadystatechange: (() => void) | null = null;
  open(_method: string, url: string) { this.url = url; }
  setRequestHeader() {}
  send(body: unknown) {
    requests.push({ url: this.url, body });
    queueMicrotask(() => this.onreadystatechange?.());
  }
}

async function recordingFetch(url: unknown, init?: { body?: unknown }): Promise<Response> {
  requests.push({ url: String(url), body: init?.body });
  return new Response('{}', { status: 200 });
}

// posthog-js reads its globals when the module loads, so install them before importing it.
const win = dom.window as unknown as Record<string, unknown>;
win.fetch = recordingFetch;
win.XMLHttpRequest = RecordingXHR;
for (const name of ['window', 'document', 'navigator', 'location', 'localStorage', 'sessionStorage', 'XMLHttpRequest', 'fetch']) {
  Object.defineProperty(globalThis, name, { value: win[name], configurable: true, writable: true });
}

const { Analytics } = await import('../src/ui/analytics/analytics.ts');
const imported = (await import('posthog-js')).default as unknown as { default?: unknown };
const posthog = (imported.default ?? imported) as AnalyticsClient & Record<string, any>;

const flush = () => new Promise((resolve) => refSetTimeout(resolve, 200));

/** A request body as text: posthog-js posts JSON, gzipped when it compresses. */
function bodyText(body: unknown): string {
  if (typeof body === 'string') return body;
  const bytes = body instanceof ArrayBuffer ? Buffer.from(body)
    : ArrayBuffer.isView(body) ? Buffer.from(body.buffer, body.byteOffset, body.byteLength) : null;
  assert.ok(bytes, `unexpected request body ${Object.prototype.toString.call(body)}`);
  return (bytes[0] === 0x1f && bytes[1] === 0x8b ? gunzipSync(bytes) : bytes).toString('utf8');
}

/** Events posted to the capture endpoint. */
function sentEvents(): Array<Record<string, any>> {
  return requests
    .filter((r) => new URL(r.url).pathname === '/e/')
    .flatMap((r) => {
      const payload = JSON.parse(bodyText(r.body)) as { batch?: Array<Record<string, any>> } | Record<string, any>;
      return Array.isArray(payload.batch) ? payload.batch : [payload];
    });
}

test('after opt-in: no flags or remote config request, and no campaign, click-id or referrer properties', async () => {
  const analytics = new Analytics();
  const enabled = analytics.init({
    env: { VITE_POSTHOG_KEY: 'phc_test', VITE_POSTHOG_HOST: 'https://ph.test', VITE_APP_VERSION: '1.2.3' },
    platform: 'web',
    // The app's own options, plus unbatched sends so each capture is one request to inspect.
    loadClient: async () => ({
      init: (key, config) => posthog.init(key, { ...config, request_batching: false }),
      register: (props) => posthog.register(props),
      capture: (event, props, options) => posthog.capture(event, props, options),
      identify: (id) => posthog.identify(id),
      reset: () => posthog.reset(),
      opt_in_capturing: (options) => posthog.opt_in_capturing(options),
      opt_out_capturing: () => posthog.opt_out_capturing(),
    }),
    localStorage: null,
    sessionStorage: null,
  });
  assert.equal(enabled, true);
  analytics.identify('usr_1');
  await flush();

  const paths = requests.map((r) => new URL(r.url).pathname);
  assert.ok(paths.length > 0, 'posthog-js sent something');
  assert.deepEqual([...new Set(paths)], ['/e/'], `only capture requests, got ${paths.join(', ')}`);
  assert.ok(!paths.some((p) => p.startsWith('/flags') || p.startsWith('/decide') || p.endsWith('/config')));

  const events = sentEvents();
  assert.deepEqual(events.map((e) => e.event), ['app_opened', '$identify', 'app_login']);
  const forbidden = /^(\$initial_|\$session_entry_(utm_|referr|gclid|fbclid|msclkid|search_engine)|utm_|\$?(gclid|fbclid|msclkid|referrer|referring_domain|search_engine)$|ph_keyword$)/;
  for (const event of events) {
    for (const bag of [event.properties, event.$set, event.$set_once]) {
      const leaked = Object.keys(bag ?? {}).filter((name) => forbidden.test(name));
      assert.deepEqual(leaked, [], `${event.event} carries ${leaked.join(', ')}`);
    }
    // The landing query and hash never leave either, in any property value.
    assert.doesNotMatch(JSON.stringify(event), /SECRET|utm_source=|gclid=|google\.com/);
  }
  assert.equal(events[0].properties.$current_url, 'https://web.ninjy.ai/');
  assert.equal(events[0].properties.platform, 'web');
  assert.equal(events[2].properties.distinct_id, 'usr_1');
});
