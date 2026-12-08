// Provider Groups UI (REQ-PG-6, T7): the shared choice helpers, the group status view,
// the agent pane draft/apply rules, and the group rows in every Provider selector.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_provider_groups_test.ts

import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import React, { act } from 'react';
import { JSDOM } from 'jsdom';

const choice = await import('../src/ui/components/providers/providerGroupChoice.ts');
const { providerGroupStatusView } = await import('../src/ui/components/providers/ProviderGroupStatus.tsx');
const { providerGroupCatalog, catalogKey } = await import('../src/ui/components/providers/providerGroupCatalog.ts');
const { previewNoValidEntry } = await import('../src/ui/api/endpoints/providerGroups.ts');
const draft = await import('../src/ui/components/agentSettings/agentSettingsDraft.ts');
const { buildApplyRequest } = await import('../src/ui/components/agentSettings/useApplyAgentSettings.ts');
const { buildRuntimePayload } = await import('../src/ui/api/runtimePayload.ts');
const { updateRule } = await import('../src/ui/components/actions/PlacementRulesEditor.tsx');
const { validateBotPlacement } = await import('../src/ui/components/settings/botsView.ts');
const fleet = await import('../src/ui/components/home/fleetDraft.ts');
const picker = await import('../src/ui/components/providers/ProviderGroupPicker.tsx');
const statusModule = await import('../src/ui/components/providers/ProviderGroupStatus.tsx');
const { composerModelLabel } = await import('../src/ui/components/chat/MessageComposer.tsx');

const entry = (position: number, provider: string, model = '', extra: Record<string, any> = {}) =>
  ({ position, provider, provider_profile: '', model, transport: '' as const, ...extra });
const group = (extra: Record<string, any> = {}) => ({
  provider_group_id: 'pg_main', name: 'Everyday', description: '', strategy: 'ordered' as const, revision: 3,
  entries: [entry(0, 'claude', 'opus', { transport: 'acp' }), entry(1, 'codex'), entry(2, 'claude', '', { provider_profile: 'claude-work' })],
  created_at: '', updated_at: '', ...extra,
});

test('selector values: group ids round-trip and never collide with providers', () => {
  assert.equal(choice.providerGroupValue('pg_1'), 'group:pg_1');
  assert.equal(choice.providerGroupIdFromValue('group:pg_1'), 'pg_1');
  assert.equal(choice.providerGroupIdFromValue('claude'), '');
  assert.equal(choice.providerGroupIdFromValue('*'), '');
  assert.equal(choice.providerGroupIdFromValue(undefined), '');
  const opts = choice.providerGroupSelectOptions([group()]);
  assert.deepEqual(opts.map((o) => [o.value, o.label, o.group]), [['group:pg_main', 'Everyday', 'Groups']]);
});

test('Settings route: the list, a group, and a new group', () => {
  assert.equal(choice.PROVIDER_GROUPS_SETTINGS_HREF, '#/settings/provider-groups');
  assert.equal(choice.providerGroupEditHref('pg_1'), '#/settings/provider-groups?group=pg_1');
  assert.equal(choice.providerGroupFromSearch('?group=pg_1'), 'pg_1');
  assert.equal(choice.providerGroupFromSearch('group=new'), 'new');
  assert.equal(choice.providerGroupFromSearch(''), '');
});

test('picker options: GROUPS (with badges) come first, PROVIDERS follow; no groups leaves the list as it was', () => {
  const plain = [{ value: '*', label: 'Any provider' }, { value: 'claude', label: 'Claude Code' }];
  assert.equal(picker.withProviderGroupOptions(plain, []), plain, 'no groups: unchanged, unheaded');
  const opts = picker.withProviderGroupOptions(plain, [group()]);
  assert.deepEqual(opts.map((o: any) => [o.value, o.text ?? o.label, o.group]), [
    ['group:pg_main', 'Everyday', 'Groups'], ['*', 'Any provider', 'Providers'], ['claude', 'Claude Code', 'Providers'],
  ]);
  const missing = picker.providerGroupPickerOptions([group()], 'pg_gone');
  assert.deepEqual(missing.map((o: any) => [o.value, o.disabled]), [['group:pg_main', undefined], ['group:pg_gone', true]], 'a deleted group stays visible, disabled');
  assert.deepEqual(choice.providerGroupProviders(group()), ['claude', 'codex'], 'distinct providers in try order (the badges)');
});

test('strategy options name the group default first, then all four strategies', () => {
  const opts = choice.providerGroupStrategyOptions(group({ strategy: 'lru' }));
  assert.deepEqual(opts.map((o) => o.value), ['', 'ordered', 'round_robin', 'lru', 'mru']);
  assert.deepEqual(opts.slice(1).map((o) => o.label), ['In order', 'Take turns', 'Least recent', 'Most recent']);
  assert.equal(opts[0].label, 'Group default (Least recent)');
  assert.equal(choice.providerGroupStrategyOptions(undefined)[0].label, 'Group default');
  assert.equal(choice.providerGroupSummaryLine(group()), 'In order · 3 models');
  assert.equal(choice.providerGroupSummaryLine(group({ entries: [entry(0, 'pi')] }), 'round_robin'), 'Take turns · 1 model');
});

test('entry labels show the profile, model (or provider default) and a pinned connection', () => {
  assert.equal(choice.providerGroupEntryLabel(entry(0, 'claude', 'opus', { transport: 'acp' })), 'claude · opus · ACP');
  assert.equal(choice.providerGroupEntryLabel(entry(0, 'claude', '', { provider_profile: 'claude-work' })), 'claude (work) · default model');
  assert.equal(choice.providerGroupEntryLabel(entry(0, 'codex', 'gpt'), (p) => p.toUpperCase()), 'CODEX · gpt');
});

test('editor draft: validation, reorder, and the request body', () => {
  const empty = choice.emptyProviderGroupDraft();
  assert.equal(choice.providerGroupDraftProblem(empty), 'name_required');
  assert.equal(choice.providerGroupDraftProblem({ ...empty, name: 'G' }), 'no_entries');
  assert.equal(choice.providerGroupDraftProblem({ ...empty, name: 'G', entries: [entry(0, '')] }), 'entry_missing_provider');
  assert.equal(choice.providerGroupDraftProblem({ ...empty, name: 'G', entries: [entry(0, 'claude'), entry(1, 'claude')] }), 'entry_duplicate');
  assert.equal(choice.providerGroupDraftProblem({ ...empty, name: 'G', entries: Array.from({ length: 33 }, (_, i) => entry(i, 'p' + i)) }), 'too_many_entries');
  assert.equal(choice.providerGroupDraftProblem({ ...empty, name: 'G', entries: [entry(0, 'claude'), entry(1, 'claude', 'opus')] }), null);

  const moved = choice.moveEntry([entry(0, 'a'), entry(1, 'b'), entry(2, 'c')], 2, -1);
  assert.deepEqual(moved.map((e) => [e.position, e.provider]), [[0, 'a'], [1, 'c'], [2, 'b']]);
  assert.equal(choice.moveEntry(moved, 0, -1), moved, 'moving past the top is a no-op');
  const dragged = choice.moveEntryTo([entry(0, 'a'), entry(1, 'b'), entry(2, 'c')], 0, 2);
  assert.deepEqual(dragged.map((e) => [e.position, e.provider]), [[0, 'b'], [1, 'c'], [2, 'a']], 'drag and drop renumbers');
  assert.equal(choice.moveEntryTo(dragged, 1, 1), dragged);
  assert.equal(choice.moveEntryTo(dragged, 0, 7), dragged, 'out of range is a no-op');

  const body = choice.providerGroupInput({ name: '  Mix ', description: ' d ', strategy: 'mru',
    entries: [entry(5, 'claude', 'opus', { provider_profile: 'claude' }), entry(9, 'claude', '', { provider_profile: 'claude-work', transport: 'pty' })] });
  assert.deepEqual(body, { name: 'Mix', description: 'd', strategy: 'mru', entries: [
    { position: 0, provider: 'claude', provider_profile: '', model: 'opus', transport: '' },
    { position: 1, provider: 'claude', provider_profile: 'claude-work', model: '', transport: 'pty' },
  ] }, 'positions follow list order; the default profile is sent as ""');
  const back = choice.providerGroupDraftFrom(group({ entries: [entry(1, 'b'), entry(0, 'a')] }));
  assert.deepEqual(back.entries.map((e) => e.provider), ['a', 'b'], 'entries load in position order');
});

test('failover words: inline "Paused: quota" and the run\'s "Switched from Codex: quota"', () => {
  assert.equal(choice.providerGroupPausedText({ reason: 'cooling_down', cause: 'quota_exhausted' }), 'Paused: quota');
  assert.equal(choice.providerGroupPausedText({ reason: 'cooling_down', cause: 'auth_required' }), 'Paused: auth');
  assert.equal(choice.providerGroupPausedText({ reason: 'not_launchable', cause: 'provider_not_installed' }), '');
  assert.equal(choice.providerGroupPausedText(undefined), '');
  const g = group({ entries: [entry(0, 'codex'), entry(1, 'claude', 'sonnet'), entry(2, 'gemini')] });
  const label = (p: string) => ({ codex: 'Codex', claude: 'Claude Code' } as any)[p] || p;
  assert.equal(choice.providerGroupSwitchNotice(g, [{ position: 0, reason: 'cooling_down', cause: 'quota_exhausted' }], 1, label), 'Switched from Codex: quota');
  assert.equal(choice.providerGroupSwitchNotice(g, [{ position: 0, reason: 'excluded', cause: 'auth_required' }], 1, label), 'Switched from Codex: auth');
  assert.equal(choice.providerGroupSwitchNotice(g, [{ position: 2, reason: 'not_launchable', cause: '' }], 1, label), '', 'an uninstalled model is not a failover');
  assert.equal(choice.providerGroupSwitchNotice(g, [], 1, label), '');
  assert.equal(choice.providerGroupSwitchNotice(g, [{ position: 1, reason: 'cooling_down', cause: 'quota_exhausted' }], 1, label), '', 'the active model itself is not "switched from"');
  assert.equal(choice.providerGroupSwitchNotice(g, [{ position: 2, reason: 'cooling_down', cause: 'auth_required' }], 1, label), '', 'a later model cooling down is not a switch away from it');
  assert.equal(choice.providerGroupSwitchNotice(g, [{ position: 2, reason: 'excluded', cause: 'quota_exhausted' }], 1, label), 'Switched from gemini: quota', 'a model this agent already tried counts wherever it sits');

  const active = { provider: 'claude', model: 'sonnet', runtime_transport: 'acp' };
  const run = statusModule.providerGroupRunState(g, { noValidEntry: false, selected: { position: 1 }, skipped: [{ position: 0, reason: 'cooling_down', cause: 'quota_exhausted' }] }, active);
  assert.equal(run.switchNotice, 'Switched from Codex: quota');
  assert.equal(run.failover, true);
  assert.equal(statusModule.providerGroupRunNoticeText(run), 'Switched from Codex: quota');
  const calm = statusModule.providerGroupRunState(g, { noValidEntry: false, selected: { position: 0 }, skipped: [] }, { provider: 'codex', model: '' });
  assert.equal(calm.failover, false);
  assert.equal(statusModule.providerGroupRunNoticeText(calm), '');
  assert.deepEqual(statusModule.providerGroupRunState(g, undefined, active), { view: null, switchNotice: '', failover: false }, 'no preview yet: nothing claimed');
  const pty = statusModule.providerGroupRunState(group({ entries: [entry(0, 'claude', 'opus', { transport: 'acp' })] }), { selected: { position: 0 }, skipped: [] }, { provider: 'claude', model: 'opus', runtime_transport: 'pty' });
  assert.equal(statusModule.providerGroupRunNoticeText(pty), 'Running in PTY: ACP is not ready');
  assert.equal(pty.failover, true);
});

test('one-line run summary: "<group> · <model>" on the composer pill and list rows', () => {
  assert.equal(composerModelLabel('sonnet', 'Fast coding'), 'Fast coding · sonnet');
  assert.equal(composerModelLabel('', 'Fast coding'), 'Fast coding · default model');
  assert.equal(composerModelLabel('sonnet'), 'sonnet', 'a plain run is unchanged');
  assert.equal(composerModelLabel(''), 'Choose model');
  assert.equal(statusModule.providerGroupRunLine('Cheap reviews', 'gpt-5'), 'Cheap reviews · gpt-5');
});

test('skip text and active entry matching', () => {
  assert.equal(choice.providerGroupSkipText({ reason: 'cooling_down', cause: 'quota_exhausted' }), 'Cooling down · out of quota');
  assert.equal(choice.providerGroupSkipText({ reason: 'not_launchable', cause: 'not_launchable' }), 'Not available');
  assert.equal(choice.providerGroupSkipText({ reason: 'acp_not_ready', cause: 'adapter_missing' }), 'ACP not ready · adapter missing');
  const g = group();
  assert.equal(choice.activeEntryPosition(g, { provider: 'claude', provider_profile: 'claude', model: 'opus' }), 0);
  assert.equal(choice.activeEntryPosition(g, { provider: 'codex', model: 'gpt-5' }), 1, 'a default-model entry matches the model it resolved to');
  assert.equal(choice.activeEntryPosition(g, { provider: 'claude', provider_profile: 'claude-work', model: 'sonnet' }), 2);
  assert.equal(choice.activeEntryPosition(g, { provider: 'pi', model: 'x' }), -1);
});

test('status view: active and next entries, failover and PTY fallback badges', () => {
  const g = group();
  const preview = { noValidEntry: false, selected: { position: 1, acp_fallback: false }, skipped: [{ position: 0, reason: 'cooling_down', cause: 'quota_exhausted' }] };
  const failedOver = providerGroupStatusView(g, preview, { provider: 'codex', model: 'gpt-5', runtime_transport: 'acp' });
  assert.equal(failedOver.activePosition, 1);
  assert.equal(failedOver.nextPosition, 1);
  assert.equal(failedOver.failover, true, 'a cooling-down entry means the group failed over on this bridge');
  assert.equal(failedOver.acpFallback, false);

  const pty = providerGroupStatusView(g, { noValidEntry: false, selected: { position: 0, acp_fallback: false }, skipped: [] }, { provider: 'claude', model: 'opus', runtime_transport: 'pty' });
  assert.equal(pty.acpFallback, true, 'an ACP-pinned entry running in PTY is a fallback');
  assert.equal(pty.failover, false);
  const upperPty = providerGroupStatusView(g, { noValidEntry: false, selected: { position: 0, acp_fallback: false }, skipped: [] }, { provider: 'claude', model: 'opus', runtime_transport: 'PTY' });
  assert.equal(upperPty.acpFallback, true, 'the run transport is matched case-insensitively');
  for (const runtime_transport of ['acp', '', 'ssh', undefined]) {
    const view = providerGroupStatusView(g, { noValidEntry: false, selected: { position: 0, acp_fallback: false }, skipped: [] }, { provider: 'claude', model: 'opus', runtime_transport });
    assert.equal(view.acpFallback, false, `run transport ${String(runtime_transport)} is not a PTY fallback`);
  }
  const ptyPinned = group({ entries: [entry(0, 'claude', 'opus', { transport: 'pty' })] });
  const pinned = providerGroupStatusView(ptyPinned, { noValidEntry: false, selected: { position: 0, acp_fallback: false }, skipped: [] }, { provider: 'claude', model: 'opus', runtime_transport: 'pty' });
  assert.equal(pinned.acpFallback, false, 'a PTY-pinned entry running in PTY is not a fallback');

  const next = providerGroupStatusView(g, { noValidEntry: false, selected: { position: 0, acp_fallback: true, acp_fallback_reason: 'adapter_missing' }, skipped: [] }, null);
  assert.equal(next.acpFallback, true);
  assert.equal(next.acpFallbackReason, 'adapter_missing');

  const none = providerGroupStatusView(g, { noValidEntry: true, skipped: [{ position: 0, reason: 'excluded', cause: '' }], message: '', retryAfterMs: 0 }, null);
  assert.equal(none.noValidEntry, true);
  assert.equal(none.nextPosition, -1);
});

test('resolve-preview: no valid entry becomes data, other errors stay errors', () => {
  const none = previewNoValidEntry({ message: 'no provider group entry can launch on this bridge', errorCause: 'provider_group_no_valid_entry',
    details: { code: 'provider_group_no_valid_entry', skipped: [{ position: 0, reason: 'cooling_down', cause: 'auth_required' }] } });
  assert.ok(none);
  assert.equal(none!.skipped.length, 1);
  assert.equal(previewNoValidEntry({ message: 'nope', errorCause: 'not_found' }), null);
});

test('Providers page catalog merges bridges, keeps profiles apart and drops retired rows', () => {
  const catalog = providerGroupCatalog([
    [{ provider: 'claude', profile_id: 'claude', display_name: 'Claude Code', models: [{ model_id: 'opus' }, { model_id: 'old', state: 'retired' }] },
      { provider: 'gone', catalog_state: 'retired', models: [] }],
    [{ provider: 'claude', profile_id: 'claude', display_name: 'Claude Code', models: [{ model_id: 'sonnet' }] },
      { provider: 'claude', profile_id: 'claude-work', display_name: 'Claude Code', models: [{ model_id: 'opus' }] }],
  ]);
  assert.deepEqual(catalog.map((c) => [c.key, c.label, c.models]), [
    ['claude', 'Claude Code', ['opus', 'sonnet']],
    [catalogKey('claude', 'claude-work'), 'Claude Code (work)', ['opus']],
  ]);
});

const base = { bridgeId: 'brg_a', provider: 'claude', providerProfile: 'claude', model: 'opus', transport: 'pty' as const, bypass: false };
const providers = [
  { id: 'claude', provider: 'claude', label: 'Claude Code', installed: true, disabledOnBridge: false, version: '', models: ['opus', 'sonnet'], acp: null, checkedAt: null },
  { id: 'codex', provider: 'codex', label: 'Codex', installed: true, disabledOnBridge: false, version: '', models: ['gpt'], acp: null, checkedAt: null },
];

test('agent pane draft: picking a group, its strategy, then a provider again', () => {
  const grouped = draft.reduceAgentDraft(base, { type: 'group', groupId: 'pg_main' });
  assert.equal(grouped.providerGroupId, 'pg_main');
  assert.equal(grouped.model, 'opus', 'the provider and model stay for when the user returns to them');
  const lru = draft.reduceAgentDraft(grouped, { type: 'groupStrategy', strategy: 'lru' });
  assert.equal(lru.providerGroupStrategy, 'lru');
  assert.equal(draft.reduceAgentDraft(base, { type: 'groupStrategy', strategy: 'lru' }), base, 'no strategy without a group');
  const back = draft.reduceAgentDraft(lru, { type: 'provider', id: 'claude', providers });
  assert.equal(back.providerGroupId, '', 'the same provider re-picked leaves the group');
  assert.equal(back.model, 'opus');
  const other = draft.reduceAgentDraft(lru, { type: 'provider', id: 'codex', providers });
  assert.deepEqual([other.provider, other.model, other.providerGroupId], ['codex', 'gpt', '']);
  assert.equal(draft.reconcileDraftProviders({ ...grouped, provider: 'gone' }, providers).provider, 'gone', 'a group is never reconciled to a provider');
  assert.equal(draft.applyBlockedReason({ ...grouped, transport: 'acp' }, providers), null, 'ACP readiness is the group\'s launch decision');
});

test('agent pane diff: one Provider change names the group; strategy changes show alone', () => {
  const labels = { groupLabel: (id: string) => id === 'pg_main' ? 'Everyday' : id, providerLabel: () => 'Claude Code' };
  const toGroup = draft.draftDiff(base, { ...base, providerGroupId: 'pg_main' }, labels);
  assert.deepEqual(toGroup.map((c) => [c.field, c.label, c.from, c.to]), [['group', 'Provider', 'Claude Code', 'Everyday']]);
  const strategy = draft.draftDiff({ ...base, providerGroupId: 'pg_main' }, { ...base, providerGroupId: 'pg_main', providerGroupStrategy: 'mru' }, labels);
  assert.deepEqual(strategy.map((c) => [c.field, c.from, c.to]), [['strategy', 'group default', 'mru']]);
  const leave = draft.draftDiff({ ...base, providerGroupId: 'pg_main' }, { ...base, model: 'sonnet', providerGroupId: '' }, labels);
  assert.deepEqual(leave.map((c) => c.field), ['group', 'model']);
  assert.deepEqual(draft.draftDiff(base, { ...base }, labels), [], 'no group on either side: unchanged diff');
});

test('apply request: names the group, clears it when leaving, omits it otherwise', () => {
  const req = (d: any, currentGroupId?: string) => buildApplyRequest({ instanceId: 'i', projectId: 'p', draft: d, revision: 4, apply: 'now', currentGroupId });
  const toGroup = req({ ...base, providerGroupId: 'pg_main', providerGroupStrategy: 'lru' });
  assert.equal(toGroup.provider_group_id, 'pg_main');
  assert.equal(toGroup.provider_group_strategy, 'lru');
  assert.equal(req({ ...base, providerGroupId: 'pg_main' }).provider_group_strategy, undefined);
  const leaving = req({ ...base, providerGroupId: '' }, 'pg_main');
  assert.equal(leaving.provider_group_id, '');
  assert.ok(!('provider_group_id' in req(base)), 'plain requests keep their exact pre-group shape');
});

test('runtime payload (instances, conversations): group fields only when a group is named', () => {
  assert.deepEqual(buildRuntimePayload({ bridgeId: 'b', provider: 'claude', model: 'opus' }), { bridge_id: 'b', provider: 'claude', model: 'opus' });
  assert.deepEqual(buildRuntimePayload({ bridgeId: 'b', providerGroupId: 'pg_main', providerGroupStrategy: 'mru' }),
    { bridge_id: 'b', provider_group_id: 'pg_main', provider_group_strategy: 'mru' });
  assert.ok(!('provider_group_strategy' in buildRuntimePayload({ providerGroupStrategy: 'mru' })), 'a strategy needs a group');
});

test('Actions rules: the provider selector picks a group rule and back', () => {
  const rule = { bridge_id: 'brg_a', provider: 'claude', model: 'opus' };
  const grouped = updateRule(rule, 'provider', 'group:pg_main');
  assert.deepEqual(grouped, { bridge_id: 'brg_a', provider: '*', model: '*', provider_group_id: 'pg_main' });
  assert.deepEqual(updateRule(grouped, 'provider_group_strategy', 'lru').provider_group_strategy, 'lru');
  assert.deepEqual(updateRule({ ...grouped, provider_group_strategy: 'lru' }, 'provider', 'codex'), { bridge_id: 'brg_a', provider: 'codex', model: '*' });
  assert.deepEqual(updateRule(rule, 'model', 'sonnet'), { ...rule, model: 'sonnet' });
});

test('Bot placement: group rows validate without a provider and stay distinct', () => {
  const options = { bridges: [{ bridge_id: 'b1', label: 'b1', online: true, bot_capable: true, providers: [{ provider: 'claude', label: 'Claude', models: ['opus'] }] }] };
  const row = (extra: Record<string, any>) => ({ bridge_id: '*', provider: '*', model: '*', tier: 'allowed' as const, ...extra });
  assert.equal(validateBotPlacement([row({ provider_group_id: 'pg_a' }), row({ provider_group_id: 'pg_b' }), row({})], options), null);
  assert.equal(validateBotPlacement([row({ provider_group_id: 'pg_a' }), row({ provider_group_id: 'pg_a' })], options), 'duplicate_candidate');
  assert.equal(validateBotPlacement([row({ provider: 'nope' })], options), 'unknown_provider');
});

test('Home Fleet: group runtimes compare by group and are valid without a catalog match', () => {
  const g = fleet.groupRuntime('pg_main', 'lru');
  assert.deepEqual(g, { provider: '', provider_profile: '', model: '', provider_group_id: 'pg_main', provider_group_strategy: 'lru' });
  const saved = { ...g, provider: 'claude', provider_profile: 'claude', model: 'opus' };
  assert.equal(fleet.runtimeKey(saved), fleet.runtimeKey(g), 'the representative entry the Hub fills in is not a change');
  assert.notEqual(fleet.runtimeKey(g), fleet.runtimeKey(fleet.groupRuntime('pg_main')));
  const settings = { bridge_id: 'b', revision: 1, default_runtime: g, overrides: [] };
  assert.equal(fleet.validFleetDraft(settings, []), true);
  assert.equal(fleet.validFleetDraft({ ...settings, default_runtime: { provider: 'x', provider_profile: 'x', model: 'y' } }, []), false);
});

// ---------------------------------------------------------------- markup

async function withDom(run: (ctx: { doc: Document; render: (el: React.ReactElement) => Promise<void> }) => Promise<void>) {
  const dom = new JSDOM('<!doctype html><div id="root"></div>', { url: 'http://localhost/', pretendToBeVisual: true });
  const win = dom.window as any;
  win.matchMedia = () => ({ matches: false, addEventListener() {}, removeEventListener() {}, addListener() {}, removeListener() {} });
  const keys = ['window', 'document', 'HTMLElement', 'Node', 'Element', 'KeyboardEvent', 'navigator', 'IS_REACT_ACT_ENVIRONMENT'];
  const saved = new Map(keys.map((k) => [k, Object.getOwnPropertyDescriptor(globalThis, k)]));
  for (const [k, v] of Object.entries({ window: win, document: win.document, HTMLElement: win.HTMLElement, Node: win.Node, Element: win.Element,
    KeyboardEvent: win.KeyboardEvent, navigator: win.navigator, IS_REACT_ACT_ENVIRONMENT: true })) {
    Object.defineProperty(globalThis, k, { value: v, configurable: true, writable: true });
  }
  const { createRoot } = await import('react-dom/client');
  const root = createRoot(win.document.getElementById('root'));
  try {
    await run({ doc: win.document, render: async (el) => { await act(async () => root.render(el)); } });
  } finally {
    await act(async () => root.unmount());
    dom.window.close();
    for (const [k, d] of saved) { if (d) Object.defineProperty(globalThis, k, d); else delete (globalThis as any)[k]; }
  }
}
const q = (doc: Document, id: string) => doc.querySelector(`[data-debug-id="${id}"]`) as HTMLElement | null;

test('agent pane Model section: GROUPS above PROVIDERS; a chosen group swaps Model for Strategy', async () => {
  await withDom(async ({ doc, render }) => {
    const { ModelSection } = await import('../src/ui/components/agentSettings/ModelSection.tsx');
    const events: string[] = [];
    const props = {
      providers, loaded: true, selectedProvider: 'claude', selectedModel: 'opus', bridgeLabel: 'riverwood',
      onSelectProvider: (id: string) => events.push('provider:' + id), onSelectModel: () => {}, onRefresh: () => {},
      refreshing: false, checkedAt: null, groups: [group()],
      onSelectGroup: (id: string) => events.push('group:' + id), onSelectGroupStrategy: (s: string) => events.push('strategy:' + s),
    };
    await render(React.createElement(ModelSection, props));
    const radios = Array.from(doc.querySelectorAll('[role="radiogroup"] [role="radio"]')) as HTMLElement[];
    assert.deepEqual(radios.map((r) => r.getAttribute('data-radio-value')), ['group:pg_main', 'claude', 'codex']);
    assert.equal(q(doc, 'agent-panel-model-groups-heading')?.textContent, 'Groups');
    assert.equal(q(doc, 'agent-panel-model-providers-heading')?.textContent, 'Providers');
    assert.equal(q(doc, 'agent-panel-model-manage-groups')?.getAttribute('href'), '#/settings/provider-groups');
    assert.ok(q(doc, 'agent-panel-model-select'), 'the plain provider keeps its Model select');
    assert.equal(q(doc, 'agent-panel-model-group-strategy'), null);
    await act(async () => radios[0].click());
    assert.deepEqual(events, ['group:pg_main']);

    await render(React.createElement(ModelSection, { ...props, selectedGroupId: 'pg_main', selectedGroupStrategy: '',
      groupStatus: React.createElement('p', { 'data-debug-id': 'status-slot' }, 'entries') }));
    const after = Array.from(doc.querySelectorAll('[role="radiogroup"] [role="radio"]')) as HTMLElement[];
    assert.deepEqual(after.map((r) => r.getAttribute('aria-checked')), ['true', 'false', 'false']);
    assert.match(q(doc, 'agent-panel-model-provider-picker')?.textContent || '', /EverydayIn order · 3 models/);
    assert.equal(q(doc, 'agent-panel-model-select'), null, 'Model is replaced by Strategy');
    assert.match(q(doc, 'agent-panel-model-group-strategy')?.textContent || '', /Group default \(In order\)/);
    assert.ok(q(doc, 'status-slot'));
    await act(async () => after[1].click());
    assert.deepEqual(events, ['group:pg_main', 'provider:claude'], 'the same provider leaves the group');

    // Running on the group: the card names where it runs now, and the failover note sits under it.
    await render(React.createElement(ModelSection, { ...props, selectedGroupId: 'pg_main', selectedGroupStrategy: '',
      groupNowOn: { provider: 'claude', model: 'sonnet' },
      groupNotice: React.createElement('p', { 'data-debug-id': 'notice-slot' }, 'Switched from Codex: quota') }));
    assert.equal(q(doc, 'agent-panel-model-group-name')?.textContent, 'Everyday');
    assert.equal(q(doc, 'agent-panel-model-group-now-on')?.textContent, 'Now on Claude Code · sonnet');
    assert.equal(q(doc, 'notice-slot')?.textContent, 'Switched from Codex: quota');
  });
});

test('agent pane Model section without groups is unchanged', async () => {
  await withDom(async ({ doc, render }) => {
    const { ModelSection } = await import('../src/ui/components/agentSettings/ModelSection.tsx');
    await render(React.createElement(ModelSection, {
      providers, loaded: true, selectedProvider: 'claude', selectedModel: 'opus', bridgeLabel: 'riverwood',
      onSelectProvider: () => {}, onSelectModel: () => {}, onRefresh: () => {}, refreshing: false, checkedAt: null,
    }));
    assert.equal(doc.querySelectorAll('[role="radiogroup"] [role="radio"]').length, 2);
    assert.equal(q(doc, 'agent-panel-model-groups-heading'), null);
    assert.equal(q(doc, 'agent-panel-model-providers-heading'), null);
    assert.equal(q(doc, 'agent-panel-model-manage-groups'), null, 'no group callbacks: no Manage groups link');
  });
});

test('Retry now clears the cooldown at the scope the Hub paused it (profile for quota/auth, entry for rate/model)', () => {
  const e = { provider: 'codex', provider_profile: '', model: 'gpt-5' };
  assert.deepEqual(choice.providerGroupClearArgs('b1', e, { cause: 'quota_exhausted' }), { bridge_id: 'b1', provider: 'codex' });
  assert.deepEqual(choice.providerGroupClearArgs('b1', { ...e, provider_profile: 'work' }, { cause: 'auth_required' }), { bridge_id: 'b1', provider: 'codex', provider_profile: 'work' });
  assert.deepEqual(choice.providerGroupClearArgs('b1', e, { cause: 'rate_limited' }), { bridge_id: 'b1', provider: 'codex', model: 'gpt-5' });
  assert.deepEqual(choice.providerGroupClearArgs('b1', e, { cause: 'model_unavailable' }), { bridge_id: 'b1', provider: 'codex', model: 'gpt-5' });
  assert.deepEqual(choice.providerGroupClearArgs('b1', { ...e, model: '' }, { cause: 'rate_limited' }), { bridge_id: 'b1', provider: 'codex' });
  assert.deepEqual(choice.providerGroupClearArgs('b1', e, undefined), { bridge_id: 'b1', provider: 'codex' }, 'unknown cause: clear the whole profile');
  assert.equal(choice.providerGroupClearNote(0), 'Nothing was paused any more; the status will refresh.');
  assert.equal(choice.providerGroupClearNote(2), '');
  assert.equal(choice.providerGroupClearNote(undefined), '');
});

// REQ-AGYQ-9: "Use this" on a group entry restarts the instance on it once.
test('Use this: offered on entries that are not active and could launch', () => {
  assert.equal(statusModule.providerGroupEntryPickable(true), false, 'never on the active entry');
  assert.equal(statusModule.providerGroupEntryPickable(false), true);
  assert.equal(statusModule.providerGroupEntryPickable(false, { position: 1, reason: 'cooling_down', cause: 'quota_exhausted' }), true, 'a pick overrides its cooldown');
  assert.equal(statusModule.providerGroupEntryPickable(false, { position: 1, reason: 'acp_not_ready', cause: '' }), true);
  for (const reason of ['not_launchable', 'no_model', 'transport_unavailable']) {
    assert.equal(statusModule.providerGroupEntryPickable(false, { position: 1, reason, cause: '' }), false, `${reason}: nothing to run`);
  }
});

test('restart body: empty without a pick, the entry (position, provider, profile, model) with one', async () => {
  const { restartAgentInstanceBody } = await import('../src/ui/api/endpoints/agents.ts');
  assert.deepEqual(restartAgentInstanceBody({ instanceId: 'inst' }), {});
  assert.deepEqual(restartAgentInstanceBody({ instanceId: 'inst', preferredEntry: entry(2, 'claude', '', { provider_profile: 'claude-work', transport: 'acp' }) }),
    { preferred_entry: { position: 2, provider: 'claude', provider_profile: 'claude-work', model: '' } });
});

test('Use this: rows render the action, confirm while a turn runs, and the restart carries the entry', async () => {
  await withDom(async ({ doc, render }) => {
    const { Provider } = await import('react-redux');
    const { configureStore } = await import('@reduxjs/toolkit');
    const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
    const agentsApi = await import('../src/ui/api/endpoints/agents.ts');
    const store = configureStore({ reducer: { [heimdallApi.reducerPath]: heimdallApi.reducer },
      enhancers: (g: any) => g({ autoBatch: false }),
      middleware: (g: any) => g({ serializableCheck: false, immutableCheck: false }).concat(heimdallApi.middleware) });
    const posts: { path: string; body: any }[] = [];
    const previousFetch = globalThis.fetch;
    const respond = (status: number, body: any) => ({ ok: status >= 200 && status < 300, status, headers: { get: () => 'application/json' },
      text: async () => JSON.stringify(body), json: async () => body, clone() { return respond(status, body); } }) as any;
    globalThis.fetch = (async (input: any, init: any = {}) => {
      const path = new URL(String(input), 'http://localhost').pathname;
      if (String(init.method || 'GET') === 'POST') {
        posts.push({ path, body: init.body ? JSON.parse(init.body) : {} });
        return respond(202, { data: { agent_instance_id: 'inst', runtime_status: 'launching' } });
      }
      return respond(200, { data: [] });
    }) as any;
    try {
      const picks: any[] = [];
      // The panel's handler: the real restart mutation with the picked entry.
      const onUseEntry = (e: any) => { picks.push(e); void store.dispatch(agentsApi.agentsApi.endpoints.restartAgentInstance.initiate({ instanceId: 'inst', preferredEntry: e }) as any); };
      const props = { group: group(), bridgeId: 'brg', skipPreview: true, touch: true, onUseEntry,
        active: { provider: 'claude', provider_profile: '', model: 'opus', runtime_transport: 'acp' } };
      const mount = (extra: Record<string, any> = {}) => render(React.createElement(Provider, { store, children: React.createElement(statusModule.ProviderGroupStatus, { ...props, ...extra }) }));

      await mount();
      assert.equal(q(doc, 'provider-group-entry-0-use'), null, 'the active entry has no Use this');
      const use1 = q(doc, 'provider-group-entry-1-use');
      assert.ok(use1 && q(doc, 'provider-group-entry-2-use'), 'every other entry offers it');
      assert.equal(use1!.textContent, 'Use this');
      assert.ok(use1!.querySelector('svg'), 'with an Icon glyph');
      assert.match(use1!.className, /min-h-11/, 'touch sizing');
      await act(async () => use1!.click());
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });
      assert.deepEqual(picks.map((p) => p.position), [1], 'no turn running: restarts at once');
      assert.deepEqual(posts, [{ path: '/api/v1/agent-instances/inst/restart', body: { preferred_entry: { position: 1, provider: 'codex', provider_profile: '', model: '' } } }]);

      // A turn is running: ask first; Cancel sends nothing, Restart sends the pick.
      await mount({ confirmUseEntry: true });
      await act(async () => q(doc, 'provider-group-entry-2-use')!.click());
      assert.ok(q(doc, 'provider-group-use-confirm'), 'the confirmation opens');
      assert.match(doc.body.textContent || '', /A turn is running/);
      await act(async () => q(doc, 'provider-group-use-cancel')!.click());
      assert.equal(picks.length, 1, 'cancel sends nothing');
      await act(async () => q(doc, 'provider-group-entry-2-use')!.click());
      await act(async () => q(doc, 'provider-group-use-confirm-button')!.click());
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });
      assert.deepEqual(picks.map((p) => p.position), [1, 2]);
      assert.deepEqual(posts[1]?.body, { preferred_entry: { position: 2, provider: 'claude', provider_profile: 'claude-work', model: '' } });

      // Without a handler (the Providers page) there is no action.
      await render(React.createElement(Provider, { store, children: React.createElement(statusModule.ProviderGroupStatus, { ...props, onUseEntry: undefined }) }));
      assert.equal(q(doc, 'provider-group-entry-1-use'), null);
    } finally {
      globalThis.fetch = previousFetch;
    }
  });
});
