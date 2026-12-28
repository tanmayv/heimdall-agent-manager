// Synthetic question-card (messages.read + messages.answer, N9) interoperability
// vector, hosted and device. Never use a real vault. Regenerate only deliberately:
//   node --import ./tests/helpers/vaultEndpointHarness.ts tests/helpers/generateMcpQuestionsFixture.ts
import { writeFileSync } from 'node:fs';
import { FakeHub, newBrowser } from './vaultDirectoryFixture.ts';
import { buildMcpConsent } from '../../src/ui/utils/mcpConsent.ts';

const owner = 'usr_mcp_task_fixture';
// The Odin MCP test harness clock (mcp_task_test_now) is fixed at this instant.
const now = Date.parse('2026-10-31T07:00:00Z');
const hub = new FakeHub(owner);
const identity = await newBrowser(owner);
await hub.genesis(identity);
const chain = await hub.chain();
const request = { owner, client: 'client-task-fixture', redirect: 'https://client.example/callback', resource: 'https://hub.example/api/v1/mcp', scope: 'mcp:chains mcp:tasks:read mcp:tasks:write mcp:chains:message mcp:messages:read', grant: 'grant-task-fixture', family: 'family-task-fixture', revision: 1, expires_ms: now + 300000 };
const hosted = await buildMcpConsent('ticket-task-fixture', request, 'hosted', identity, chain, async run => {
  const bytes = await hub.keyringBytes(identity);
  try { return await run(bytes); } finally { bytes.fill(0); }
}, now);
const workerKeyring = await hub.keyringBytes(identity);
const worker_keyring_hex = Buffer.from(workerKeyring).toString('hex');
workerKeyring.fill(0);
const device = await buildMcpConsent('ticket-task-fixture', request, 'device', identity, chain, async () => { throw new Error('No export'); }, now);
writeFileSync(new URL('../fixtures/mcp_questions_v2.json', import.meta.url), JSON.stringify({ synthetic_fixture: true, now_ms: now, request, directory: hub.dir(), hosted, device, worker_keyring_hex }, null, 2) + '\n');
