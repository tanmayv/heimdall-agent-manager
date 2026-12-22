// fake-worker-state.mjs: the Worker's container state routes for the C3.5 local harness
// (scripts/remote-bridge/local-run.sh). It answers exactly as deploy/cloudflare's
// StateStore (src/core/state.ts) and its route table (README "Routes") do for one owner:
//
//   GET /v1/c/<owner>/state         200 + bytes, X-Heimdall-Generation and
//                                   X-Heimdall-Next-Generation; 404 {error: no_state}
//                                   (with the next-generation header)
//   PUT /v1/c/<owner>/state/<gen>   gen = hi + 1: commit, 200 {generation, repeated: false};
//                                   gen = hi with the same bytes: 200 {repeated: true};
//                                   otherwise 409 {error: generation_conflict, current: hi};
//                                   over 8 MiB: 413 {error: too_large}; bad gen: 400
//   anything else                   401 without the state token, 403 with it
//
// With --hub-key-file (C6.1 made the hub's Enable call the Worker), also the hub's
// destroy and stop control routes, with the hub key, as no-ops that answer
// {state: "stopped"}: in this harness local-run.sh owns the container, and Enable
// (which records the enrolment marker a remote approval needs) runs before the
// container is started. start and status answer 403 (not part of this double).
//
// The token is compared in constant time. No encryption at rest (the real DO seals
// every chunk with a per-owner key): this is a local test double, the bytes stay in
// --dir (cur and prev generations only, like the DO). Every PUT and GET is appended to
// <dir>/events.jsonl with its size and time, which local-run.sh reads for the results.
//
//   node fake-worker-state.mjs --port 18391 --owner <user id> --token-file <file> --dir <dir> [--hub-key-file <file>]
//
// The token file holds the state token (the harness writes it 0600); it is re-read
// on every request so a new start can rotate it as the DO does.
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';

const CAP = 8 * 1024 * 1024;
const args = Object.fromEntries(process.argv.slice(2).reduce((acc, v, i, a) => (i % 2 === 0 ? [...acc, [v.replace(/^--/, ''), a[i + 1]]] : acc), []));
for (const k of ['port', 'owner', 'token-file', 'dir']) if (!args[k]) { console.error(`missing --${k}`); process.exit(2); }
const dir = args.dir;
fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
const metaPath = path.join(dir, 'meta.json');

const meta = () => (fs.existsSync(metaPath) ? JSON.parse(fs.readFileSync(metaPath, 'utf8')) : { hi: 0, cur: 0, prev: 0 });
const saveMeta = (m) => { fs.writeFileSync(`${metaPath}.tmp`, JSON.stringify(m)); fs.renameSync(`${metaPath}.tmp`, metaPath); };
const genFile = (g) => path.join(dir, `gen-${g}.bin`);
const load = (g) => (g > 0 && fs.existsSync(genFile(g)) ? fs.readFileSync(genFile(g)) : null);
const mac = (b) => crypto.createHash('sha256').update(b).digest('hex');
const event = (e) => fs.appendFileSync(path.join(dir, 'events.jsonl'), `${JSON.stringify({ at: new Date().toISOString(), ms: Date.now(), ...e })}\n`);

function authorized(req) {
  const want = Buffer.from(fs.readFileSync(args['token-file'], 'utf8').trim());
  const got = Buffer.from(((req.headers.authorization || '').match(/^Bearer (.+)$/) || [])[1] || '');
  return got.length === want.length && crypto.timingSafeEqual(got, want);
}

function send(res, status, body, headers = {}) {
  const raw = Buffer.isBuffer(body) ? body : Buffer.from(JSON.stringify(body));
  res.writeHead(status, { 'Content-Type': Buffer.isBuffer(body) ? 'application/octet-stream' : 'application/json', 'Content-Length': raw.length, ...headers });
  res.end(raw);
}

const server = http.createServer((req, res) => {
  const chunks = [];
  let size = 0;
  req.on('data', (c) => { size += c.length; if (size <= CAP + 1) chunks.push(c); });
  req.on('end', () => {
    const url = new URL(req.url, 'http://x');
    const base = `/v1/c/${args.owner}/state`;
    if (args['hub-key-file'] && url.pathname.startsWith(`/v1/u/${args.owner}/`)) {
      const want = Buffer.from(fs.readFileSync(args['hub-key-file'], 'utf8').trim());
      const got = Buffer.from(((req.headers.authorization || '').match(/^Bearer (.+)$/) || [])[1] || '');
      if (got.length !== want.length || !crypto.timingSafeEqual(got, want)) return send(res, 401, { error: 'unauthorized' });
      const op = url.pathname.slice(`/v1/u/${args.owner}/`.length);
      event({ op: `hub_${op}`, status: (op === 'destroy' || op === 'stop') && req.method === 'POST' ? 200 : 403 });
      if ((op === 'destroy' || op === 'stop') && req.method === 'POST') return send(res, 200, { state: 'stopped' });
      return send(res, 403, { error: 'forbidden' });
    }
    if (!authorized(req)) return send(res, 401, { error: 'unauthorized' });
    const m = meta();
    const next = String(m.hi + 1);
    if (req.method === 'GET' && url.pathname === base) {
      for (const [g, kind] of [[m.cur, 'normal'], [m.prev, 'fallback']]) {
        const bytes = load(g);
        if (!bytes) continue;
        event({ op: 'get', status: 200, generation: g, kind, bytes: bytes.length });
        return send(res, 200, bytes, { 'X-Heimdall-Generation': String(g), 'X-Heimdall-Next-Generation': next });
      }
      event({ op: 'get', status: 404 });
      return send(res, 404, { error: 'no_state' }, { 'X-Heimdall-Next-Generation': next });
    }
    const put = url.pathname.startsWith(`${base}/`) ? url.pathname.slice(base.length + 1) : null;
    if (req.method === 'PUT' && put !== null) {
      if (size > CAP) { event({ op: 'put', status: 413, bytes: size }); return send(res, 413, { error: 'too_large', cap: CAP }); }
      const gen = /^[1-9][0-9]{0,15}$/.test(put) ? Number(put) : NaN;
      if (!Number.isSafeInteger(gen)) return send(res, 400, { error: 'bad_generation' });
      const body = Buffer.concat(chunks);
      if (gen === m.hi && m.hi > 0) {
        const cur = load(m.hi);
        const repeated = !!cur && mac(cur) === mac(body);
        event({ op: 'put', status: repeated ? 200 : 409, generation: gen, bytes: body.length, repeated });
        return repeated ? send(res, 200, { generation: m.hi, repeated: true }) : send(res, 409, { error: 'generation_conflict', current: m.hi });
      }
      if (gen !== m.hi + 1) { event({ op: 'put', status: 409, generation: gen, bytes: body.length }); return send(res, 409, { error: 'generation_conflict', current: m.hi }); }
      fs.writeFileSync(genFile(gen), body);
      const keep = new Set([gen, m.cur]);
      for (const f of fs.readdirSync(dir)) {
        const g = Number((f.match(/^gen-(\d+)\.bin$/) || [])[1]);
        if (g && !keep.has(g)) fs.rmSync(path.join(dir, f));
      }
      saveMeta({ hi: gen, cur: gen, prev: m.cur });
      event({ op: 'put', status: 200, generation: gen, bytes: body.length, repeated: false });
      return send(res, 200, { generation: gen, repeated: false });
    }
    return send(res, 403, { error: 'forbidden' });
  });
});
server.listen(Number(args.port), '127.0.0.1', () => console.log(`fake worker state server on 127.0.0.1:${args.port} for ${args.owner}`));
