// RC1 seeder (gitignored .run): seal N task documents through the seed approver's
// keyring, the way the browser does, so the cloud bridge's recall feed has content.
//   node --import ./tests/helpers/vaultEndpointHarness.ts seed-recall.mjs --api URL --key FILE --n N [--chain ID]
import { openSeedApprover } from '../../local-runtime/approver.mjs';
import { importKeyring } from '../../../src/ui/utils/vaultKeyring.ts';
import { encryptVaultText } from '../../../src/ui/utils/vaultCrypto.ts';
import { hubLogin, sessionHeaders } from '../../../tests/e2e/hubOidc.mjs';

const a = {}; const argv = process.argv.slice(2);
for (let i = 0; i < argv.length; i += 2) a[argv[i].replace(/^--/, '')] = argv[i + 1];
const api = a.api; const n = Number(a.n || 1000);
const session = await hubLogin(api, '');
async function http(method, p, body) {
  const res = await fetch(`${api}${p}`, { method, headers: { ...sessionHeaders(session, process.env.HEIMDALL_LOCAL_UI_ORIGIN || api), 'Content-Type': 'application/json' }, body: JSON.stringify(body) });
  const raw = await res.text(); let j = null; try { j = JSON.parse(raw); } catch {}
  if (res.status >= 300) throw new Error(`${method} ${p} ${res.status} ${raw.slice(0, 300)}`);
  return j?.data;
}
const ap = await openSeedApprover({ api, key: a.key });
const kr = await importKeyring(Uint8Array.from(ap.keyringBytes), ap.userId);
const words = 'migration index rollback lease vault bridge recall cursor embedding wake container durable object worker sqlite fts5 token budget prompt hub owner device keyring sealed envelope handoff review decision dead end gotcha build link nats curl static podman seccomp keyring selinux label restore drain snapshot quota plan cost latency throughput'.split(' ');
const para = (i, len) => Array.from({ length: len }, (_, k) => words[(i * 7 + k * 13 + (k * k) % 11) % words.length]).join(' ');
let chainId = a.chain;
if (!chainId) {
  const c = await http('POST', '/api/v1/task-chains', { title: await encryptVaultText('RC1 recall seed', kr), description: await encryptVaultText('Seeded documents for the RC1 measurement', kr), kind: 'mixed_work' });
  chainId = c?.chain_id ?? c?.id ?? c?.chain?.chain_id;
  console.error('chain', chainId);
}
let agentId = a.agent;
if (!agentId) {
  const g = await http('POST', '/api/v1/agents', { name: await encryptVaultText('RC1 seed worker', kr), slug: `rc1-seed-${Date.now()}`, instructions: await encryptVaultText('Synthetic', kr) });
  agentId = g?.agent_id ?? g?.id ?? g?.agent?.agent_id;
  console.error('agent', agentId, agentId ? '' : JSON.stringify(g).slice(0, 300));
}
const t0 = Date.now(); let done = 0;
const conc = Number(a.conc || 16); let next = 0;
async function one() {
  while (next < n) {
    const i = next++ + Number(a.offset || 0);
    const title = `Task ${i}: ${para(i, 6)}`;
    const description = `${para(i, 120)}. Unique marker rc1seed${i}. ${para(i + 3, 80)}.`;
    for (let r = 0; ; r++) { try { await http('POST', `/api/v1/task-chains/${chainId}/tasks`, { title: await encryptVaultText(title, kr), description: await encryptVaultText(description, kr), assignee: agentId }); break; } catch (e) { if (r >= 5 || !String(e).includes(' 409 ')) throw e; await new Promise((ok) => setTimeout(ok, 500)); } }
    if (++done % 250 === 0) console.error(`seeded ${done}/${n} in ${Date.now() - t0} ms`);
  }
}
await Promise.all(Array.from({ length: conc }, one));
console.log(JSON.stringify({ chainId, agentId, n: done, ms: Date.now() - t0 }));
ap.keyringBytes.fill(0);
