// C2.4: deploy.sh and teardown.sh refuse without explicit arguments and a matching
// confirmation, pass secrets only on stdin, and select resources by exact name. They
// run against fake `npx` and `podman` executables that record their arguments and
// print what wrangler 4.176.1 prints: nothing reaches Cloudflare. One test runs the
// real wrangler (`deploy.sh --dry-run`, no upload) against the config deploy.sh writes.
// Every script runs in a new session (detached: setsid), so it never sees a terminal.
// RUN: (cd deploy/cloudflare && node --test test/scripts_test.ts)

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync, type SpawnSyncOptions } from 'node:child_process';
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, writeFileSync, existsSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = fileURLToPath(new URL('..', import.meta.url));
const HUB_KEY = 'hubkey-' + 'x'.repeat(40);
const STATE_KEY = 'a'.repeat(64);
const TICKET_KEY = 'B' + 'A'.repeat(86); // shape of a base64url 65-byte P-256 point
const NODE_DIR = process.execPath.replace(/\/[^/]+$/, '');

// What `wrangler containers list --json` and `wrangler containers images list --json`
// print (wrangler-dist/cli.js appsToJsonOutput and listImages): our deployment plus a
// second one whose name has ours as a prefix, which teardown must never touch.
const APPS = [
  { id: '0123456789abcdef0123456789abcdef', name: 'heimdall-remote-bridge', state: 'ready', instances: 0 },
  { id: 'fedcba9876543210fedcba9876543210', name: 'heimdall-remote-bridge-staging', state: 'ready', instances: 0 },
];
const IMAGES = [
  { name: 'heimdall-remote-bridge', tags: ['abc123', 'def456'] },
  { name: 'heimdall-remote-bridge-staging', tags: ['zzz999'] },
];

/** Spawn in a new session with no terminal (detached = setsid). */
function spawnNoTty(cmd: string, args: string[], opts: SpawnSyncOptions) {
  return spawnSync(cmd, args, { ...opts, detached: true, input: '', encoding: 'utf8' } as SpawnSyncOptions) as ReturnType<typeof spawnSync> & { stdout: string; stderr: string };
}

function sandbox(fake: { deleteFails?: 'notfound' | 'other'; listFails?: boolean; deployFails?: boolean } = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'heimdall-cf-scripts-'));
  const bin = join(dir, 'bin');
  mkdirSync(bin);
  const log = join(dir, 'calls.log');
  writeFileSync(join(dir, 'apps.json'), JSON.stringify(APPS, null, 4));
  writeFileSync(join(dir, 'images.json'), JSON.stringify(IMAGES, null, 2));
  // Fake npx: logs argv and the config it was given; `secret put` logs its stdin apart.
  writeFileSync(join(bin, 'npx'), `#!/bin/sh
printf '%s\\n' "npx $*" >> "${log}"
cfg=$(printf '%s\\n' "$*" | sed -n 's/.*--config \\([^ ]*\\).*/\\1/p')
if [ -n "$cfg" ]; then printf 'CFG %s %s\\n' "$(pwd)" "$cfg" >> "${log}.cfg"; cat "$cfg" >> "${log}.cfg"; fi
case "$*" in
  *"secret put"*) printf 'STDIN:%s\\n' "$(cat)" >> "${log}.stdin" ;;
  *"wrangler deploy"*)
    ${fake.deployFails ? `echo "✘ [ERROR] Docker build failed: no space left" ; exit 1 ;;` : `if grep -q 'Dockerfile' "$cfg"; then echo "Image does not exist remotely, pushing: registry.cloudflare.com/acc123/heimdall-remote-bridge:abc123"; fi ;;`}
  "wrangler delete"*)
    ${fake.deleteFails === 'notfound' ? `echo "✘ [ERROR] A request to the Cloudflare API failed. This Worker does not exist on your account. [code: 10007]" >&2; exit 1 ;;`
      : fake.deleteFails === 'other' ? `echo "✘ [ERROR] Authentication error [code: 10000]" >&2; exit 1 ;;` : `echo "Successfully deleted heimdall-remote-bridge" ;;`}
  "wrangler containers list --json") ${fake.listFails ? 'echo "✘ [ERROR] not logged in" >&2; exit 1' : `cat "${dir}/apps.json"`} ;;
  "wrangler containers images list --json") ${fake.listFails ? 'echo "✘ [ERROR] not logged in" >&2; exit 1' : `echo "├ Listing"; echo "│"; cat "${dir}/images.json"`} ;;
esac
exit 0
`);
  chmodSync(join(bin, 'npx'), 0o755);
  writeFileSync(join(bin, 'podman'), `#!/bin/sh\nprintf '%s\\n' "podman $*" >> "${log}"\n`);
  chmodSync(join(bin, 'podman'), 0o755);
  const hubKeyFile = join(dir, 'hub.key');
  const stateKeyFile = join(dir, 'state.key');
  writeFileSync(hubKeyFile, HUB_KEY + '\n');
  writeFileSync(stateKeyFile, STATE_KEY + '\n');
  const imageDir = join(dir, 'image');
  mkdirSync(imageDir);
  writeFileSync(join(imageDir, 'Dockerfile'), 'FROM scratch\n');
  const run = (script: string, args: string[]) =>
    spawnNoTty('sh', [join(ROOT, script), ...args], { env: { PATH: `${bin}:${NODE_DIR}:/usr/bin:/bin`, HOME: dir, TMPDIR: dir } });
  const read = (p: string) => (existsSync(p) ? readFileSync(p, 'utf8') : '');
  return {
    dir, run, hubKeyFile, stateKeyFile, imageDir,
    calls: () => read(log), stdin: () => read(`${log}.stdin`), cfgs: () => read(`${log}.cfg`),
  };
}

function fullArgs(s: ReturnType<typeof sandbox>, extra: string[] = []) {
  return [
    '--account', 'acc123', '--image', 'registry.cloudflare.com/acc123/heimdall-remote-bridge:v1',
    '--hub-url', 'https://hub.example', '--worker-origin', 'https://rb.example.workers.dev',
    '--ui-origins', 'https://app.example', '--ticket-public-key', TICKET_KEY,
    '--hub-key-file', s.hubKeyFile, '--state-key-file', s.stateKeyFile, ...extra,
  ];
}

const leftovers = () => readdirSync(ROOT).filter((f) => f.startsWith('.wrangler-deploy.'));

test('deploy.sh and teardown.sh refuse without --account and confirmation', () => {
  const s = sandbox();
  for (const [script, args] of [
    ['deploy.sh', []],
    ['deploy.sh', ['--account', 'acc123']],
    ['deploy.sh', fullArgs(s).filter((a) => a !== '--account' && a !== 'acc123')],
    ['deploy.sh', fullArgs(s)], // no --confirm and no terminal
    ['deploy.sh', fullArgs(s, ['--confirm', 'other-account'])],
    ['deploy.sh', fullArgs(s, ['--confirm'])], // flag without a value
    ['teardown.sh', []],
    ['teardown.sh', ['--account', 'acc123']], // no terminal
    ['teardown.sh', ['--account', 'acc123', '--confirm', 'acc999']],
  ] as Array<[string, string[]]>) {
    const r = s.run(script, args);
    assert.notEqual(r.status, 0, `${script} ${args.join(' ')}`);
    assert.match(r.stderr, /(required|confirmation|terminal|must|needs a value)/, r.stderr);
  }
  assert.equal(s.calls(), '', 'wrangler never ran');
});

test('deploy.sh validates its inputs before running anything', () => {
  const s = sandbox();
  const bad: Array<[string, string]> = [
    ['--hub-url', 'http://hub.example'],
    ['--hub-url', 'https://hub.example/path'],
    ['--worker-origin', 'rb.example'],
    ['--ui-origins', 'https://app.example,http://evil.example'],
    ['--ui-origins', 'https://app.example --name other'],
    ['--ticket-public-key', 'x --name other'],
    ['--ticket-public-key', 'short'],
    ['--image', 'docker.io/evil:1'],
    ['--image', 'registry.cloudflare.com/acc123/x:1#"'],
    ['--account', 'acc 123'],
  ];
  for (const [flag, value] of bad) {
    const args = fullArgs(s, ['--confirm', 'acc123']);
    args[args.indexOf(flag) + 1] = value;
    const r = s.run('deploy.sh', args);
    assert.notEqual(r.status, 0, `${flag} ${value}`);
  }
  for (const ms of ['30m', '0', '9999', '1800000 --name x']) {
    assert.notEqual(s.run('deploy.sh', fullArgs(s, ['--confirm', 'acc123', '--hub-silence-limit-ms', ms])).status, 0, `--hub-silence-limit-ms ${ms}`);
  }
  for (const name of ['Heimdall', 'a#b', 'x y', '-lead', 'a/b']) {
    assert.notEqual(s.run('deploy.sh', fullArgs(s, ['--confirm', 'acc123', '--name', name])).status, 0, `--name ${name}`);
    assert.notEqual(s.run('teardown.sh', ['--account', 'acc123', '--confirm', 'acc123', '--name', name]).status, 0, `teardown --name ${name}`);
  }
  writeFileSync(s.stateKeyFile, 'not-hex');
  assert.notEqual(s.run('deploy.sh', fullArgs(s, ['--confirm', 'acc123'])).status, 0, 'bad state key');
  writeFileSync(s.stateKeyFile, `${STATE_KEY}\n${STATE_KEY}\n`);
  assert.notEqual(s.run('deploy.sh', fullArgs(s, ['--confirm', 'acc123'])).status, 0, 'two state keys');
  writeFileSync(s.stateKeyFile, STATE_KEY);
  writeFileSync(s.hubKeyFile, 'x'.repeat(31) + '\n'); // 32 bytes with the newline wrangler trims
  assert.notEqual(s.run('deploy.sh', fullArgs(s, ['--confirm', 'acc123'])).status, 0, '31-character hub key');
  assert.equal(s.calls(), '');
});

test('deploy.sh with a confirmed account deploys and passes secrets only on stdin', () => {
  const s = sandbox();
  const r = s.run('deploy.sh', fullArgs(s, ['--confirm', 'acc123']));
  assert.equal(r.status, 0, r.stderr);
  const calls = s.calls();
  assert.match(calls, /npx wrangler deploy --config \.wrangler-deploy\.\d+\.jsonc --var HUB_URL:https:\/\/hub\.example --var WORKER_ORIGIN:https:\/\/rb\.example\.workers\.dev --var UI_ORIGINS:https:\/\/app\.example --var HUB_TICKET_PUBLIC_KEY:B/);
  assert.match(calls, /npx wrangler secret put HUB_KEY/);
  assert.match(calls, /npx wrangler secret put STATE_KEY/);
  assert.ok(!calls.includes(HUB_KEY) && !calls.includes(STATE_KEY), 'secrets never in argv');
  assert.ok(!r.stdout.includes(HUB_KEY) && !r.stdout.includes(STATE_KEY) && !r.stderr.includes(STATE_KEY), 'secrets never printed');
  assert.equal(s.stdin(), `STDIN:${HUB_KEY}\nSTDIN:${STATE_KEY}\n`, 'secrets on stdin');
  // The generated config sits next to wrangler.jsonc (wrangler resolves main from it),
  // pins the image, and is removed afterwards.
  const cfgs = s.cfgs();
  assert.ok(cfgs.includes(`CFG ${ROOT.replace(/\/$/, '')} .wrangler-deploy.`), cfgs.slice(0, 200));
  assert.match(cfgs, /"main": "src\/index\.ts"/);
  assert.match(cfgs, /"image": "registry\.cloudflare\.com\/acc123\/heimdall-remote-bridge:v1"/);
  assert.deepEqual(leftovers(), [], 'generated config removed');
});

test('deploy.sh --keep-secrets deploys the image and leaves the Worker\'s secrets alone', () => {
  const s = sandbox();
  const args = fullArgs(s).filter((a, i, all) => ![a, all[i - 1]].some((x) => x === '--hub-key-file' || x === '--state-key-file'));
  const r = s.run('deploy.sh', [...args, '--keep-secrets', '--confirm', 'acc123']);
  assert.equal(r.status, 0, r.stderr);
  assert.match(s.calls(), /npx wrangler deploy --config/);
  assert.doesNotMatch(s.calls(), /secret put/);
  assert.equal(s.stdin(), '', 'no secret read');
  assert.match(r.stdout, /secrets unchanged/);
  // Key files and --keep-secrets together are refused: which one wins would be a guess.
  const both = s.run('deploy.sh', fullArgs(s, ['--keep-secrets', '--confirm', 'acc123']));
  assert.notEqual(both.status, 0);
  assert.match(both.stderr, /--keep-secrets/);
  assert.deepEqual(leftovers(), [], 'generated config removed');
});

test('deploy.sh --name renames the Worker and its container application', () => {
  const s = sandbox();
  const r = s.run('deploy.sh', fullArgs(s, ['--confirm', 'acc123', '--name', 'rb-staging']));
  assert.equal(r.status, 0, r.stderr);
  const cfg = s.cfgs();
  assert.equal((cfg.match(/"name": "rb-staging"/g) ?? []).length, 2 * 3, 'Worker and container named, in each of the 3 configs');
  assert.ok(!cfg.includes('"name": "heimdall-remote-bridge"'));
});

test('deploy.sh --hub-silence-limit-ms overrides the default only when given', () => {
  const s = sandbox();
  assert.equal(s.run('deploy.sh', fullArgs(s, ['--confirm', 'acc123'])).status, 0);
  assert.ok(!s.calls().includes('HUB_SILENCE_LIMIT_MS'), 'the wrangler.jsonc default applies');
  const r = s.run('deploy.sh', fullArgs(s, ['--confirm', 'acc123', '--hub-silence-limit-ms', '1800000']));
  assert.equal(r.status, 0, r.stderr);
  assert.match(s.calls(), /npx wrangler deploy .*--var HUB_SILENCE_LIMIT_MS:1800000/);
});

test('deploy.sh --image-dir pins the pushed registry tag', () => {
  const s = sandbox();
  const args = fullArgs(s, ['--confirm', 'acc123']);
  args.splice(args.indexOf('--image'), 2, '--image-dir', s.imageDir);
  const r = s.run('deploy.sh', args);
  assert.equal(r.status, 0, r.stderr);
  assert.match(r.stdout, /with image registry\.cloudflare\.com\/acc123\/heimdall-remote-bridge:abc123/);
  assert.equal((s.calls().match(/wrangler deploy/g) ?? []).length, 2, 'build+push, then deploy pinned');
  assert.deepEqual(leftovers(), [], 'config and log removed');
});

test('deploy.sh --image-dir shows wrangler\'s output when the build fails and stops', () => {
  const s = sandbox({ deployFails: true });
  const args = fullArgs(s, ['--confirm', 'acc123']);
  args.splice(args.indexOf('--image'), 2, '--image-dir', s.imageDir);
  const r = s.run('deploy.sh', args);
  assert.notEqual(r.status, 0);
  assert.match(r.stderr, /Docker build failed: no space left/);
  assert.match(r.stderr, /build and push step failed/);
  assert.ok(!s.calls().includes('secret put'), 'no secrets after a failed build');
  assert.deepEqual(leftovers(), []);
});

test('deploy.sh --dry-run builds with the real wrangler against the config it generates', () => {
  if (!existsSync(join(ROOT, 'node_modules/.bin/wrangler'))) return assert.fail('run npm ci first');
  const s = sandbox();
  const r = spawnNoTty('sh', [join(ROOT, 'deploy.sh'), ...fullArgs(s, ['--dry-run'])], {
    env: { ...process.env, WRANGLER_SEND_METRICS: 'false', CI: '1' },
  });
  assert.equal(r.status, 0, `${r.stdout}\n${r.stderr}`);
  assert.match(r.stdout, /--dry-run: exiting now/);
  assert.match(r.stdout, /dry run: heimdall-remote-bridge builds/);
  assert.ok(!r.stdout.includes(STATE_KEY) && !r.stdout.includes(HUB_KEY));
  assert.deepEqual(leftovers(), []);
});

test('teardown.sh deletes the Worker, its container application and every tag of its image, by exact name', () => {
  const s = sandbox();
  const r = s.run('teardown.sh', ['--account', 'acc123', '--confirm', 'acc123']);
  assert.equal(r.status, 0, r.stderr);
  const calls = s.calls();
  assert.match(calls, /npx wrangler delete --name heimdall-remote-bridge --force/);
  assert.match(calls, /npx wrangler containers delete 0123456789abcdef0123456789abcdef\n/);
  assert.match(calls, /npx wrangler containers images delete heimdall-remote-bridge:abc123\n/);
  assert.match(calls, /npx wrangler containers images delete heimdall-remote-bridge:def456\n/);
  // The deployment whose name has ours as a prefix is untouched.
  assert.ok(!calls.includes('fedcba9876543210fedcba9876543210'), 'staging app untouched');
  assert.ok(!calls.includes('staging'), 'staging image untouched');
  assert.match(r.stdout, /removed heimdall-remote-bridge from account acc123/);
});

test('teardown.sh --name selects only that deployment', () => {
  const s = sandbox();
  const r = s.run('teardown.sh', ['--account', 'acc123', '--confirm', 'acc123', '--name', 'heimdall-remote-bridge-staging']);
  assert.equal(r.status, 0, r.stderr);
  const calls = s.calls();
  assert.match(calls, /containers delete fedcba9876543210fedcba9876543210/);
  assert.match(calls, /images delete heimdall-remote-bridge-staging:zzz999/);
  assert.ok(!calls.includes('0123456789abcdef0123456789abcdef') && !calls.includes('heimdall-remote-bridge:abc123'));
});

test('teardown.sh re-run after the Worker is gone still removes the container application and images', () => {
  const s = sandbox({ deleteFails: 'notfound' });
  const r = s.run('teardown.sh', ['--account', 'acc123', '--confirm', 'acc123']);
  assert.equal(r.status, 0, r.stderr);
  assert.match(r.stdout, /already gone/);
  assert.match(s.calls(), /containers delete 0123456789abcdef0123456789abcdef/);
  assert.match(s.calls(), /images delete heimdall-remote-bridge:abc123/);
});

test('teardown.sh continues past a failed Worker delete but exits non-zero', () => {
  const s = sandbox({ deleteFails: 'other' });
  const r = s.run('teardown.sh', ['--account', 'acc123', '--confirm', 'acc123']);
  assert.notEqual(r.status, 0);
  assert.match(r.stderr, /Authentication error/);
  assert.match(r.stderr, /teardown incomplete \(failed: worker\)/);
  assert.match(s.calls(), /containers delete 0123456789abcdef0123456789abcdef/, 'cleanup still ran');
  assert.ok(!r.stdout.includes('removed '));
});

test('teardown.sh fails loudly when it cannot list containers or images', () => {
  const s = sandbox({ listFails: true });
  const r = s.run('teardown.sh', ['--account', 'acc123', '--confirm', 'acc123']);
  assert.notEqual(r.status, 0);
  assert.match(r.stderr, /not logged in/);
  assert.match(r.stderr, /failed: apps images/);
  assert.ok(!r.stdout.includes('removed '));
  assert.ok(!s.calls().includes('containers delete'));
});

test('the podman shim drops --provenance and --load and maps buildx build to podman build', () => {
  const s = sandbox();
  const env = { PATH: `${join(s.dir, 'bin')}:/usr/bin:/bin` };
  const r = spawnNoTty('sh', [join(ROOT, 'scripts/docker-podman'), 'buildx', 'build', '--provenance=false', '--load', '-t', 'img:1', '--platform', 'linux/amd64', '.'], { env });
  assert.equal(r.status, 0, r.stderr);
  assert.equal(s.calls().trim(), 'podman build -t img:1 --platform linux/amd64 .');
  const p = spawnNoTty('sh', [join(ROOT, 'scripts/docker-podman'), 'push', 'img:1'], { env });
  assert.equal(p.status, 0);
  assert.match(s.calls(), /podman push img:1/);
});

test('key files and the generated config are gitignored', () => {
  const r = spawnSync('git', ['check-ignore', 'hub.key', 'state.key', '.wrangler-deploy.123.jsonc', '.wrangler-deploy.123.log'], { cwd: ROOT, encoding: 'utf8' });
  assert.equal(r.status, 0, r.stderr);
  assert.equal(r.stdout.trim().split('\n').length, 4);
});
