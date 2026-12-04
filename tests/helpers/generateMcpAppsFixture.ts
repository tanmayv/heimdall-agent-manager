// Synthetic apps capability interoperability vectors. Never use a real vault.
// Default: mcp:apps:read without mcp:apps:write (mcp_apps_v2.json).
// `write` argument: mcp:apps:read and mcp:apps:write (mcp_apps_write_v2.json).
import { writeFileSync } from 'node:fs';
import { FakeHub, newBrowser } from './vaultDirectoryFixture.ts';
import { buildMcpConsent } from '../../src/ui/utils/mcpConsent.ts';

const write = process.argv.includes('write');
const owner = 'usr_mcp_task_fixture';
const now = Date.parse('2026-10-31T07:00:00Z');
const hub = new FakeHub(owner);
const identity = await newBrowser(owner);
await hub.genesis(identity);
const chain = await hub.chain();
const request = { owner, client: 'client-task-fixture', redirect: 'https://client.example/callback', resource: 'https://hub.example/api/v1/mcp', scope: 'mcp:chains mcp:tasks:read mcp:tasks:write mcp:agents:read mcp:agents:write mcp:instances:read mcp:instances:control mcp:memories:read mcp:memories:write mcp:projects:read mcp:projects:write mcp:issues:read mcp:issues:write mcp:artifacts:read mcp:artifacts:write mcp:apps:read' + (write ? ' mcp:apps:write' : ''), grant: 'grant-task-fixture', family: 'family-task-fixture', revision: 1, expires_ms: now + 300000 };
const hosted = await buildMcpConsent('ticket-task-fixture', request, 'hosted', identity, chain, async run => {
  const bytes = await hub.keyringBytes(identity);
  try { return await run(bytes); } finally { bytes.fill(0); }
}, now);
const device = await buildMcpConsent('ticket-task-fixture', request, 'device', identity, chain, async () => { throw new Error('No export'); }, now);
writeFileSync(new URL(write ? '../fixtures/mcp_apps_write_v2.json' : '../fixtures/mcp_apps_v2.json', import.meta.url), JSON.stringify({ synthetic_fixture: true, now_ms: now, request, directory: hub.dir(), hosted, device }, null, 2) + '\n');
