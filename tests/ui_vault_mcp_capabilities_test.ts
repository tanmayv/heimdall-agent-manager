import assert from 'node:assert/strict';
import test from 'node:test';
import React from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import { ConnectionPermissions } from '../src/ui/components/settings/McpConnections.tsx';
import { MCP_CAPABILITIES, mcpScopeLabels, validMcpScopes, mcpScopeSubset, mcpConsentVersion, mcpConsentDomain, selectedMcpScopes } from '../src/ui/utils/mcpCapabilities.ts';

test('MCP capabilities are canonical, explicit and versioned without implicit escalation', () => {
  assert.equal(mcpConsentVersion('mcp:chains'), 1);
  const all = ['mcp:chains', ...MCP_CAPABILITIES.map(([scope]) => scope)].join(' ');
  assert.ok(validMcpScopes(all));
  assert.equal(mcpConsentVersion(all), 2);
  assert.notEqual(mcpConsentDomain(1), mcpConsentDomain(2));
  assert.throws(() => mcpConsentDomain(0));
  assert.equal(selectedMcpScopes(all, []), 'mcp:chains');
  assert.equal(selectedMcpScopes(all, ['mcp:artifacts:write', 'mcp:tasks:read']), 'mcp:chains mcp:tasks:read mcp:artifacts:write');
  assert.equal(mcpScopeSubset(all, 'mcp:chains'), false);
  assert.throws(() => selectedMcpScopes('mcp:chains', ['mcp:tasks:write']));
  assert.throws(() => selectedMcpScopes(all, ['mcp:tasks:read', 'mcp:tasks:read']));
  // Apps capabilities are appended: older signed scope strings keep their exact rights.
  assert.equal(selectedMcpScopes(all, ['mcp:apps:write', 'mcp:chains:message', 'mcp:apps:read']), 'mcp:chains mcp:chains:message mcp:apps:read mcp:apps:write');
  assert.ok(validMcpScopes('mcp:chains mcp:artifacts:write mcp:chains:message'));
  assert.equal(validMcpScopes('mcp:chains mcp:apps:read mcp:chains:message'), false);
  assert.equal(mcpScopeSubset('mcp:chains mcp:apps:read', 'mcp:chains mcp:apps:write'), false);
  // Skills capabilities are appended after topics, read and write independent.
  assert.equal(selectedMcpScopes(all, ['mcp:skills:write', 'mcp:topics:read', 'mcp:skills:read']), 'mcp:chains mcp:topics:read mcp:skills:read mcp:skills:write');
  assert.equal(validMcpScopes('mcp:chains mcp:skills:read mcp:topics:write'), false);
  assert.equal(mcpScopeSubset('mcp:chains mcp:skills:read', 'mcp:chains mcp:skills:write'), false);
  assert.deepEqual(mcpScopeLabels('mcp:chains mcp:skills:read mcp:skills:write'), ['Read chains', 'Read skills and their usage', 'Install, disable and pin skills for your agents']);
  for (const bad of ['', 'mcp:tasks:read', 'mcp:chains ', 'mcp:chains  mcp:tasks:read', 'mcp:chains mcp:tasks:read mcp:tasks:read', 'mcp:chains mcp:tasks:write mcp:tasks:read', 'mcp:chains mcp:unknown', 'mcp:chains mcp:messages:write']) {
    assert.equal(validMcpScopes(bad), false, bad);
    assert.equal(mcpConsentVersion(bad), 0, bad);
  }
});

test('AI connection permissions render readable labels and survive unknown or missing scopes', () => {
  assert.deepEqual(mcpScopeLabels('mcp:chains'), ['Read chains']);
  assert.deepEqual(mcpScopeLabels('mcp:chains mcp:tasks:read mcp:issues:write'), ['Read chains', 'Read tasks', 'Manage issues']);
  assert.deepEqual(mcpScopeLabels('mcp:chains mcp:apps:read mcp:apps:write'), ['Read chains', 'Read apps and scripts: status, runs and which secrets are set (never their values)', 'Create and configure apps, start and stop them, and run scripts with plain inputs']);
  assert.deepEqual(mcpScopeLabels('mcp:chains  mcp:legacy:thing mcp:legacy:thing'), ['Read chains', 'mcp:legacy:thing']);
  for (const missing of [undefined, null, '', 42, {}]) assert.deepEqual(mcpScopeLabels(missing), []);
  const html = renderToStaticMarkup(React.createElement(ConnectionPermissions, { grant: 'g1', scope: 'mcp:chains mcp:issues:read mcp:future:scope' }));
  assert.match(html, /Read chains/);
  assert.match(html, /Read issues/);
  assert.match(html, /mcp:future:scope/);
  assert.doesNotMatch(html, /Manage issues/);
  assert.match(renderToStaticMarkup(React.createElement(ConnectionPermissions, { grant: 'g2' })), /doesn(?:'|&#x27;)t report permissions/);
});
