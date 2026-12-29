// REQ-SET-1, REQ-SET-2, REQ-SET-3, REQ-SET-4, REQ-SET-5, REQ-SET-6: Unit tests for SettingsModal routing
//
// RUN: node --test tests/ui_settings_modal_test.ts

import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';

import {
  resolveSettingsTab,
  normalizeSettingsTab,
  settingsRouteRedirect,
} from '../src/ui/utils/settingsRouting.ts';
import {
  DEFAULT_NAV,
  DEFAULT_ACTIONS,
} from '../src/ui/components/ui/patterns/commandPaletteLogic.ts';

// Dynamic import runs after the harness registers its Vite-style module resolver.
const { SETTINGS_CATEGORIES } = await import('../src/ui/components/settings/SettingsModal.tsx');

test('Settings › Projects links open the Projects page, not a Settings tab that does not exist', () => {
  assert.equal(SETTINGS_CATEGORIES.some((category) => category.id === 'projects'), false);
  assert.equal(settingsRouteRedirect('/settings/projects'), '/projects');
  assert.equal(settingsRouteRedirect('#/settings/projects/'), '/projects');
  assert.equal(settingsRouteRedirect('/settings/projects/proj_ham?x=1'), '/projects/proj_ham');
  assert.equal(settingsRouteRedirect('/settings/appearance'), null);
  assert.equal(settingsRouteRedirect('/settings/projectsx'), null);
  assert.equal(settingsRouteRedirect('/projects'), null);
});

test('Settings errors show the fixed sentence, keep app-written messages, and never show fetch or hub text', async () => {
  const { settingsErrorText, isAppWrittenError } = await import('../src/ui/components/settings/settingsErrorText.ts');
  const warn = console.warn;
  console.warn = () => {};
  try {
    const msg = 'Could not save the change. Check your connection, then try again.';
    assert.equal(settingsErrorText(new TypeError('Failed to fetch'), msg), msg);
    assert.equal(settingsErrorText({ status: 409, data: { error: 'plan_limit_reached' } }, msg), msg);
    assert.equal(settingsErrorText({ status: 'PARSING_ERROR', data: '<html>502</html>' }, msg), msg);
    assert.equal(settingsErrorText(new Error('This device cannot revoke itself'), msg), msg);
    assert.equal(settingsErrorText(new Error('This device cannot revoke itself'), msg, isAppWrittenError), 'This device cannot revoke itself');
    assert.equal(settingsErrorText(new TypeError('Failed to fetch'), msg, isAppWrittenError), msg);
    assert.equal(settingsErrorText(Object.assign(new Error('boom'), { status: 500 }), msg, isAppWrittenError), msg);
    assert.equal(settingsErrorText(new DOMException('The operation failed for an operation-specific reason', 'OperationError'), msg, isAppWrittenError), msg);
  } finally {
    console.warn = warn;
  }
});

// ---------------------------------------------------------------------------
// 2. AppShell Routing Integration (REQ-SET-5, REQ-SET-6 item 5)
// ---------------------------------------------------------------------------

test('AppShell routing integration ensures settings routes resolve without crashing', () => {
  // Deep link route resolution
  assert.equal(resolveSettingsTab('/settings'), '');
  assert.equal(resolveSettingsTab('/settings/'), '');
  assert.equal(resolveSettingsTab('/settings/general'), '');
  assert.equal(resolveSettingsTab('/settings/appearance'), 'appearance');
  assert.equal(resolveSettingsTab('/settings/bridges'), 'bridges');
  assert.equal(resolveSettingsTab('/settings/notifications'), 'notifications');
  assert.equal(resolveSettingsTab('/settings/voice'), 'voice');
  assert.ok(SETTINGS_CATEGORIES.some(category => category.id === 'voice' && category.label === 'Voice'));
  assert.ok(DEFAULT_NAV.some(item => item.label === 'Voice' && item.route === '/settings/voice'));
  assert.equal(resolveSettingsTab('/settings/providers'), 'providers');
  assert.equal(resolveSettingsTab('/settings/projects'), 'projects');
  assert.equal(resolveSettingsTab('/settings/experimental'), 'experimental');
  assert.equal(resolveSettingsTab('/settings/vault'), 'vault');
  assert.equal(resolveSettingsTab('/settings/lsp'), 'lsp');
  assert.equal(resolveSettingsTab('/settings/templates'), 'templates');
  assert.equal(resolveSettingsTab('#/settings/vault'), 'vault');
  assert.equal(resolveSettingsTab('#/settings/lsp'), 'lsp');
  assert.equal(resolveSettingsTab('#/settings/templates'), 'templates');
  assert.equal(resolveSettingsTab('#/settings/projects'), 'projects');
  assert.equal(resolveSettingsTab('#/settings/experimental'), 'experimental');

  // Alias normalization
  // REQ-ENR-11: Workspace Settings was replaced by Bridges; legacy links land on Bridges.
  assert.equal(normalizeSettingsTab('bridges'), 'bridges');
  assert.equal(normalizeSettingsTab('workspace'), 'bridges');
  // Providers live on each bridge's page; old Providers links land on Bridges.
  assert.equal(normalizeSettingsTab('providers'), 'bridges');
  assert.equal(normalizeSettingsTab('models'), 'bridges');
  assert.equal(SETTINGS_CATEGORIES.some((category) => category.label === 'Providers'), false);
  assert.equal(normalizeSettingsTab('labs'), 'experimental');
  assert.equal(normalizeSettingsTab('experimental'), 'experimental');
  assert.equal(normalizeSettingsTab('vault'), 'vault');
  assert.equal(normalizeSettingsTab('lsp'), 'lsp');
  assert.equal(normalizeSettingsTab('templates'), 'templates');
  assert.equal(normalizeSettingsTab('projects'), 'projects');
  assert.equal(normalizeSettingsTab('browser'), 'appearance');
  assert.equal(normalizeSettingsTab('shortcuts'), 'appearance');
  assert.equal(normalizeSettingsTab('feedback'), 'appearance');
  assert.equal(normalizeSettingsTab('general'), 'account');
  assert.equal(normalizeSettingsTab(), 'account');
  assert.equal(normalizeSettingsTab(undefined), 'account');

  // Command palette integration
  const settingsNav = DEFAULT_NAV.find((item) => item.label === 'Settings');
  assert.ok(settingsNav, 'DEFAULT_NAV must include Settings');
  assert.ok(
    settingsNav.route.startsWith('/settings'),
    'Settings nav route must start with /settings',
  );
  const appearanceNav = DEFAULT_NAV.find((item) => item.label === 'Appearance');
  assert.ok(appearanceNav, 'DEFAULT_NAV must include Appearance');
  assert.equal(appearanceNav.route, '/settings/appearance');
  const settingsAction = DEFAULT_ACTIONS.find(
    (action) => action.id === 'settings' || action.id === 'settings-modal',
  );
  assert.ok(settingsAction, 'DEFAULT_ACTIONS must include settings action');
});

test('Settings lists a Bridges category in place of Workspace Settings (REQ-ENR-11)', () => {
  const bridges = SETTINGS_CATEGORIES.find((category) => category.id === 'bridges');
  assert.ok(bridges, 'SETTINGS_CATEGORIES must include bridges');
  assert.equal(bridges.label, 'Bridges');
  assert.equal(SETTINGS_CATEGORIES.some((category) => category.id === 'workspace'), false);
  assert.equal(SETTINGS_CATEGORIES.some((category) => /Workspace Settings/.test(category.label)), false);
});
