import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mcpWorkerFixture } from './helpers/mcpWorkerFixture.ts';
import { encryptVaultText } from '../src/ui/utils/vaultContent.ts';
import {
  externalHubBase, externalJoinCommand,
  externalLastSeenText, externalLinkEditError, externalLinkValid, externalRefusalText, isExternalRuntimeStatus, openExternalAgent,
  type ExternalAgentWire,
} from '../src/ui/api/externalAgent.ts';
import { composerRuntimeAction, type ComposerRuntimeInput } from '../src/ui/components/chat/composerRuntimeAction.ts';
import { runtimeStateFromStatus, runtimeStateLabel, runtimeStatusToTone } from '../src/ui/components/ui/patterns/RuntimeChip.tsx';
import { mapAgent } from '../src/ui/api/agentCatalog.ts';

// External agents (docs/plans/external-agents.md): the chat shows where the
// agent works and never offers start, stop or interrupt.
const wire = (over: Partial<ExternalAgentWire> = {}): ExternalAgentWire => ({
  agent_instance_id: 'inst_x', agent_id: 'agt_x', chain_id: 'chain_x', conversation_id: 'conv_x', kind: 'claude_cloud', state: 'attached',
  detached_reason: '', label: 'Cloud', conversation_url: 'https://claude.ai/code/session_a', revision: 1, last_seen_at: '', updated_at: '',
  connection_bound: true, ...over,
});

test('an external agent has no runtime control and reads as External', () => {
  const base: ComposerRuntimeInput = { empty: true, agentInstanceId: 'inst_x', needsStart: false, isStarting: false, runtimeStopping: false, operationBlocksInput: false, runtimeActionBusy: false, isWorking: false };
  assert.equal(composerRuntimeAction({ ...base, external: true }), null);
  assert.equal(composerRuntimeAction({ ...base, external: true, needsStart: true }), null);
  assert.equal(composerRuntimeAction(base), 'stop');
  assert.equal(runtimeStateFromStatus('external'), 'external');
  assert.equal(runtimeStateLabel('external'), 'External');
  assert.equal(runtimeStatusToTone('external'), 'info');
  assert.equal(isExternalRuntimeStatus('EXTERNAL'), true);
  assert.equal(isExternalRuntimeStatus('stopped'), false);
  assert.equal(mapAgent({ agent_instance_id: 'inst_x', runtime_status: 'external' }).status, 'external');
});

test('the link rule matches the Hub: https only, no credentials or spaces', () => {
  assert.equal(externalLinkValid('https://claude.ai/code/session_a'), true);
  for (const bad of ['http://claude.ai/x', 'javascript:alert(1)', 'https://user:pw@claude.ai/x', 'https://claude.ai/a b', 'https://claude.ai/"x', '', 'https://' + 'a'.repeat(2050)]) {
    assert.equal(externalLinkValid(bad), false, bad);
  }
  assert.equal(externalLinkEditError('Cloud', 'https://claude.ai/x'), '');
  assert.match(externalLinkEditError('  ', 'https://claude.ai/x'), /name/);
  assert.match(externalLinkEditError('Cloud', 'http://claude.ai/x'), /https/);
});

test('sealed label and link open with the keyring; locked or unsafe links are not offered', async () => {
  const f = await mcpWorkerFixture(Date.now(), 'mcp:chains mcp:claims');
  const sealed = wire({ label: await encryptVaultText('Day two', f.keyring), conversation_url: await encryptVaultText('https://claude.ai/code/session_b', f.keyring) });
  const opened = await openExternalAgent(sealed, f.keyring);
  assert.equal(opened.label, 'Day two');
  assert.equal(opened.conversation_url, 'https://claude.ai/code/session_b');
  assert.equal(opened.linkUnavailable, false);
  const locked = await openExternalAgent(sealed, null);
  assert.equal(locked.conversation_url, '');
  assert.equal(locked.linkUnavailable, true);
  const unsafe = await openExternalAgent(wire({ conversation_url: 'javascript:alert(1)' }), null);
  assert.equal(unsafe.conversation_url, '');
});

test('refusals and check-ins read as sentences', () => {
  assert.match(externalRefusalText({ code: 'external_runtime' }), /outside Heimdall/);
  assert.match(externalRefusalText({ code: 'conflict', message: 'this external agent still holds a task; the agent finishes it' }), /cancel the task, then detach/);
  assert.match(externalRefusalText({ message: 'revision_conflict' }), /changed/);
  assert.equal(externalRefusalText({ message: 'boom' }), '');
  const now = Date.parse('2026-12-19T12:00:00Z');
  assert.equal(externalLastSeenText('', now), '');
  assert.equal(externalLastSeenText('2026-12-19T11:59:30Z', now), 'Checked in just now');
  assert.equal(externalLastSeenText('2026-12-19T11:57:00Z', now), 'Checked in 3 minutes ago');
  assert.equal(externalLastSeenText('2026-12-19T09:00:00Z', now), 'Checked in 3 hours ago');
});

// Seats (docs/plans/external-agents.md 11.2): the join command carries the
// one-time code in an environment variable and the Hub's own base URL.
test('the join command names the hub and keeps the code out of argv', () => {
  assert.equal(externalHubBase('https://hub.example/chat/inst_x', '/api/v1/health'), 'https://hub.example');
  assert.equal(externalHubBase('https://hub.example/app/', '/preview/api/v1/health'), 'https://hub.example/preview');
  assert.equal(externalHubBase('file:///Applications/Heimdall.app/index.html', '/api/v1/health'), '');
  const code = 'hjc_seat_18f.QUJDREVG-_x';
  assert.equal(externalJoinCommand('https://hub.example', code), `HEIMDALL_JOIN_CODE='${code}' ham-ctl join --hub 'https://hub.example'`);
  assert.equal(externalJoinCommand('', code), `HEIMDALL_JOIN_CODE='${code}' ham-ctl join --hub '<hub-url>'`);
  assert.equal(externalJoinCommand("https://h/it's", code), `HEIMDALL_JOIN_CODE='${code}' ham-ctl join --hub 'https://h/it'\\''s'`);
  // Anything that is not a join code never reaches a shell command.
  assert.equal(externalJoinCommand('https://hub.example', "hjc_x.a'; rm -rf ~"), '');
  assert.equal(externalJoinCommand('https://hub.example', 'hst_seat.abc'), '');
});
