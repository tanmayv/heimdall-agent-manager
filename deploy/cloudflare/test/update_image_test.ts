// update-image.sh: moves a live Worker to one release's cloud bridge image, reusing the
// live settings and secrets. Runs against fake gh, docker, curl and npx (wrangler)
// executables that record their arguments: nothing reaches GitHub or Cloudflare.
// Every script runs in a new session (detached: setsid), so it never sees a terminal.
// RUN: (cd deploy/cloudflare && node --test test/update_image_test.ts)

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync, type SpawnSyncOptions } from 'node:child_process';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = fileURLToPath(new URL('..', import.meta.url));
const NODE_DIR = process.execPath.replace(/\/[^/]+$/, '');
const SHA = '0d55b817138b10ee2ccdf87d2a49b720af374d23';
const HUB_KEY = 'hubkey-' + 'x'.repeat(40);
const TICKET_KEY = 'B' + 'A'.repeat(86);
const OLD_IMAGE = 'registry.cloudflare.com/acc123/heimdall-remote-bridge:0.5.170';
const NEW_IMAGE = 'registry.cloudflare.com/acc123/heimdall-remote-bridge:0.5.172';

type Fake = { noRun?: boolean; badSum?: boolean; bundle?: string; drain?: string; probe200?: string };

function spawnNoTty(cmd: string, args: string[], opts: SpawnSyncOptions) {
  return spawnSync(cmd, args, { ...opts, detached: true, input: '', encoding: 'utf8' } as SpawnSyncOptions) as ReturnType<typeof spawnSync> & { stdout: string; stderr: string };
}

function bindings(drain: string) {
  const text = (name: string, t: string) => ({ name, text: t, type: 'plain_text' });
  return {
    id: 'ver-1',
    resources: {
      bindings: [
        text('DRAIN_DEADLINE_MS', drain), { name: 'HUB_KEY', type: 'secret_text' },
        text('HUB_SILENCE_LIMIT_MS', '21600000'), text('HUB_TICKET_PUBLIC_KEY', TICKET_KEY),
        text('HUB_URL', 'https://hub.example'), { name: 'STATE_KEY', type: 'secret_text' },
        text('UI_ORIGINS', 'https://app.example'), text('WORKER_ORIGIN', 'https://rb.example.workers.dev'),
      ],
    },
  };
}

function sandbox(fake: Fake = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'heimdall-cf-update-'));
  const bin = join(dir, 'bin');
  mkdirSync(bin);
  const log = join(dir, 'calls.log');
  const image = join(dir, 'image'); // the image the fake container application runs
  writeFileSync(image, OLD_IMAGE);
  writeFileSync(join(dir, 'bindings.json'), JSON.stringify(bindings(fake.drain ?? '30000')));
  const exe = (name: string, body: string) => { writeFileSync(join(bin, name), `#!/bin/sh\nprintf '%s\\n' "${name} $*" >> "${log}"\n${body}`); chmodSync(join(bin, name), 0o755); };
  exe('gh', `case "$*" in
  "api repos/"*"/commits/v0.5.172 "*) echo ${SHA} ;;
  "api "*) echo "HTTP 404: No commit found" >&2; exit 1 ;;
  "run list "*) ${fake.noRun ? 'echo ""' : 'echo 51812316946'} ;;
  "run download "*)
    out=$(printf '%s\\n' "$*" | sed -n 's/.* -D \\([^ ]*\\).*/\\1/p'); mkdir -p "$out"
    printf 'image-bytes' > "$out/remote-bridge-image.tar.gz"
    (cd "$out" && { sha256sum remote-bridge-image.tar.gz 2>/dev/null || shasum -a 256 remote-bridge-image.tar.gz; } > SHA256SUMS)
    ${fake.badSum ? `printf 'tampered' > "$out/remote-bridge-image.tar.gz"` : ':'} ;;
esac
`);
  exe('docker', `case "$1" in
  load) echo "Loaded image: heimdall-remote-bridge:${SHA}" ;;
  run) echo "${fake.bundle ?? `source=${SHA}`}" ;;
esac
`);
  // The probe: 401 without a credential; with one, the code the test asks for (200).
  exe('curl', `if grep -q 'Authorization: Bearer ${HUB_KEY}'; then echo ${fake.probe200 ?? '200'}; else echo 401; fi
`);
  exe('npx', `cfg=$(printf '%s\\n' "$*" | sed -n 's/.*--config \\([^ ]*\\).*/\\1/p')
case "$*" in
  "wrangler containers list --json") printf '[{"id":"a1","name":"heimdall-remote-bridge-staging","image":"x"},{"id":"a0","name":"heimdall-remote-bridge","image":"%s"}]\\n' "$(cat "${image}")" ;;
  "wrangler deployments status "*) echo '{"versions":[{"version_id":"ver-1","percentage":100}]}' ;;
  "wrangler versions view "*) cat "${dir}/bindings.json" ;;
  *"wrangler deploy"*"--dry-run"*) echo "--dry-run: exiting now." ;;
  *"wrangler deploy"*) sed -n 's/.*"image": "\\([^"]*\\)".*/\\1/p' "$cfg" > "${image}" ;;
esac
exit 0
`);
  const hubKeyFile = join(dir, 'hub.key');
  writeFileSync(hubKeyFile, HUB_KEY + '\n');
  const run = (args: string[]) =>
    spawnNoTty('sh', [join(ROOT, 'update-image.sh'), '--version', '0.5.172', '--account', 'acc123',
      '--probe-owner', 'owner1', '--hub-key-file', hubKeyFile, ...args],
    { env: { PATH: `${bin}:${NODE_DIR}:/usr/bin:/bin`, HOME: dir, TMPDIR: dir } });
  const calls = () => (existsSync(log) ? readFileSync(log, 'utf8') : '');
  const workDirs = () => readdirSync(dir).filter((f) => f.startsWith('remote-bridge-image-'));
  return { dir, run, calls, workDirs, image: () => readFileSync(image, 'utf8').trim() };
}

const deploys = (calls: string) => calls.split('\n').filter((l) => l.startsWith('npx wrangler deploy --config'));

test('update-image.sh checks the image, dry-runs, pushes and deploys with the live settings', () => {
  const s = sandbox();
  const r = s.run(['--confirm', 'acc123']);
  assert.equal(r.status, 0, r.stderr + r.stdout);
  const calls = s.calls();
  // The run for the tag's commit, then its artifact.
  assert.match(calls, new RegExp(`gh run list -R tanmayv/heimdall-agent-manager --workflow remote-bridge-image.yml --commit ${SHA} --status success`));
  assert.match(calls, /gh run download 51812316946 .*-n remote-bridge-image-linux-amd64/);
  assert.match(calls, new RegExp(`docker tag heimdall-remote-bridge:${SHA} heimdall-remote-bridge:0.5.172`));
  // Dry run first, then the push, then the deploy: each with the live values, image-only.
  const d = deploys(calls);
  assert.equal(d.length, 2, calls);
  assert.match(d[0], /--dry-run/);
  assert.doesNotMatch(d[1], /--dry-run/);
  for (const line of d) {
    assert.match(line, /--var HUB_URL:https:\/\/hub\.example --var WORKER_ORIGIN:https:\/\/rb\.example\.workers\.dev --var UI_ORIGINS:https:\/\/app\.example --var HUB_TICKET_PUBLIC_KEY:B/);
    assert.match(line, /HUB_SILENCE_LIMIT_MS:21600000/);
  }
  const order = ['npx wrangler deploy --config', 'npx wrangler containers push heimdall-remote-bridge:0.5.172'].map((x) => calls.indexOf(x));
  assert.ok(order[0] >= 0 && order[0] < order[1] && order[1] < calls.lastIndexOf('npx wrangler deploy --config'), calls);
  assert.doesNotMatch(calls, /secret put/, 'secrets kept');
  assert.ok(!calls.includes(HUB_KEY), 'the hub key is never in argv');
  assert.equal(s.image(), NEW_IMAGE);
  assert.match(r.stdout, /now runs registry\.cloudflare\.com\/acc123\/heimdall-remote-bridge:0\.5\.172 \(was .*0\.5\.170\)/);
  assert.match(r.stdout, /rollback: \.\/update-image\.sh --version <previous/);
  assert.deepEqual(s.workDirs(), [], 'download directory removed');
});

test('update-image.sh --dry-run downloads and checks but never pushes or deploys', () => {
  const s = sandbox();
  const r = s.run(['--dry-run']);
  assert.equal(r.status, 0, r.stderr);
  const calls = s.calls();
  assert.doesNotMatch(calls, /containers push/);
  assert.deepEqual(deploys(calls).map((l) => /--dry-run/.test(l)), [true]);
  assert.doesNotMatch(calls, /^curl/m);
  assert.equal(s.image(), OLD_IMAGE);
  assert.match(r.stdout, /dry run: would move heimdall-remote-bridge from .*0\.5\.170 to .*0\.5\.172/);
});

test('update-image.sh stops before any push or deploy when a check fails', () => {
  for (const [fake, why] of [
    [{ noRun: true }, /no successful 'remote-bridge-image\.yml' run .*gh workflow run/],
    [{ badSum: true }, /SHA256SUMS does not match/],
    [{ bundle: 'source=ffffffffffffffffffffffffffffffffffffffff' }, /built from 'source=ffff/],
    [{ drain: '60000' }, /DRAIN_DEADLINE_MS \(60000\) differs/],
  ] as Array<[Fake, RegExp]>) {
    const s = sandbox(fake);
    const r = s.run(['--confirm', 'acc123']);
    assert.notEqual(r.status, 0, JSON.stringify(fake));
    assert.match(r.stderr, why);
    assert.doesNotMatch(s.calls(), /containers push|wrangler deploy --config/, JSON.stringify(fake));
    assert.equal(s.image(), OLD_IMAGE);
    assert.deepEqual(s.workDirs(), [], 'download directory removed');
  }
});

test('update-image.sh refuses bad arguments before calling anything', () => {
  const s = sandbox();
  for (const args of [['--version', '0.5'], ['--version', '0.5.172;rm'], ['--probe-owner', ''], ['--name', 'Bad_Name'], ['--bogus', 'x']]) {
    const r = s.run(args);
    assert.notEqual(r.status, 0, args.join(' '));
  }
  assert.equal(s.calls(), '');
});

test('update-image.sh fails loudly when the hub-key probe does not get 200', () => {
  const s = sandbox({ probe200: '401' });
  const r = s.run(['--confirm', 'acc123']);
  assert.notEqual(r.status, 0);
  assert.match(r.stderr, /probe with the hub key got 401, want 200/);
});
