// The connector consent page: presets and per-area levels map to signed scopes.
import assert from 'node:assert/strict';
import test from 'node:test';
import React from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import { MCP_HOSTED_RECALL_NOTE, McpConsentAccess, McpHostedDecryption, type McpAccessChoice } from '../src/ui/components/devices/McpConsentAccess.tsx';
import { MCP_CAPABILITIES, selectedMcpScopes } from '../src/ui/utils/mcpCapabilities.ts';
import { MCP_AREAS, MCP_CLAIMS_SCOPE, mcpAccessScopes, mcpClientName, mcpCommonLevel, mcpConsentOffer, mcpLevelsAt } from '../src/ui/utils/mcpConsentAccess.ts';

const ALL = ['mcp:chains', ...MCP_CAPABILITIES.map(([scope]) => scope)].join(' ');
const READS = MCP_AREAS.flatMap((area) => area.read);
const offer = mcpConsentOffer(ALL);
const granted = (o: typeof offer, asked: string, c: McpAccessChoice) => selectedMcpScopes(asked, mcpAccessScopes(o, c.preset, c.levels, c.claims));

test('every capability belongs to exactly one area, or is the external agent checkbox', () => {
  const placed = [...MCP_AREAS.flatMap((area) => [...area.read, ...area.write]), MCP_CLAIMS_SCOPE];
  assert.deepEqual([...placed].sort(), MCP_CAPABILITIES.map(([scope]) => scope).sort());
});

test('Read everything grants every read and no write; Read and write grants the whole request', () => {
  const read = granted(offer, ALL, { preset: 'read', levels: {}, claims: true }).split(' ');
  assert.deepEqual([...read].sort(), ['mcp:chains', ...READS].sort());
  assert.ok(!read.some((scope) => /:(write|control|message|claims)$/.test(scope)), read.join(' '));
  assert.equal(granted(offer, ALL, { preset: 'write', levels: {}, claims: false }), ALL);
});

test('by area: Write includes read, Off grants nothing, claims only when ticked', () => {
  const levels = { ...mcpLevelsAt(offer, 'off'), tasks: 'write' as const, knowledge: 'read' as const };
  assert.equal(granted(offer, ALL, { preset: 'custom', levels, claims: false }), 'mcp:chains mcp:tasks:read mcp:tasks:write mcp:topics:read mcp:topics:open');
  assert.equal(granted(offer, ALL, { preset: 'custom', levels: mcpLevelsAt(offer, 'off'), claims: false }), 'mcp:chains');
  assert.ok(granted(offer, ALL, { preset: 'custom', levels, claims: true }).split(' ').includes(MCP_CLAIMS_SCOPE));
  assert.equal(mcpCommonLevel(offer, levels), null);
  for (const level of ['off', 'read', 'write'] as const) assert.equal(mcpCommonLevel(offer, mcpLevelsAt(offer, level)), level);
});

test('a smaller request offers and grants only what was asked', () => {
  const asked = 'mcp:chains mcp:tasks:read mcp:issues:write';
  const small = mcpConsentOffer(asked);
  assert.deepEqual(small.areas.map((area) => [area.id, area.levels]), [['tasks', ['off', 'read']], ['issues', ['off', 'write']]]);
  assert.equal(small.complete, false);
  for (const preset of ['read', 'write'] as const) granted(small, asked, { preset, levels: {}, claims: true });
  assert.equal(granted(small, asked, { preset: 'read', levels: {}, claims: false }), 'mcp:chains mcp:tasks:read');
  assert.equal(granted(small, asked, { preset: 'write', levels: {}, claims: false }), asked);
  const base = mcpConsentOffer('mcp:chains');
  assert.ok(!base.canRead && !base.canWrite && base.areas.length === 0);
});

test('the page shows the area list only for Choose by area, and never says everything for a partial request', () => {
  const render = (o: typeof offer, value: McpAccessChoice) => renderToStaticMarkup(React.createElement(McpConsentAccess, { offer: o, value, disabled: false, onChange: () => {} }));
  const start = render(offer, { preset: 'read', levels: {}, claims: false });
  assert.match(start, /Read everything/);
  assert.doesNotMatch(start, /mcp-consent-areas/);
  const custom = render(offer, { preset: 'custom', levels: mcpLevelsAt(offer, 'read'), claims: true });
  for (const area of MCP_AREAS) assert.ok(custom.includes(`data-debug-id="mcp-consent-area-${area.id}-write"`), area.id);
  assert.match(custom, /Needs Tasks set to Write/);
  const partial = render(mcpConsentOffer('mcp:chains mcp:tasks:read'), { preset: 'read', levels: {}, claims: false });
  assert.doesNotMatch(partial, /everything|mcp-consent-access-write/i);
});

test('the hosted choice says before it is ticked that hosted connections cannot use recall.search (U3)', () => {
  const render = (hosted: boolean) => renderToStaticMarkup(React.createElement(McpHostedDecryption, { hosted, disabled: false, onChange: () => {} }));
  const off = render(false);
  assert.ok(off.includes('data-debug-id="mcp-consent-hosted"'));
  assert.ok(off.includes(MCP_HOSTED_RECALL_NOTE) && /cannot use recall\.search/.test(MCP_HOSTED_RECALL_NOTE));
  assert.doesNotMatch(off, /hosted service can read your results/);
  const on = render(true);
  assert.match(on, /hosted service can read your results/);
  assert.match(on, /cannot use recall\.search/);
});

test('the app is named only by an exact callback host', () => {
  assert.equal(mcpClientName('https://claude.ai/api/mcp/auth_callback').name, 'Claude');
  assert.equal(mcpClientName('https://claude.ai.evil.example/cb').name, 'claude.ai.evil.example');
  assert.equal(mcpClientName('http://127.0.0.1:4321/cb').name, '127.0.0.1:4321');
  assert.equal(mcpClientName('nope').name, 'this app');
});
