// REQ-TEL: Settings → Telemetry (product analytics + bridge telemetry, both off by default) and
// the PostHog opt-in gate (docs/analytics.md "Opt-in").
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_telemetry_settings_test.ts

import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { JSDOM } from 'jsdom';
import React, { act } from 'react';
import { createRoot } from 'react-dom/client';
import { Provider } from 'react-redux';
import { configureStore } from '@reduxjs/toolkit';

import { Analytics, posthogInitOptions, resolveAnalyticsConfig, type AnalyticsClient } from '../src/ui/analytics/analytics.ts';
import {
  installConsentKey,
  PRODUCT_ANALYTICS_FLAG_KEY,
  analyticsConsented,
  clearPosthogStorage,
  readInstallConsent,
  userAnalyticsFlag,
  writeInstallConsent,
} from '../src/ui/analytics/consent.ts';

// Dynamic imports run after the harness registers its Vite-style module resolver.
const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
const { AuthUserProvider } = await import('../src/ui/components/auth/AuthUserContext.tsx');
const { default: TelemetryPanel } = await import('../src/ui/components/settings/TelemetryPanel.tsx');
const { SETTINGS_CATEGORIES } = await import('../src/ui/components/settings/SettingsModal.tsx');
const { applyAnalyticsConsent, useAnalyticsConsent } = await import('../src/ui/analytics/useAnalyticsConsent.ts');
const { ELECTRON_RUNTIME_CONFIG_URL } = await import('../src/ui/analytics/runtimeConfig.ts');
const { isAccountNeutralRoute } = await import('../src/ui/utils/clientPersistence.ts');

type Call = [string, ...unknown[]];

function memoryStorage() {
  const map = new Map<string, string>();
  return {
    getItem: (k: string) => map.get(k) ?? null,
    setItem: (k: string, v: string) => { map.set(k, v); },
    removeItem: (k: string) => { map.delete(k); },
    key: (i: number) => Array.from(map.keys())[i] ?? null,
    get length() { return map.size; },
    map,
  };
}

function fakeClient(calls: Call[]): AnalyticsClient {
  return {
    init: (key, config) => { calls.push(['init', key, config]); },
    register: (props) => { calls.push(['register', props]); },
    capture: (event, props) => { calls.push(['capture', event, props]); },
    identify: (id) => { calls.push(['identify', id]); },
    reset: () => { calls.push(['reset']); },
    opt_out_capturing: () => { calls.push(['opt_out_capturing']); },
    opt_in_capturing: (options) => { calls.push(['opt_in_capturing', options]); },
  };
}

const flush = () => new Promise((resolve) => setTimeout(resolve, 0));

/** JSDOM globals + a fetch stub; returns helpers and a restore function. */
function domHarness(route: (method: string, path: string, body: any) => Response | null) {
  const dom = new JSDOM('<div id="root"></div>', { url: 'https://hub.example.test/', pretendToBeVisual: true });
  const saved = new Map<string, PropertyDescriptor | undefined>();
  for (const [key, value] of Object.entries({ window: dom.window, document: dom.window.document,
    HTMLElement: dom.window.HTMLElement, Node: dom.window.Node, Event: dom.window.Event, IS_REACT_ACT_ENVIRONMENT: true })) {
    saved.set(key, Object.getOwnPropertyDescriptor(globalThis, key));
    Object.defineProperty(globalThis, key, { value, writable: true, configurable: true });
  }
  const requests: Array<{ method: string; url: string; body: any }> = [];
  const previousFetch = globalThis.fetch;
  globalThis.fetch = (async (input: any, init: any = {}) => {
    const url = String(input);
    const method = init.method || 'GET';
    const body = init.body ? JSON.parse(init.body) : undefined;
    requests.push({ method, url, body });
    const path = new URL(url, 'https://hub.example.test').pathname;
    const answer = route(method, path, body);
    if (answer) return answer;
    return new Response('not found', { status: 404 });
  }) as typeof fetch;
  const store = configureStore({ reducer: { [heimdallApi.reducerPath]: heimdallApi.reducer },
    middleware: (defaults) => defaults().concat(heimdallApi.middleware), enhancers: (defaults) => defaults({ autoBatch: false }) });
  const root = createRoot(dom.window.document.getElementById('root')!);
  const query = (id: string) => dom.window.document.querySelector(`[data-debug-id="${id}"]`) as HTMLElement | null;
  const render = (child: React.ReactElement) => act(async () => root.render(
    React.createElement(Provider, { store, children: React.createElement(AuthUserProvider, { value: { user_id: 'usr_1' } as any, children: child }) }),
  ));
  async function restore() {
    await act(async () => root.unmount());
    store.dispatch(heimdallApi.util.resetApiState());
    globalThis.fetch = previousFetch;
    dom.window.close();
    for (const [key, descriptor] of saved) {
      if (descriptor) Object.defineProperty(globalThis, key, descriptor);
      else delete (globalThis as any)[key];
    }
  }
  return { dom, store, requests, query, render, restore };
}

const settle = async () => { for (let i = 0; i < 5; i += 1) await act(async () => { await flush(); }); };

test('Settings lists a Telemetry category and its route survives an account switch', () => {
  const telemetry = SETTINGS_CATEGORIES.find((category) => category.id === 'telemetry');
  assert.ok(telemetry, 'Settings must list Telemetry');
  assert.equal(telemetry.label, 'Telemetry');
  assert.equal(isAccountNeutralRoute('#/settings/telemetry'), true);
});

test('no telemetry control remains on the Account or bridge pages, nor the per-bridge API', () => {
  const read = (path: string) => fs.readFileSync(new URL(`../${path}`, import.meta.url), 'utf8');
  assert.doesNotMatch(read('src/ui/components/settings/AccountPanel.tsx'), /Telemetry/);
  assert.doesNotMatch(read('src/ui/components/settings/BridgesPanel.tsx'), /elemetry/);
  assert.doesNotMatch(read('src/ui/api/endpoints/bridgeSupport.ts'), /updateBridgeTelemetry|body\.telemetry_enabled/);
  assert.equal(fs.existsSync(new URL('../src/ui/components/settings/TelemetrySettings.tsx', import.meta.url)), false);
  assert.doesNotMatch(read('src/ui/main.tsx'), /analytics\.start\(/, 'PostHog must not start at boot');
});

test('consent: off until a signed-in user opts in; desktop also needs the install flag', () => {
  assert.equal(userAnalyticsFlag(undefined), false, 'not loaded = off');
  assert.equal(userAnalyticsFlag([]), false, 'absent = off');
  assert.equal(userAnalyticsFlag([{ key: PRODUCT_ANALYTICS_FLAG_KEY, enabled: false }]), false);
  assert.equal(userAnalyticsFlag([{ key: PRODUCT_ANALYTICS_FLAG_KEY, enabled: true }]), true);
  assert.equal(userAnalyticsFlag([{ key: PRODUCT_ANALYTICS_FLAG_KEY, enabled: true }, { key: PRODUCT_ANALYTICS_FLAG_KEY, enabled: true }]), false, 'duplicates fail closed');
  assert.equal(userAnalyticsFlag([{ key: PRODUCT_ANALYTICS_FLAG_KEY, enabled: 'true' as any }]), false);

  assert.equal(analyticsConsented({ userId: '', userFlag: true, platform: 'web', installFlag: true }), false, 'no user = off');
  assert.equal(analyticsConsented({ userId: 'u', userFlag: false, platform: 'web', installFlag: true }), false);
  assert.equal(analyticsConsented({ userId: 'u', userFlag: true, platform: 'web', installFlag: false }), true);
  assert.equal(analyticsConsented({ userId: 'u', userFlag: true, platform: 'electron', installFlag: false }), false, 'desktop needs this install');
  assert.equal(analyticsConsented({ userId: 'u', userFlag: false, platform: 'electron', installFlag: true }), false, 'desktop needs the user too');
  assert.equal(analyticsConsented({ userId: 'u', userFlag: true, platform: 'electron', installFlag: true }), true);

  const storage = memoryStorage();
  assert.equal(readInstallConsent(storage, 'usr_x'), false, 'fresh install = off');
  writeInstallConsent(storage, 'usr_x', true);
  assert.equal(storage.getItem(installConsentKey('usr_x')), '1');
  assert.equal(readInstallConsent(storage, 'usr_x'), true);
  assert.equal(readInstallConsent(storage, 'usr_y'), false, 'the install flag is per user');
  assert.equal(readInstallConsent(storage, ''), false);
  writeInstallConsent(storage, 'usr_x', false);
  assert.equal(storage.map.has(installConsentKey('usr_x')), false);
});

test('without consent the gate never starts analytics; with consent it starts and identifies', async () => {
  const analytics = new Analytics();
  let starts = 0;
  const start = async () => { starts += 1; return true; };
  assert.equal(await applyAnalyticsConsent(false, 'usr_1', analytics, start), false);
  assert.equal(starts, 0);

  const calls: Call[] = [];
  const on = await applyAnalyticsConsent(true, 'usr_1', analytics, async (target) => target.init({
    env: { VITE_POSTHOG_KEY: 'phc_test' }, platform: 'web', loadClient: async () => fakeClient(calls),
    localStorage: memoryStorage(), sessionStorage: memoryStorage(),
  }));
  await flush();
  assert.equal(on, true);
  assert.deepEqual(calls.filter((c) => c[0] === 'identify'), [['identify', 'usr_1']]);
});

test('signed in with analytics off: no config fetch, no ingest request, no PostHog storage', async () => {
  const h = domHarness((method, path) => {
    if (method === 'GET' && path === '/api/v1/me/experiments') return Response.json({ data: { experiments: [] } });
    return null;
  });
  try {
    h.dom.window.localStorage.setItem('ph_phc_old_posthog', '{"distinct_id":"legacy"}');
    h.dom.window.document.cookie = 'ph_phc_old_posthog=legacy; path=/';
    function Gate() { useAnalyticsConsent('usr_1', 'web'); return null; }
    await h.render(React.createElement(Gate));
    await settle();
    assert.deepEqual(h.requests.map((r) => new URL(r.url, 'https://hub.example.test').pathname), ['/api/v1/me/experiments']);
    assert.equal(h.requests.some((r) => /posthog|\/ingest/.test(r.url)), false);
    const keys = Object.keys(h.dom.window.localStorage).concat(Object.keys(h.dom.window.sessionStorage));
    assert.deepEqual(keys.filter((k) => /ph_|posthog/.test(k)), [], 'legacy PostHog ids are cleared too');
    assert.doesNotMatch(h.dom.window.document.cookie, /ph_/);
  } finally {
    await h.restore();
  }
});

test('signed in with analytics on (web): the gate reads posthog-config.json', async () => {
  const h = domHarness((method, path) => {
    if (method === 'GET' && path === '/api/v1/me/experiments') return Response.json({ data: { experiments: [{ key: PRODUCT_ANALYTICS_FLAG_KEY, enabled: true }] } });
    return null; // posthog-config.json 404: keyless, so posthog-js is never loaded
  });
  try {
    function Gate() { useAnalyticsConsent('usr_1', 'web'); return null; }
    await h.render(React.createElement(Gate));
    await settle();
    assert.ok(h.requests.some((r) => r.url === 'https://hub.example.test/posthog-config.json'), 'consent opens the gate');
    assert.equal(h.requests.some((r) => /\/ingest/.test(r.url)), false);
  } finally {
    await h.restore();
  }
});

test('stop() opts out, resets, clears stored ids and drops later events; a restart opts back in', async () => {
  const calls: Call[] = [];
  const analytics = new Analytics();
  const client = fakeClient(calls);
  const options = { env: { VITE_POSTHOG_KEY: 'phc_test' }, platform: 'web' as const, loadClient: async () => client,
    localStorage: memoryStorage(), sessionStorage: memoryStorage() };
  analytics.init(options);
  analytics.identify('usr_1');
  await flush();
  assert.deepEqual(calls.slice(0, 2).map((c) => c[0]), ['init', 'opt_in_capturing'], 'opted out by default until init opts in');
  assert.equal((calls[0][2] as any).opt_out_capturing_by_default, true);
  const openedBefore = calls.filter((c) => c[0] === 'capture' && c[1] === 'app_opened').length;
  let cleared = 0;
  analytics.stop(() => { cleared += 1; });
  assert.deepEqual(calls.slice(-2).map((c) => c[0]), ['reset', 'opt_out_capturing'], 'reset before opt-out (opt-out wipes persistence)');
  assert.equal(cleared, 1);
  assert.equal(analytics.enabled, false);
  assert.equal(analytics.currentUserId, '');
  const before = calls.length;
  analytics.track('app_opened', {});
  analytics.identify('usr_1');
  await flush();
  assert.equal(calls.length, before, 'nothing is sent after opting out');

  analytics.init(options);
  await flush();
  assert.deepEqual(calls.slice(before).map((c) => c[0]).slice(0, 2), ['opt_in_capturing', 'register'], 'the page singleton is opted back in, not re-initialised');
  assert.deepEqual(calls[before][1], { captureEventName: false }, 'no $opt_in event');
  assert.equal(calls.filter((c) => c[0] === 'capture' && c[1] === 'app_opened').length, openedBefore, 'app_opened stays once per browser session across stop()');
  assert.equal(posthogInitOptions(resolveAnalyticsConfig({ VITE_POSTHOG_KEY: 'k' }, 'web')!).opt_out_persistence_by_default, true);
});

test('stop() while the runtime config loads keeps analytics off', async () => {
  const analytics = new Analytics();
  let release!: (value: { key: string; host: string }) => void;
  let loads = 0;
  const started = analytics.start({ platform: 'web', loadConfig: () => new Promise((resolve) => { release = resolve; }),
    loadClient: async () => { loads += 1; return fakeClient([]); }, localStorage: memoryStorage(), sessionStorage: memoryStorage() });
  analytics.stop();
  release({ key: 'phc_late', host: '' });
  assert.equal(await started, false);
  await flush();
  assert.equal(analytics.enabled, false);
  assert.equal(loads, 0, 'posthog-js is not loaded after an opt-out');
});

test('clearPosthogStorage removes PostHog keys and cookies only', () => {
  const local = memoryStorage();
  const session = memoryStorage();
  local.setItem('ph_phc_x_posthog', 'id');
  local.setItem('__ph_opt_in_out_phc_x', '0');
  local.setItem('heimdall:theme', 'dark');
  local.setItem(installConsentKey('usr_1'), '1');
  session.setItem('ph_phc_x_window_id', 'w');
  const cookies: string[] = [];
  const doc = { get cookie() { return 'ph_phc_x_posthog=abc; other=1'; }, set cookie(value: string) { cookies.push(value); } };
  clearPosthogStorage({ localStorage: local, sessionStorage: session, document: doc, hostname: 'web.ninjy.ai' });
  assert.deepEqual(Array.from(local.map.keys()).sort(), ['heimdall:theme', installConsentKey('usr_1')].sort());
  assert.equal(session.map.size, 0);
  assert.ok(cookies.length >= 1 && cookies.every((c) => c.startsWith('ph_phc_x_posthog=; expires=Thu, 01 Jan 1970')));
  assert.ok(cookies.some((c) => c.endsWith('domain=.ninjy.ai')));
});

test('Telemetry page: exactly two switches, both off on a fresh profile, each saving its own setting', async () => {
  const puts: Array<{ path: string; body: any }> = [];
  let analyticsOn = false;
  let bridgesOn = false;
  const h = domHarness((method, path, body) => {
    if (method === 'GET' && path === '/api/v1/me/experiments') return Response.json({ data: { experiments: analyticsOn ? [{ key: PRODUCT_ANALYTICS_FLAG_KEY, enabled: true }] : [] } });
    if (method === 'GET' && path === '/api/v1/me/telemetry-default') return Response.json({ data: { enabled: bridgesOn } });
    if (method === 'PUT' && path === `/api/v1/me/experiments/${PRODUCT_ANALYTICS_FLAG_KEY}`) {
      puts.push({ path, body }); analyticsOn = body.enabled;
      return Response.json({ data: { ok: true, experiment: { key: PRODUCT_ANALYTICS_FLAG_KEY, enabled: body.enabled } } });
    }
    if (method === 'PUT' && path === '/api/v1/me/telemetry-default') {
      puts.push({ path, body }); bridgesOn = body.enabled;
      return Response.json({ data: { enabled: body.enabled } });
    }
    return null;
  });
  try {
    await h.render(React.createElement(TelemetryPanel));
    await settle();
    const switches = Array.from(h.dom.window.document.querySelectorAll('[role="switch"]')) as HTMLButtonElement[];
    assert.equal(switches.length, 2);
    const analyticsSwitch = h.query('settings-telemetry-analytics-toggle') as HTMLButtonElement;
    const bridgesSwitch = h.query('settings-telemetry-bridges-toggle') as HTMLButtonElement;
    assert.equal(analyticsSwitch.getAttribute('aria-checked'), 'false');
    assert.equal(bridgesSwitch.getAttribute('aria-checked'), 'false');
    assert.match(h.query('settings-telemetry-analytics')!.textContent || '', /PostHog/);
    assert.match(h.query('settings-telemetry-bridges')!.textContent || '', /bridges/);

    await act(async () => analyticsSwitch.click());
    await settle();
    assert.deepEqual(puts[0], { path: `/api/v1/me/experiments/${PRODUCT_ANALYTICS_FLAG_KEY}`, body: { enabled: true } });
    assert.equal(h.query('settings-telemetry-analytics-toggle')!.getAttribute('aria-checked'), 'true');

    await act(async () => (h.query('settings-telemetry-bridges-toggle') as HTMLButtonElement).click());
    await settle();
    assert.deepEqual(puts[1], { path: '/api/v1/me/telemetry-default', body: { enabled: true, confirm_delete: false } });
    assert.equal(h.query('settings-telemetry-bridges-toggle')!.getAttribute('aria-checked'), 'true');

    // Off asks (inline) before deleting stored bridge metrics; Cancel keeps it on.
    await act(async () => (h.query('settings-telemetry-bridges-toggle') as HTMLButtonElement).click());
    await settle();
    assert.equal(puts.length, 2, 'nothing is saved before the confirmation');
    assert.match(h.query('settings-telemetry-bridges-confirm')!.textContent || '', /metrics stored for all your bridges are deleted/);
    // Focus moves to the confirmation (the switch stays enabled, so it is never dropped to <body>)…
    const toggle = h.query('settings-telemetry-bridges-toggle') as HTMLButtonElement;
    assert.equal(toggle.disabled, false);
    assert.equal(toggle.ownerDocument.activeElement, h.query('settings-telemetry-bridges-cancel-btn'));
    await act(async () => (h.query('settings-telemetry-bridges-cancel-btn') as HTMLButtonElement).click());
    assert.equal(h.query('settings-telemetry-bridges-confirm'), null);
    // …and back to the switch on Cancel.
    assert.equal(toggle.ownerDocument.activeElement, h.query('settings-telemetry-bridges-toggle'));
    assert.equal(puts.length, 2);
    await act(async () => (h.query('settings-telemetry-bridges-toggle') as HTMLButtonElement).click());
    await act(async () => (h.query('settings-telemetry-bridges-confirm-btn') as HTMLButtonElement).click());
    await settle();
    assert.deepEqual(puts[2], { path: '/api/v1/me/telemetry-default', body: { enabled: false, confirm_delete: true } });
  } finally {
    await h.restore();
  }
});

/** Experiments stub whose answer the test can change; returns the harness and a setter. */
function electronHarness(initial: boolean) {
  let on = initial;
  const h = domHarness((method, path) => {
    if (method === 'GET' && path === '/api/v1/me/experiments') return Response.json({ data: { experiments: on ? [{ key: PRODUCT_ANALYTICS_FLAG_KEY, enabled: true }] : [] } });
    return null;
  });
  const electronConfigRequested = () => h.requests.some((r) => r.url === ELECTRON_RUNTIME_CONFIG_URL);
  return { h, set: (next: boolean) => { on = next; }, electronConfigRequested };
}

function ElectronGate({ userId }: { userId: string }) { useAnalyticsConsent(userId, 'electron'); return null; }

test('desktop: the user flag alone never reaches web.ninjy.ai; both flags do', async () => {
  const { h, electronConfigRequested } = electronHarness(true);
  try {
    await h.render(React.createElement(ElectronGate, { userId: 'usr_1' }));
    await settle();
    assert.equal(electronConfigRequested(), false, 'install flag off: no request to the Electron runtime config');
    h.dom.window.localStorage.setItem(installConsentKey('usr_1'), '1');
    await act(async () => { h.dom.window.dispatchEvent(new h.dom.window.Event('ninjy-analytics:install-consent')); });
    await settle();
    assert.equal(electronConfigRequested(), true, 'user and install opted in: the config is read');
  } finally {
    await h.restore();
  }
});

test('desktop scenario A: off on the web clears this install, so on again on the web does not resume it', async () => {
  const { h, set, electronConfigRequested } = electronHarness(false);
  try {
    h.dom.window.localStorage.setItem(installConsentKey('usr_1'), '1'); // opted in on this install earlier
    await h.render(React.createElement(ElectronGate, { userId: 'usr_1' }));
    await settle();
    assert.equal(h.dom.window.localStorage.getItem(installConsentKey('usr_1')), null, 'Hub flag off clears the install flag');
    set(true); // user switches it on again on the web
    const before = h.requests.filter((r) => r.url.endsWith('/api/v1/me/experiments')).length;
    await act(async () => { h.store.dispatch(heimdallApi.util.invalidateTags([{ type: 'Experiments', id: 'ALL' }] as any)); });
    await settle();
    assert.ok(h.requests.filter((r) => r.url.endsWith('/api/v1/me/experiments')).length > before, 'the gate saw the new answer');
    assert.equal(electronConfigRequested(), false, 'the desktop install stays silent until opted in on it');
  } finally {
    await h.restore();
  }
});

test('desktop scenario B: another user of this install who opted in only on the web sends nothing', async () => {
  const { h, electronConfigRequested } = electronHarness(true);
  try {
    h.dom.window.localStorage.setItem(installConsentKey('usr_x'), '1'); // X opted in on this install
    await h.render(React.createElement(ElectronGate, { userId: 'usr_y' }));
    await settle();
    assert.equal(electronConfigRequested(), false);
    assert.equal(h.dom.window.localStorage.getItem(installConsentKey('usr_x')), '1', "X's choice is left alone");
  } finally {
    await h.restore();
  }
});

test('desktop page: switching on sets this user\'s install flag (and keeps it after the refetch); off clears it', async () => {
  let on = false;
  const puts: any[] = [];
  const h = domHarness((method, path, body) => {
    if (method === 'GET' && path === '/api/v1/me/experiments') return Response.json({ data: { experiments: on ? [{ key: PRODUCT_ANALYTICS_FLAG_KEY, enabled: true }] : [] } });
    if (method === 'GET' && path === '/api/v1/me/telemetry-default') return Response.json({ data: { enabled: false } });
    if (method === 'PUT' && path === `/api/v1/me/experiments/${PRODUCT_ANALYTICS_FLAG_KEY}`) {
      puts.push(body); on = body.enabled;
      return Response.json({ data: { ok: true } });
    }
    return null;
  });
  try {
    function Page() { useAnalyticsConsent('usr_1', 'electron'); return React.createElement(TelemetryPanel, { platform: 'electron' }); }
    await h.render(React.createElement(Page));
    await settle();
    assert.match(h.query('settings-telemetry-analytics')!.textContent || '', /this install must be switched on too/);
    await act(async () => (h.query('settings-telemetry-analytics-toggle') as HTMLButtonElement).click());
    await settle();
    assert.deepEqual(puts, [{ enabled: true }]);
    assert.equal(h.dom.window.localStorage.getItem(installConsentKey('usr_1')), '1', 'not cleared by the stale cached answer');
    assert.equal(h.query('settings-telemetry-analytics-toggle')!.getAttribute('aria-checked'), 'true');
    assert.ok(h.requests.some((r) => r.url === ELECTRON_RUNTIME_CONFIG_URL));
    await act(async () => (h.query('settings-telemetry-analytics-toggle') as HTMLButtonElement).click());
    await settle();
    assert.deepEqual(puts[1], { enabled: false });
    assert.equal(h.dom.window.localStorage.getItem(installConsentKey('usr_1')), null);
    assert.equal(h.query('settings-telemetry-analytics-toggle')!.getAttribute('aria-checked'), 'false');
  } finally {
    await h.restore();
  }
});
