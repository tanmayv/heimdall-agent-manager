// FTF first-run consistency polish:
//  - Overview Activity: "Busiest day" shows a dash and "No activity yet" when nothing happened (W01);
//  - Settings: "App updates" is desktop-only and no longer first; opening Settings focuses
//    the nav item of the section shown, not the first one (W03);
//  - Settings › Bridges: the quota line says it is the plan's bridge limit (W03);
//  - status bar NOR/INS badge explains itself (W01);
//  - the hosted sign-in pages are titled and branded Ninjy (W01).
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_first_run_consistency_test.ts
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import React from 'react';
import { JSDOM } from 'jsdom';
import { makeVaultStore, REPO_ROOT } from './helpers/vaultEndpointHarness.ts';

// react-dom must load after a DOM exists (it probes event support on first evaluation).
{
  const boot = new JSDOM('<!doctype html><html><body></body></html>');
  Object.assign(globalThis, { window: boot.window, document: boot.window.document });
}
const { renderToStaticMarkup } = await import('react-dom/server');
const { summarizeActivity } = await import('../src/ui/components/home/widgetData.ts');
const { ActivityWidget } = await import('../src/ui/components/home/ActivityWidget.tsx');
const { focusShownSettingsNavItem, getVisibleSettingsCategories, SETTINGS_CATEGORIES } = await import('../src/ui/components/settings/SettingsModal.tsx');
const { bridgePlanUsageLabel, bridgePlanUsageHint } = await import('../src/ui/components/settings/BridgesPanel.tsx');
const { shortcutModeHint, shortcutModeModule } = await import('../src/ui/components/shell/statusBar/modules.tsx');

const activity = (values: number[]) => {
  const days = values.map((value, i) => ({ date: `2026-12-${String(10 + i).padStart(2, '0')}`, value }));
  return { status: 'ready' as const, data: { metric: 'tasks_completed' as const, kind: 'counter' as const, days, levels: [0, 1, 2, 3, 4], summary: summarizeActivity(days, 'counter') } };
};

test('Activity "Busiest day": a dash and "No activity yet" with no activity; the real day otherwise', async () => {
  const { Provider } = await import('react-redux');
  const store = await makeVaultStore();
  const html = (resource: any) => renderToStaticMarkup(React.createElement(Provider, { store }, React.createElement(ActivityWidget, { resource })));
  const stat = (out: string) => out.match(/Busiest day.*?(?=Active days)/s)![0];
  const empty = stat(html(activity([0, 0, 0])));
  assert.match(empty, /—/);
  assert.match(empty, /No activity yet/);
  assert.doesNotMatch(empty, />0</, 'no zero value with a date');
  assert.doesNotMatch(empty, /Dec/, 'no date for a day without activity');
  const busy = stat(html(activity([0, 4, 1])));
  assert.match(busy, />4</);
  assert.match(busy, /11 Dec/);
});

test('Settings categories: "App updates" is desktop-only and not first', () => {
  const web = getVisibleSettingsCategories(false, false, false).map((c) => c.id);
  assert.ok(!web.includes('updates'), 'the browser has no app to update');
  assert.equal(web[0], 'account');
  const desktop = getVisibleSettingsCategories(false, false, true).map((c) => c.id);
  assert.ok(desktop.includes('updates'));
  assert.notEqual(desktop[0], 'updates');
  assert.equal(SETTINGS_CATEGORIES[0].id, 'account');
});

test('Settings opens with focus on the shown section, not the first nav item', () => {
  const dom = new JSDOM(`<div id="panel">${['account', 'appearance', 'bridges', 'devices'].map((id) => `<button data-debug-id="settings-nav-item-${id}">${id}</button>`).join('')}</div>`);
  const panel = dom.window.document.getElementById('panel')!;
  // jsdom has no layout; mark items rendered (desktop sidebar visible) or hidden (phone).
  let rendered = true;
  Object.defineProperty(dom.window.HTMLElement.prototype, 'offsetParent', { get() { return rendered ? this.parentNode : null; }, configurable: true });
  for (const [tab, expected] of [['bridges', 'bridges'], [undefined, 'account'], ['devices', 'devices'], ['workspace', 'bridges']] as const) {
    const item = focusShownSettingsNavItem(panel as any, tab);
    assert.equal(item?.getAttribute('data-debug-id'), `settings-nav-item-${expected}`);
    assert.equal(dom.window.document.activeElement, item, `focus for ${tab ?? 'default'}`);
  }
  (dom.window.document.activeElement as HTMLElement).blur();
  rendered = false;
  assert.equal(focusShownSettingsNavItem(panel as any, 'devices'), null, 'phone: sidebar hidden, default focus kept');
  assert.equal(focusShownSettingsNavItem(null, 'devices'), null);
  // The modal wires it on open and marks the active item.
  const src = fs.readFileSync(path.join(REPO_ROOT, 'src/ui/components/settings/SettingsModal.tsx'), 'utf8');
  assert.match(src, /if \(open\) focusShownSettingsNavItem\(panelRef\.current, initialTab\);/);
  assert.match(src, /aria-current=\{isActive \? 'page' : undefined\}/);
});

test('Settings › Bridges quota line names the plan limit', () => {
  assert.equal(bridgePlanUsageLabel(0, 1), '0 of 1 bridge on your plan');
  assert.equal(bridgePlanUsageLabel(2, 3), '2 of 3 bridges on your plan');
  assert.equal(bridgePlanUsageLabel(4, -1), '4 bridges · unlimited on your plan');
  assert.match(bridgePlanUsageHint(1), /Your plan includes up to 1 bridge\. Bridges over the limit are turned off until you upgrade/);
  assert.match(bridgePlanUsageHint(-1), /no limit/);
});

test('status bar NOR/INS badge carries an explanation', () => {
  for (const [mode, text] of [['normal', /^Normal mode: single-key keyboard shortcuts are on\. Press \? to see them\./], ['insert', /^Insert mode: you are typing in a text field/]] as const) {
    assert.match(shortcutModeHint(mode), text);
    const out = renderToStaticMarkup(shortcutModeModule.render({ compact: false, data: { shortcutMode: mode } } as any) as any);
    assert.ok(out.includes(`title="${shortcutModeHint(mode).replace(/'/g, '&#x27;')}"`), `${mode} tooltip`);
  }
});

test('hosted sign-in pages are titled and branded Ninjy', () => {
  for (const rel of ['auth/flow-ui/index.html', 'auth/login-mock/index.html']) {
    const html = fs.readFileSync(path.join(REPO_ROOT, rel), 'utf8');
    assert.match(html, /<title>Sign in · Ninjy<\/title>/, rel);
    assert.match(html, /aria-label="Ninjy"/, rel);
    const visible = html.replace(/\/\*[\s\S]*?\*\//g, '').replace(/<!--[\s\S]*?-->/g, '');
    assert.doesNotMatch(visible, />\s*Heimdall\s*</, `${rel}: no Heimdall wordmark`);
    assert.doesNotMatch(visible, /Create your Heimdall account/, rel);
  }
});
