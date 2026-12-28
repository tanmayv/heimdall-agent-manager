// U3b stale MCP grants: Settings lists every live connection with its client,
// callback host, mode, created and last-used time and can disconnect several;
// the consent page offers an opt-in (off by default) to revoke the user's other
// connections of the same client after the new one works.
import assert from 'node:assert/strict';
import test from 'node:test';
import React from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import { McpConnectionsView, MCP_BUSY_SELECTED, type McpConnectionsViewProps } from '../src/ui/components/settings/McpConnections.tsx';
import { McpConsentSupersede, type McpConsentSupersedeProps } from '../src/ui/components/devices/McpConsentSupersede.tsx';
import { mcpConnectionTime, mcpModeLabel, mcpSupersedeLabel } from '../src/ui/utils/mcpConnections.ts';

const URL_ = 'https://hub.example.test/api/v1/mcp';
const CLAUDE = 'https://claude.ai/api/mcp/auth_callback';
const DEVICE = { grant: 'g_device', client: 'c1', resource: URL_, mode: 'device', scope: 'mcp:chains', redirect: CLAUDE, created_ms: 1_700_000_000_000, used_ms: 1_700_000_600_000, revoked: false };
const HOSTED = { ...DEVICE, grant: 'g_hosted', client: 'c2', mode: 'hosted', used_ms: 0 };
const OLD = { ...DEVICE, grant: 'g_old', revoked: true };

function settings(over: Partial<McpConnectionsViewProps>): string {
  const props: McpConnectionsViewProps = {
    rows: [DEVICE, HOSTED, OLD], planAllowed: true, url: URL_, busy: '', error: '', workerEnabled: false,
    onDisconnect: () => {}, onWorkerChange: () => {}, onRefreshKeys: () => {}, selected: [], onSelect: () => {}, onDisconnectSelected: () => {}, ...over,
  };
  return renderToStaticMarkup(React.createElement(McpConnectionsView, props));
}
const has = (html: string, id: string) => html.includes(`data-debug-id="${id}"`);
// The disabled attribute of the element carrying a debug id.
function disabled(html: string, id: string): boolean {
  const tag = html.match(new RegExp(`<[^>]*data-debug-id="${id}"[^>]*>`))?.[0] || '';
  return /\sdisabled(=""|\s|>)/.test(tag);
}

test('Settings lists each live connection with client, host, mode, created and last used', () => {
  const html = settings({});
  for (const row of [DEVICE, HOSTED]) {
    assert.ok(has(html, `settings-mcp-connection-${row.grant}`));
    assert.ok(has(html, `settings-mcp-host-${row.grant}`));
  }
  assert.ok(!has(html, 'settings-mcp-connection-g_old'), 'revoked grants are not listed');
  assert.ok(html.includes('Claude') && html.includes('claude.ai'), 'client name and callback host');
  assert.ok(html.includes('Hosted decryption allowed') && html.includes('An approved device decrypts results'), 'both modes');
  assert.ok(html.includes(`Connected ${mcpConnectionTime(DEVICE.created_ms)}`));
  assert.ok(html.includes(`Last used ${mcpConnectionTime(DEVICE.used_ms)}`));
  assert.ok(html.includes('Last used Never'), 'a never-used connection says so');
});

test('Settings: older Hubs without redirect or used_ms still render', () => {
  const html = settings({ rows: [{ grant: 'g', client: 'c', resource: URL_, mode: 'device', created_ms: 1, revoked: false }] });
  assert.ok(has(html, 'settings-mcp-connection-g') && !has(html, 'settings-mcp-host-g'));
  assert.ok(html.includes('AI client') && html.includes('Last used Never'));
  assert.ok(!has(html, 'settings-mcp-disconnect-selected'), 'no bulk control for a single connection');
});

test('Settings: tick several and disconnect them together', () => {
  const none = settings({});
  assert.ok(has(none, 'settings-mcp-select-g_device') && has(none, 'settings-mcp-select-g_hosted'));
  assert.ok(disabled(none, 'settings-mcp-disconnect-selected'), 'nothing ticked: the bulk button is disabled');
  const two = settings({ selected: ['g_device', 'g_hosted', 'g_old'] });
  assert.ok(!disabled(two, 'settings-mcp-disconnect-selected'));
  assert.ok(two.includes('Disconnect 2 selected'), 'revoked or unknown grants are not counted');
  const busy = settings({ selected: ['g_device'], busy: MCP_BUSY_SELECTED });
  assert.ok(disabled(busy, 'settings-mcp-disconnect-g_device'), 'single disconnect waits for the bulk one');
  // Every single-row Disconnect stays.
  assert.ok(has(none, 'settings-mcp-disconnect-g_device') && has(none, 'settings-mcp-disconnect-g_hosted'));
});

function supersede(over: Partial<McpConsentSupersedeProps>): string {
  const props: McpConsentSupersedeProps = { others: [DEVICE, HOSTED], clientName: 'Claude', checked: false, onChange: () => {}, ...over };
  return renderToStaticMarkup(React.createElement(McpConsentSupersede, props));
}

test('Consent: other same-client connections are listed with an opt-in that starts off', () => {
  const html = supersede({});
  assert.ok(has(html, 'mcp-consent-supersede') && has(html, 'mcp-consent-other-g_device') && has(html, 'mcp-consent-other-g_hosted'));
  assert.ok(html.includes(mcpSupersedeLabel(2, 'Claude')));
  assert.equal(mcpSupersedeLabel(2, 'Claude'), 'Revoke my other 2 Claude connections after this one works');
  assert.equal(mcpSupersedeLabel(1, 'ChatGPT'), 'Revoke my other 1 ChatGPT connection after this one works');
  const toggle = html.match(/<input[^>]*data-debug-id="mcp-consent-supersede-toggle"[^>]*>/)?.[0] || '';
  // The class list has `checked:` variants; match the attribute itself.
  assert.ok(toggle && !/\schecked=""/.test(toggle), 'off by default');
  assert.ok(html.includes(mcpModeLabel('hosted')) && html.includes(mcpModeLabel('device')));
  assert.ok(html.includes('until this one signs in successfully'), 'explains when revocation happens');
  const on = supersede({ checked: true }).match(/<input[^>]*data-debug-id="mcp-consent-supersede-toggle"[^>]*>/)?.[0] || '';
  assert.ok(/\schecked=""/.test(on));
});

test('Consent: nothing to offer when there are no other connections', () => {
  assert.equal(supersede({ others: [] }), '');
});
