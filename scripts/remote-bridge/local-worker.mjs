// local-worker.mjs: the REAL cloud Worker logic (deploy/cloudflare/src/core) under node,
// for the C3.5 local harness and the C6.2 Enable ceremony test
// (scripts/remote-bridge/ceremony-e2e.mjs). No Cloudflare and no network install: the
// Worker's core runs against two small adapters, exactly as deploy/cloudflare/src/index.ts
// maps it onto Cloudflare:
//
//   storage     in memory, per owner (the Worker tests' memStorage, atomic transactions);
//               lost when this process exits, like a deleted Durable Object
//   container   podman: one container (--name) started with the env the core builds
//               (HEIMDALL_* only, HEIMDALL_PAIR_* on the enrolment start), the image's
//               entrypoint as PID 1, the harness's keyring seccomp profile and
//               --security-opt label=disable (see local-run.sh)
//
// Every route is the Worker's own handleRequest: the hub's control routes (hub key), the
// container's state routes (state token; chunks sealed with the per-owner STATE_KEY
// subkeys) and POST /v1/enrol (CORS by UI_ORIGINS, the hub-signed ticket, single-use
// nonce, 409 container_active, 401 invalid_ticket).
//
// One deliberate difference: Cloudflare has one public origin (WORKER_ORIGIN) for the
// ticket audience and the container's state URL. Here the hub and the browser reach this
// process on 127.0.0.1 (--worker-origin, the ticket audience, = the origin of the hub's
// HEIMDALL_REMOTE_WORKER_URL), while the container reaches it through
// host.containers.internal (--container-origin, used only for HEIMDALL_STATE_URL).
//
//   node local-worker.mjs --port 18392 --worker-origin http://127.0.0.1:18392 \
//     --container-origin http://host.containers.internal:18392 \
//     --hub-url http://host.containers.internal:18381 --hub-key-file <f> --state-key-file <f> \
//     --ticket-key-file <hub's PKCS#8 PEM> --ui-origins http://127.0.0.1:15173 \
//     --image localhost/heimdall-remote-bridge:c35 --name c35-bridge --seccomp <json> \
//     --run-dir <dir> [--log <events.jsonl>]
//
// --ticket-key-file takes the hub's private key only to derive HUB_TICKET_PUBLIC_KEY (the
// raw public point); nothing else reads it. --ticket-key-file '' leaves the ticket key
// unset, so /v1/enrol answers 500 internal (the test of that mapping). Logs carry method,
// path, Origin and status, never a body, header value or key.
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { realpathSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

import { handleRequest } from '../../deploy/cloudflare/src/core/router.ts';
import { RemoteBridgeCore } from '../../deploy/cloudflare/src/core/bridge.ts';
import { parseStateKey, } from '../../deploy/cloudflare/src/core/crypto.ts';
import { parseOrigins } from '../../deploy/cloudflare/src/core/enrol.ts';
import { importTicketKey, b64urlEncode } from '../../deploy/cloudflare/src/core/ticket.ts';
import { cryptoRandom, DEFAULT_DRAIN_DEADLINE_MS, DEFAULT_HUB_SILENCE_LIMIT_MS } from '../../deploy/cloudflare/src/core/types.ts';
import { memStorage } from '../../deploy/cloudflare/test/helpers.ts';

const run = promisify(execFile);

/** podman, through C35_PODMAN_CONNECTION like lib.sh's pm. */
async function pm(...args) {
  const conn = process.env.C35_PODMAN_CONNECTION;
  return run('podman', conn ? ['-c', conn, ...args] : args, { maxBuffer: 8 * 1024 * 1024 });
}

/** HUB_TICKET_PUBLIC_KEY (b64url raw P-256 point) from the hub's PKCS#8 PEM signing key. */
export function ticketPublicKeyFromPem(pem) {
  const pub = crypto.createPublicKey(crypto.createPrivateKey(pem));
  const jwk = pub.export({ format: 'jwk' });
  const raw = Buffer.concat([Buffer.from([4]), Buffer.from(jwk.x, 'base64url'), Buffer.from(jwk.y, 'base64url')]);
  return b64urlEncode(raw);
}

/** The podman ContainerControl (deploy/cloudflare/src/core/types.ts). */
export function podmanContainer({ name, image, seccomp, runDir, onSettle }) {
  return {
    async running() {
      try {
        const { stdout } = await pm('inspect', '-f', '{{.State.Running}}', name);
        return stdout.trim() === 'true';
      } catch {
        return false;
      }
    },
    async start(envVars) {
      await pm('rm', '-f', '-t', '0', name).catch(() => undefined);
      fs.mkdirSync(runDir, { recursive: true, mode: 0o700 });
      const envFile = path.join(runDir, `worker-start-${crypto.randomBytes(6).toString('hex')}.env`);
      // Per call only, never kept: written 0600 for podman and removed at once.
      fs.writeFileSync(envFile, Object.entries(envVars).map(([k, v]) => `${k}=${v}`).join('\n') + '\n', { mode: 0o600 });
      try {
        await pm('run', '-d', '--name', name, '--security-opt', `seccomp=${seccomp}`, '--security-opt', 'label=disable',
          '--stop-timeout', '30', '--env-file', envFile, image);
      } finally {
        fs.rmSync(envFile, { force: true });
      }
    },
    async signalStop() {
      await pm('kill', '--signal', 'TERM', name).catch(() => undefined);
    },
    async scheduleCheck(afterMs) {
      setTimeout(() => { onSettle?.(); }, afterMs).unref();
    },
    async destroy() {
      await pm('rm', '-f', '-t', '0', name).catch(() => undefined);
    },
  };
}

function arg(argv, key, fallback) {
  const i = argv.indexOf(`--${key}`);
  return i >= 0 && i + 1 < argv.length ? argv[i + 1] : fallback;
}

/** Starts the Worker; resolves with {server, close, cores}. */
export async function startLocalWorker(o) {
  const hubKey = fs.readFileSync(o.hubKeyFile, 'utf8').trim();
  const stateKey = parseStateKey(fs.readFileSync(o.stateKeyFile, 'utf8').trim());
  const ticketKey = o.ticketKeyFile ? await importTicketKey(ticketPublicKeyFromPem(fs.readFileSync(o.ticketKeyFile, 'utf8'))) : null;
  const uiOrigins = parseOrigins(o.uiOrigins ?? '');
  const config = {
    hubKey, hubUrl: o.hubUrl, workerOrigin: o.containerOrigin, stateKey,
    drainDeadlineMs: DEFAULT_DRAIN_DEADLINE_MS, hubSilenceLimitMs: DEFAULT_HUB_SILENCE_LIMIT_MS,
  };
  const cores = new Map();
  const core = (owner) => {
    let c = cores.get(owner);
    if (c) return c;
    const container = podmanContainer({ name: o.name, image: o.image, seccomp: o.seccomp, runDir: o.runDir, onSettle: () => c.settle().catch(() => undefined) });
    c = new RemoteBridgeCore(owner, memStorage(), container, config, cryptoRandom);
    cores.set(owner, c);
    return c;
  };
  const event = (e) => { if (o.log) fs.appendFileSync(o.log, `${JSON.stringify({ at: new Date().toISOString(), ...e })}\n`); };

  const server = http.createServer((req, res) => {
    const chunks = [];
    let size = 0;
    req.on('data', (c) => { size += c.length; if (size <= 8 * 1024 * 1024 + 1) chunks.push(c); });
    req.on('end', async () => {
      const url = new URL(req.url, 'http://local-worker');
      const origin = typeof req.headers.origin === 'string' ? req.headers.origin : null;
      let r;
      try {
        r = await handleRequest(
          req.method, url.pathname, req.headers.authorization ?? null, hubKey,
          async (cap) => (size > cap ? null : new Uint8Array(Buffer.concat(chunks))),
          (owner, op) => core(owner)[op](),
          (owner, op, token, gen, body) => (op === 'get' ? core(owner).stateGet(token) : core(owner).statePut(token, gen, body)),
          { origin, cfg: { hubKey, workerOrigin: o.workerOrigin, uiOrigins, ticketKey, now: Date.now }, call: (ticket, code, salt) => core(ticket.owner).enrol(ticket.nonce, ticket.exp, code, salt) },
        );
      } catch {
        r = { status: 500, body: { error: 'internal' } };
      }
      event({ method: req.method, path: url.pathname.replace(/\/v1\/(u|c)\/[^/]+/, '/v1/$1/<owner>'), origin, status: r.status, error: r.body?.error ?? null });
      const headers = { ...(r.headers ?? {}) };
      if (r.bytes) {
        res.writeHead(r.status, { ...headers, 'content-type': 'application/octet-stream', 'content-length': r.bytes.length });
        res.end(Buffer.from(r.bytes));
      } else {
        const raw = Buffer.from(JSON.stringify(r.body));
        res.writeHead(r.status, { ...headers, 'content-type': 'application/json', 'content-length': raw.length });
        res.end(raw);
      }
    });
  });
  await new Promise((resolve) => server.listen(Number(o.port), '127.0.0.1', resolve));
  return { server, cores, close: () => new Promise((resolve) => server.close(resolve)) };
}

if (process.argv[1] && realpathSync(fileURLToPath(import.meta.url)) === realpathSync(process.argv[1])) {
  const a = process.argv.slice(2);
  const o = {
    port: arg(a, 'port'), workerOrigin: arg(a, 'worker-origin'), containerOrigin: arg(a, 'container-origin'),
    hubUrl: arg(a, 'hub-url'), hubKeyFile: arg(a, 'hub-key-file'), stateKeyFile: arg(a, 'state-key-file'),
    ticketKeyFile: arg(a, 'ticket-key-file', ''), uiOrigins: arg(a, 'ui-origins', ''), image: arg(a, 'image'),
    name: arg(a, 'name', 'c35-bridge'), seccomp: arg(a, 'seccomp'), runDir: arg(a, 'run-dir'), log: arg(a, 'log', ''),
  };
  for (const k of ['port', 'workerOrigin', 'containerOrigin', 'hubUrl', 'hubKeyFile', 'stateKeyFile', 'image', 'seccomp', 'runDir']) {
    if (!o[k]) { console.error(`local-worker: missing --${k.replace(/[A-Z]/g, (m) => `-${m.toLowerCase()}`)}`); process.exit(2); }
  }
  startLocalWorker(o).then(() => console.log(`local worker (deploy/cloudflare core) on 127.0.0.1:${o.port}; ticket key ${o.ticketKeyFile ? 'set' : 'unset'}; UI origins ${o.uiOrigins || '(none)'}`));
}
