import React, { useState } from 'react';
import { createRoot } from 'react-dom/client';
import { Provider } from 'react-redux';
import { configureStore } from '@reduxjs/toolkit';
import { heimdallApi } from '../../../src/ui/api/heimdallApi';
import vault from '../../../src/ui/store/vaultSlice';
import deviceVault, { deviceVaultStatusChanged } from '../../../src/ui/store/deviceVaultSlice';
import { RecoveryKeySection } from '../../../src/ui/components/settings/RecoveryKeySection';
import { AccountFingerprintSection, DevicesList } from '../../../src/ui/components/settings/DevicesPanel';
import { VaultNotices } from '../../../src/ui/components/devices/VaultNotices';
import { FIRST_DEVICE_LABEL } from '../../../src/ui/utils/devicesPanelModel';
import HomePage, { HomeDashboard } from '../../../src/ui/components/home/HomePage';
import { AuthUserProvider } from '../../../src/ui/components/auth/AuthUserContext';
import ActivityWidget from '../../../src/ui/components/home/ActivityWidget';
import TaskChainsWidget from '../../../src/ui/components/home/TaskChainsWidget';
import UptimeWidget from '../../../src/ui/components/home/UptimeWidget';
import FleetWidget from '../../../src/ui/components/home/FleetWidget';
import RecallWidget from '../../../src/ui/components/home/RecallWidget';
import TokenUsageWidget from '../../../src/ui/components/home/TokenUsageWidget';
import { HomeSelect } from '../../../src/ui/components/home/HomeSelect';
import SettingsModal from '../../../src/ui/components/settings/SettingsModal';
import NoBridgeOnline from '../../../src/ui/components/chat/launcher/NoBridgeOnline';
import { fleetFixture, mockActivity, MOCK_PROVIDERS, chainsFixture, chainDetailFixture, activityFixture, uptimeFixture, recallFixture, tokenUsageFixture, type RecallFixtureState, type TokenUsageFixtureState } from './homeWidgetFixtures';
import { summarizeActivity, fleetFromWire, type ActivityMetric } from '../../../src/ui/components/home/widgetData';
import { setExpectedUserId } from '../../../src/ui/utils/expectedUser';
import { createLocalHomeLayoutAdapter, HomeLayoutConflict } from '../../../src/ui/components/home/homeLayout';
import '../../../src/ui/styles.css';

const store = configureStore({ reducer: { vault, deviceVault, [heimdallApi.reducerPath]: heimdallApi.reducer }, middleware: (getDefault) => getDefault({ serializableCheck: false }).concat(heimdallApi.middleware) });
const params = new URLSearchParams(location.search);
// Isolated API boundary: screenshots exercise the production Fleet/chain UI without
// contacting a Hub or restarting a live instance.
const fixtureFleet = fleetFromWire(fleetFixture());
const fleetState = params.get('fleet-state') || 'normal';
// /me/widgets/* state for the Activity, Uptime, Recall and Token usage widgets: live | opted-out | empty | waiting | error.
const widgetState = params.get('widget-state') || 'live';
// ?first-run: a brand-new account (no bridges, chains or conversations); the real
// HomePage then shows the Getting-started checklist. ?no-bridge[=offline] renders
// the launcher's full-screen no-bridge state (first-run, or two offline bridges).
const firstRun = params.has('first-run');
const noBridge = params.get('no-bridge');
const OFFLINE_BRIDGES = [
  { bridge_id: 'b_river', label: 'riverwood', machine_os: 'linux', status: 'offline', runtime_connected: false, last_seen_at: new Date(Date.now() - 3 * 3600_000).toISOString() },
  { bridge_id: 'b_dawn', label: 'dawnstar', machine_os: 'darwin', status: 'offline', runtime_connected: false, last_seen_at: new Date(Date.now() - 26 * 3600_000).toISOString() },
];
/** Pinned clock so "Updated ..." reads the same in every capture. */
const RECALL_NOW = Date.UTC(2026, 11, 6, 9, 12);
let fixtureUser = 'home-visual-fixture';
const visualLayout = createLocalHomeLayoutAdapter(localStorage);
setExpectedUserId(fixtureUser);
for (const bridge of fixtureFleet) {
  sessionStorage.removeItem(`heimdall:fleet:home-visual-fixture:${bridge.id}`);
}
if (fleetState === 'applying' || fleetState === 'partial-failure' || fleetState === 'status-error') {
  sessionStorage.setItem('heimdall:fleet:home-visual-fixture:mock-bridge-0', JSON.stringify({ applicationId: 'fixture-application' }));
}
const nativeFetch = window.fetch.bind(window);
if (params.has('real-layout')) (window as any).__homeFixtureNativeFetch = nativeFetch;
const fixtureRequests: { path: string; method: string }[] = [];
(window as any).__fleetFixtureRequests = fixtureRequests;
window.fetch = async (input, init) => {
  const url = new URL(String(input instanceof Request ? input.url : input), location.href);
  if (!url.pathname.startsWith('/api/v1/')) return nativeFetch(input, init);
  const path = url.pathname;
  fixtureRequests.push({ path, method: init?.method || (input instanceof Request ? input.method : 'GET') });
  if (path === '/api/v1/me/home-layout') {
    // Only this route reaches the isolated real Hub in integration mode. Other
    // widgets remain visual fixtures; their data is not persistence evidence.
    if (params.has('real-layout')) return nativeFetch(input, init);
    try {
      const body = init?.body ? JSON.parse(String(init.body)) : undefined;
      const data = body ? await visualLayout.save(fixtureUser, body, body.version) : await visualLayout.load(fixtureUser);
      return new Response(JSON.stringify({ data }), { headers: { 'Content-Type': 'application/json' } });
    } catch (error) {
      if (!(error instanceof HomeLayoutConflict)) throw error;
      return new Response(JSON.stringify({ error: { code: 'conflict', message: error.message } }), { status: 409 });
    }
  }
  const bridge = fixtureFleet.find((b) => path.includes('/' + b.id + '/')) || fixtureFleet[0];
  let data: any;
  if (firstRun && (path === '/api/v1/bridges' || path === '/api/v1/task-chains' || path === '/api/v1/chats')) data = path === '/api/v1/bridges' ? { bridges: [] } : [];
  else if (path === '/api/v1/task-chains') data = [0, 1, 2].flatMap((page) => chainsFixture(page).chains);
  else if (path.startsWith('/api/v1/task-chains/')) {
    const id = decodeURIComponent(path.split('/')[4]);
    const detail = chainDetailFixture(id);
    data = { ...detail, members: detail.members.map((member) => ({ ...member, agent_instance_id: 'fixture-coordinator-' + id })), tasks: detail.tasks.map((task, i) => ({ ...task, task_id: id + '-task-' + i, chain_id: id })) };
  }
  else if (path.startsWith('/api/v1/me/widgets/') && widgetState === 'error') return new Response(JSON.stringify({ error: { message: 'Controlled widget failure' } }), { status: 503 });
  else if (path === '/api/v1/me/widgets/activity') {
    const metric = (url.searchParams.get('metric') || 'tasks_completed') as ActivityMetric;
    const live = activityFixture(metric);
    // Activity is Hub-owned, so a bridge telemetry opt-out does not change it.
    data = widgetState === 'empty' ? { ...live, days: [], summary: { ...(live.kind === 'counter' ? { total: 0 } : { avg: 0 }), best: { date: live.to, value: 0 }, active_days: 0, streak_days: 0 } } : live;
  }
  else if (path === '/api/v1/me/widgets/uptime') data = widgetState === 'empty' ? { tz: 'UTC', window_days: 30, fleet: { connected: 0, total: 0, uptime_pct: 0 }, bridges: [] } : uptimeFixture();
  else if (path === '/api/v1/me/widgets/recall') data = recallFixture((widgetState === 'error' ? 'live' : widgetState) as RecallFixtureState, RECALL_NOW);
  // Token usage has no separate waiting state: telemetry on without usage rows is its quiet fixture.
  else if (path === '/api/v1/me/widgets/token-usage') data = tokenUsageFixture((widgetState === 'waiting' ? 'quiet' : widgetState) as TokenUsageFixtureState, RECALL_NOW);
  else if (path === '/api/v1/bridges') data = fleetFixture().bridges;
  else if (path === '/api/v1/agents') data = [...new Map(fixtureFleet.flatMap((b) => b.availableAgents || []).map((a) => [a.agent_id, { ...a, state: 'active' }])).values()];
  else if (path.endsWith('/provider-status')) data = { providers: [
    ...MOCK_PROVIDERS.map((p) => ({ provider: p.id, profile_id: p.id, display_name: p.label, enabled: true, state: 'present', catalog_state: 'active', models: p.models.map((m) => ({ model_id: m, state: 'active' })) })),
    ...(params.has('sheet-probes') ? [{ provider: 'codex', profile_id: 'second-profile', display_name: 'Second Codex profile with a long account name for narrow screens', enabled: true, state: 'present', catalog_state: 'active', models: Array.from({ length: 40 }, (_, i) => ({ model_id: `profile-model-${i}`, state: 'active' })) }] : []),
  ] };
  else if (path.endsWith('/launch-defaults')) data = { bridge_id: bridge.id, revision: 1, default_runtime: { provider: bridge.provider, provider_profile: bridge.provider, model: bridge.model }, overrides: bridge.overrides.map((o) => ({ agent_id: o.id, runtime: { provider: o.provider, provider_profile: o.provider, model: o.model } })) };
  else if (path.endsWith('/preview')) data = { bridge_id: bridge.id, expected_revision: JSON.parse(String(init?.body)).expected_revision, affected_instances: 3 };
  else if (path.includes('/applications/') && fleetState === 'status-error') return new Response(JSON.stringify({ error: { message: 'Controlled result refresh failure. Your saved settings are retained.' } }), { status: 503 });
  else if (path.includes('/applications/')) data = {
    application_id: 'fixture-application', bridge_id: bridge.id, settings_revision: 1, revision: 1, settings_saved: true, cancelled: false,
    state: fleetState === 'applying' ? 'restarting' : 'partial_failure',
    targets: ['mock-worker', 'mock-reviewer', 'mock-coordinator'].map((id, index) => ({
      agent_id: id, agent_instance_id: 'fixture-' + id, state: fleetState === 'applying' ? 'restarting' : index === 2 ? 'failed' : 'ready',
      error_message: fleetState === 'partial-failure' && index === 2 ? 'Bridge disconnected before restart. Retry when it reconnects.' : '', retryable: true,
    })),
  };
  else return new Response(JSON.stringify({ error: { message: 'Fixture route unavailable' } }), { status: 404 });
  return new Response(JSON.stringify({ data }), { status: 200, headers: { 'Content-Type': 'application/json' } });
};
const zero = mockActivity('tasks_completed');
zero.days.forEach((day) => { day.value = 0; });
zero.summary = summarizeActivity(zero.days, 'counter');
document.body.style.margin = '0';
document.body.style.background = 'var(--color-canvas)';
const style = document.createElement('style');
style.textContent = 'html{scrollbar-width:none}html,body,#root{height:auto;max-height:none;min-height:100vh;overflow:visible}body{position:static;inset:auto}.fixture-shell{display:grid;grid-template-columns:260px minmax(0,1fr);min-height:100vh}.fixture-sidebar{background:var(--color-surface);border-right:1px solid var(--color-border-subtle);padding:24px;color:var(--color-text-primary)}.fixture-main{padding:24px 16px}@media(max-width:767px){.fixture-shell{display:block}.fixture-sidebar{display:none}.fixture-main{padding:0}}';
document.head.append(style);
function SheetProbes() {
  const [value, setValue] = useState('missing');
  return <section aria-label="Choice edge fixtures" style={{ padding: 16 }}>
    <HomeSelect value={value} onChange={setValue} aria-label="Unavailable saved choice" data-debug-id="home-probe-unavailable"
      options={[{ value: 'missing', label: 'Saved choice (unavailable)', disabled: true }, { value: 'blocked', label: 'Disabled choice', disabled: true }, ...Array.from({ length: 45 }, (_, i) => ({ value: `choice-${i}`, label: `Choice ${i} with a very long label ${'unbroken'.repeat(12)}` }))]} />
    <output data-debug-id="home-probe-value">{value}</output>
    <HomeSelect value="" onChange={setValue} aria-label="Empty choices" data-debug-id="home-probe-empty" options={[]} />
    <HomeSelect value="blocked" onChange={setValue} aria-label="Only unavailable choices" data-debug-id="home-probe-disabled"
      options={[{ value: 'blocked', label: 'Unavailable choice', disabled: true }]} />
  </section>;
}
/**
 * The three /me/widgets/* widgets for one ?widget-state, through the production
 * endpoints and adapters. Phones hide Activity by design; ?show-activity forces
 * it visible so its states can be reviewed at 390px too.
 */
function WidgetMatrix() {
  return <div className="home-dashboard" data-debug-id="home-widget-matrix" data-widget-state={widgetState}>
    {params.has('show-activity') && <style>{'.home-activity{display:block!important}'}</style>}
    <div className="home-widget-grid">
      <div className="home-widget-slot" style={{ gridColumn: 'span 2' }}><ActivityWidget /></div>
      <div className="home-widget-slot" style={{ gridColumn: 'span 2' }}><UptimeWidget /></div>
      <div className="home-widget-slot" style={{ gridColumn: 'span 2' }}><RecallWidget now={RECALL_NOW} /></div>
      <div className="home-widget-slot" style={{ gridColumn: 'span 2' }}><TokenUsageWidget now={RECALL_NOW} /></div>
    </div>
  </div>;
}
/**
 * ?recovery-key: Settings › Devices pieces for a ready vault with no recovery key (the
 * real RecoveryKeySection with a fake vault call, device rows, the fingerprint block)
 * and the app's vault notices. &auto starts creation as "Set up now" does.
 */
const recoveryKeyMode = params.has('recovery-key');
if (recoveryKeyMode) store.dispatch(deviceVaultStatusChanged({ status: 'ready', userId: 'usr_fixture', accountFingerprint: 'K7QF-2M9D-XR4T' } as any));
const DEVICE_ROWS: any[] = [
  { deviceId: 'dev_me', kind: 'browser', label: 'Chrome on MacBook', fingerprint: 'H3KD-9QWE', status: 'approved', approvedByLabel: FIRST_DEVICE_LABEL, lastSeenAt: '', addedAt: '2026-12-16T09:00:00Z', approvedDeviceLabels: [], leavesSingleApprover: false, retiredHint: false, bridgeId: '', isCurrent: true, canRevoke: false, revokeBlockedReason: 'This device', canDeny: false },
  { deviceId: 'dev_phone', kind: 'browser', label: 'Safari on iPhone', fingerprint: 'P8ZL-4TYU', status: 'approved', approvedByLabel: 'Chrome on MacBook', lastSeenAt: '2026-12-16T08:40:00Z', addedAt: '2026-12-15T18:00:00Z', approvedDeviceLabels: [], leavesSingleApprover: false, retiredHint: false, bridgeId: '', isCurrent: false, canRevoke: true, revokeBlockedReason: '', canDeny: false },
  { deviceId: 'dev_rk', kind: 'recovery', label: 'Recovery key', fingerprint: 'R2VN-7CXB', status: 'approved', approvedByLabel: 'Chrome on MacBook', lastSeenAt: '', addedAt: '2026-12-16T09:05:00Z', approvedDeviceLabels: [], leavesSingleApprover: false, retiredHint: false, bridgeId: '', isCurrent: false, canRevoke: false, revokeBlockedReason: 'Only other approver: add another device before revoking your recovery key', canDeny: false },
];
function RecoveryKeyFixture() {
  // DevicesPanel reloads the verified rows after a change; here the key simply exists then.
  const [hasKey, setHasKey] = useState(false);
  return <div style={{ maxWidth: 720, display: 'flex', flexDirection: 'column', gap: 24, padding: 24 }} data-debug-id="recovery-key-fixture">
    <RecoveryKeySection hasRecoveryKey={hasKey} onChanged={() => { setHasKey(true); store.dispatch(deviceVaultStatusChanged({ status: 'ready', hasRecoveryKey: true } as any)); }} autoStart={params.has('auto')} createKey={() => new Promise((resolve) => setTimeout(resolve, 400))} />
    <DevicesList rows={DEVICE_ROWS} />
    <AccountFingerprintSection fingerprint="K7QF-2M9D-XR4T" directoryVersion={12} headHash="9f2c41d0a7e3" />
  </div>;
}
const fixtureRoot = createRoot(document.getElementById('root')!);
function renderFixture(user: string | null = fixtureUser) {
  fixtureRoot.render(user === null ? null : <Provider store={store}><div className="fixture-shell"><aside className="fixture-sidebar">Ninjy</aside><main className="fixture-main">
  <AuthUserProvider value={{ user_id: user }}>
    {params.has('empty') ? <HomeDashboard userId="home-visual-fixture" widgets={{
      activity: <ActivityWidget resource={{ status: 'ready', data: zero }} />,
      chains: <TaskChainsWidget resource={{ status: 'ready', data: [] }} />,
      uptime: <UptimeWidget resource={{ status: 'ready', data: { connected: 0, total: 0, uptimePercent: 0, bridges: [] } }} />,
      fleet: <FleetWidget resource={{ status: 'ready', data: [] }} />,
      recall: <RecallWidget resource={{ status: 'ready', data: { windowMs: 1800000, grafanaUrl: '', bridges: [] } }} />,
      token_usage: <TokenUsageWidget resource={{ status: 'ready', data: { windowMs: 1800000, days: 1, bridges: [] } }} />,
    }} /> : recoveryKeyMode ? <><RecoveryKeyFixture /><VaultNotices /></> : params.has('settings') ? <SettingsModal open onOpenChange={() => {}} initialTab={params.get('settings') || undefined} user={{ user_id: fixtureUser, name: 'Fixture user' }} />
    : params.has('matrix') ? <WidgetMatrix /> : noBridge !== null ? <div style={{ maxWidth: 760, margin: '0 auto', paddingTop: 96 }}>
      <NoBridgeOnline bridges={noBridge === 'offline' ? OFFLINE_BRIDGES : []} onCheckAgain={() => {}} desktopManager={null} />
    </div> : <HomePage />}
  </AuthUserProvider>
  {params.has('sheet-probes') && <SheetProbes />}
</main></div></Provider>);
}
(window as any).__homeFixtureRender = renderFixture;
if (params.has('real-layout')) {
  // Test-only login mints a genuine SQLite-backed Hub session cookie. Browser
  // requests subsequently authenticate through the production session path.
  nativeFetch('/api/v1/_fixture/login?user=' + encodeURIComponent(params.get('layout-user') || 'layout_browser'), { method: 'POST' })
    .then(async (response) => {
      if (!response.ok) throw new Error('Real layout fixture login failed');
      fixtureUser = (await response.json()).data.user_id;
      setExpectedUserId(fixtureUser);
      (window as any).__homeFixtureUser = fixtureUser;
      renderFixture();
    });
} else renderFixture();
