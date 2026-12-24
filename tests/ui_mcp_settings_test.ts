// Settings › Integrations "AI connections": connection instructions for a Hobbyist
// account; an upgrade prompt for a free one, whose existing connections stay
// listed and revocable.
import assert from 'node:assert/strict';
import test from 'node:test';
import React from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import {
  MCP_CLIENT_STEPS, MCP_PLAN_COPY, MCP_UPGRADE_HREF, McpConnectionsView, mcpServerUrl, type McpConnectionsViewProps,
} from '../src/ui/components/settings/McpConnections.tsx';
import { planLimitMessage } from '../src/ui/utils/planLimit.ts';
import { PERMISSIVE_ENTITLEMENTS } from '../src/ui/utils/accountEntitlements.ts';

const URL_ = 'https://hub.example.test/api/v1/mcp';
const ROW = { grant: 'grant_1', client: 'claude.ai', resource: URL_, mode: 'device', scope: 'mcp:chains', created_ms: 1, revoked: false };
const REVOKED = { ...ROW, grant: 'grant_old', client: 'old.client', revoked: true };

function render(over: Partial<McpConnectionsViewProps>): string {
  const props: McpConnectionsViewProps = {
    rows: [], planAllowed: true, url: URL_, busy: '', error: '', workerEnabled: false,
    onDisconnect: () => {}, onWorkerChange: () => {}, onRefreshKeys: () => {}, ...over,
  };
  return renderToStaticMarkup(React.createElement(McpConnectionsView, props));
}
const has = (html: string, id: string) => html.includes(`data-debug-id="${id}"`);

test('Hobbyist: the MCP URL with Copy, client steps and the connection list with Disconnect', () => {
  const html = render({ rows: [ROW, REVOKED] });
  assert.match(html, /data-state="allowed"/);
  assert.ok(has(html, 'settings-mcp-instructions'));
  assert.ok(html.includes(URL_), 'the server URL is shown');
  assert.ok(has(html, 'settings-mcp-url-copy'), 'a Copy button');
  for (const c of MCP_CLIENT_STEPS) assert.ok(has(html, `settings-mcp-tab-${c.value}`), `a ${c.label} tab`);
  // The active tab (Claude) shows its steps; every client's steps name the consent page.
  assert.ok(has(html, 'settings-mcp-steps-claude'));
  assert.ok(html.includes('Add custom connector'));
  for (const c of MCP_CLIENT_STEPS) assert.ok(c.steps.some((s) => s.includes('consent page')), `${c.label} names the consent step`);
  assert.ok(has(html, 'settings-mcp-disconnect-grant_1'), 'Disconnect stays');
  assert.ok(!has(html, 'settings-mcp-disconnect-grant_old'), 'revoked grants are not listed');
  assert.ok(!has(html, 'settings-mcp-plan') && !has(html, 'settings-mcp-upgrade'), 'no plan prompt');
  // Hosted connections keep Refresh decryption keys.
  assert.ok(has(render({ rows: [{ ...ROW, mode: 'hosted' }] }), 'settings-mcp-deliver-keys'));
});

test('Free: an upgrade prompt instead of the instructions; existing connections stay revocable', () => {
  const html = render({ planAllowed: false, rows: [ROW] });
  assert.match(html, /data-state="plan_required"/);
  assert.ok(!has(html, 'settings-mcp-instructions') && !html.includes(URL_), 'no instructions or URL');
  assert.ok(has(html, 'settings-mcp-plan'));
  assert.ok(html.includes(MCP_PLAN_COPY.title) && html.includes('Hobbyist plan'));
  assert.match(html, new RegExp(`<a[^>]*href="${MCP_UPGRADE_HREF}"[^>]*data-debug-id="settings-mcp-upgrade"|<a[^>]*data-debug-id="settings-mcp-upgrade"[^>]*href="${MCP_UPGRADE_HREF}"`), 'an upgrade link');
  assert.ok(has(html, 'settings-mcp-disconnect-grant_1'), 'an existing connection can still be disconnected');
  assert.ok(has(html, 'settings-mcp-worker'), 'its device decryption toggle stays while a connection exists');

  // A free account with no connections: the prompt only.
  const empty = render({ planAllowed: false });
  assert.ok(has(empty, 'settings-mcp-plan') && !has(empty, 'settings-mcp-worker'));
  assert.ok(empty.includes('No active connections.'));
});

test('the MCP URL, the plan-limit copy and permissive entitlements', () => {
  assert.equal(mcpServerUrl('https://hub.example.test/#/settings/integrations'), URL_);
  assert.match(planLimitMessage({ limit: 'mcp_enabled' }), /AI connections are part of the Hobbyist plan/);
  assert.equal(PERMISSIVE_ENTITLEMENTS.mcp_enabled, true);
});
