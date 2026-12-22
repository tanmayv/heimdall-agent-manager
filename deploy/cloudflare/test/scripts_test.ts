// C2.4: deploy.sh and teardown.sh refuse without explicit arguments and a matching
// confirmation, and pass secrets only on stdin. They run against fake `npx` and
// `podman` executables that record their arguments: nothing reaches Cloudflare.
// RUN: (cd deploy/cloudflare && node --test test/scripts_test.ts)

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { chmodSync, mkdtempSync, readFileSync, writeFileSync, existsSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = fileURLToPath(new URL('..', import.meta.url));
const HUB_KEY = 'hubkey-' + 'x'.repeat(40);
const STATE_KEY = 'a'.repeat(64);

function sandbox() {
  const dir = mkdtempSync(join(tmpdir(), 'heimdall-cf-scripts-'));
  const bin = join(dir, 'bin');
  spawnSync('mkdir', ['-p', bin]);
  const log = join(dir, 'calls.log');
  // Fake npx: logs argv; `wrangler deploy` with a Dockerfile image reports a push;
  // `wrangler secret put` logs what it read on stdin separately.
  writeFileSync(join(bin, 'npx'), `#!/bin/sh
printf '%s\\n' "npx $*" >> "${log}"
case "$*" in
  *"secret put"*) printf 'STDIN:%s\\n' "$(cat)" >> "${log}.stdin" ;;
  *"wrangler deploy"*) if grep -q 'Dockerfile' "$(echo "$*" | sed -n 's/.*--config \\([^ ]*\\).*/\\1/p')" 2>/dev/null; then echo "pushing: registry.cloudflare.com/acc123/heimdall-remote-bridge:abc123"; fi ;;
  *"containers list"*) echo "id1 app-heimdall-remote-bridge-remotebridge other" ;;
  *"containers images list"*) echo "registry.cloudflare.com/acc123/heimdall-remote-bridge abc123" ;;
esac
exit 0
`);
  chmodSync(join(bin, 'npx'), 0o755);
  writeFileSync(join(bin, 'podman'), `#!/bin/sh\nprintf '%s\\n' "podman $*" >> "${log}"\n`);
  chmodSync(join(bin, 'podman'), 0o755);
  const hubKeyFile = join(dir, 'hub.key');
  const stateKeyFile = join(dir, 'state.key');
  writeFileSync(hubKeyFile, HUB_KEY);
  writeFileSync(stateKeyFile, STATE_KEY);
  const imageDir = join(dir, 'image');
  spawnSync('mkdir', ['-p', imageDir]);
  writeFileSync(join(imageDir, 'Dockerfile'), 'FROM scratch\n');
  const run = (script: string, args: string[]) =>
    spawnSync('sh', [join(ROOT, script), ...args], {
      env: { PATH: `${bin}:/usr/bin:/bin`, HOME: dir, TMPDIR: dir },
      input: '', encoding: 'utf8',
    });
  const calls = () => (existsSync(log) ? readFileSync(log, 'utf8') : '');
  const stdin = () => (existsSync(`${log}.stdin`) ? readFileSync(`${log}.stdin`, 'utf8') : '');
  return { dir, run, calls, stdin, hubKeyFile, stateKeyFile, imageDir };
}

function fullArgs(s: ReturnType<typeof sandbox>, extra: string[] = []) {
  return [
    '--account', 'acc123', '--image', 'registry.cloudflare.com/acc123/heimdall-remote-bridge:v1',
    '--hub-url', 'https://hub.example', '--worker-origin', 'https://rb.example.workers.dev',
    '--ui-origins', 'https://app.example', '--ticket-public-key', 'BPUBKEY',
    '--hub-key-file', s.hubKeyFile, '--state-key-file', s.stateKeyFile, ...extra,
  ];
}

test('deploy.sh and teardown.sh refuse without --account and confirmation', () => {
  const s = sandbox();
  for (const [script, args] of [
    ['deploy.sh', []],
    ['deploy.sh', ['--account', 'acc123']],
    ['deploy.sh', fullArgs(s).filter((a) => a !== '--account' && a !== 'acc123')],
    ['deploy.sh', fullArgs(s)], // no --confirm and no terminal
    ['deploy.sh', fullArgs(s, ['--confirm', 'other-account'])],
    ['teardown.sh', []],
    ['teardown.sh', ['--account', 'acc123']], // no terminal
    ['teardown.sh', ['--account', 'acc123', '--confirm', 'acc999']],
  ] as Array<[string, string[]]>) {
    const r = s.run(script, args);
    assert.notEqual(r.status, 0, `${script} ${args.join(' ')}`);
    assert.match(r.stderr, /(required|confirmation|terminal|must)/, r.stderr);
  }
  assert.equal(s.calls(), '', 'wrangler never ran');
});

test('deploy.sh validates its inputs before running anything', () => {
  const s = sandbox();
  const bad: Array<[string, string]> = [
    ['--hub-url', 'http://hub.example'],
    ['--worker-origin', 'rb.example'],
  ];
  for (const [flag, value] of bad) {
    const args = fullArgs(s, ['--confirm', 'acc123']);
    args[args.indexOf(flag) + 1] = value;
    assert.notEqual(s.run('deploy.sh', args).status, 0, flag);
  }
  writeFileSync(s.stateKeyFile, 'not-hex');
  assert.notEqual(s.run('deploy.sh', fullArgs(s, ['--confirm', 'acc123'])).status, 0, 'bad state key');
  writeFileSync(s.stateKeyFile, STATE_KEY);
  writeFileSync(s.hubKeyFile, 'short');
  assert.notEqual(s.run('deploy.sh', fullArgs(s, ['--confirm', 'acc123'])).status, 0, 'short hub key');
  assert.equal(s.calls(), '');
});

test('deploy.sh with a confirmed account deploys and passes secrets only on stdin', () => {
  const s = sandbox();
  const r = s.run('deploy.sh', fullArgs(s, ['--confirm', 'acc123']));
  assert.equal(r.status, 0, r.stderr);
  const calls = s.calls();
  assert.match(calls, /npx wrangler deploy --config \S+ --var HUB_URL:https:\/\/hub\.example --var WORKER_ORIGIN:https:\/\/rb\.example\.workers\.dev --var UI_ORIGINS:https:\/\/app\.example --var HUB_TICKET_PUBLIC_KEY:BPUBKEY/);
  assert.match(calls, /npx wrangler secret put HUB_KEY/);
  assert.match(calls, /npx wrangler secret put STATE_KEY/);
  assert.ok(!calls.includes(HUB_KEY) && !calls.includes(STATE_KEY), 'secrets never in argv');
  assert.ok(!r.stdout.includes(HUB_KEY) && !r.stdout.includes(STATE_KEY) && !r.stderr.includes(STATE_KEY), 'secrets never printed');
  assert.equal(s.stdin(), `STDIN:${HUB_KEY}\nSTDIN:${STATE_KEY}\n`, 'secrets on stdin');
});

test('deploy.sh --image-dir pins the pushed registry tag', () => {
  const s = sandbox();
  const args = fullArgs(s, ['--confirm', 'acc123']);
  args.splice(args.indexOf('--image'), 2, '--image-dir', s.imageDir);
  const r = s.run('deploy.sh', args);
  assert.equal(r.status, 0, r.stderr);
  assert.match(r.stdout, /with image registry\.cloudflare\.com\/acc123\/heimdall-remote-bridge:abc123/);
  assert.equal((s.calls().match(/wrangler deploy/g) ?? []).length, 2, 'build+push, then deploy pinned');
});

test('teardown.sh with a confirmed account deletes the Worker, its container app and images', () => {
  const s = sandbox();
  const r = s.run('teardown.sh', ['--account', 'acc123', '--confirm', 'acc123']);
  assert.equal(r.status, 0, r.stderr);
  const calls = s.calls();
  assert.match(calls, /npx wrangler delete --name heimdall-remote-bridge --force/);
  assert.match(calls, /npx wrangler containers delete app-heimdall-remote-bridge-remotebridge/);
  assert.match(calls, /npx wrangler containers images delete registry\.cloudflare\.com\/acc123\/heimdall-remote-bridge:abc123/);
});

test('the podman shim drops --provenance and --load and maps buildx build to podman build', () => {
  const s = sandbox();
  const r = spawnSync('sh', [join(ROOT, 'scripts/docker-podman'), 'buildx', 'build', '--provenance=false', '--load', '-t', 'img:1', '--platform', 'linux/amd64', '.'], {
    env: { PATH: `${join(s.dir, 'bin')}:/usr/bin:/bin` }, encoding: 'utf8',
  });
  assert.equal(r.status, 0, r.stderr);
  assert.equal(s.calls().trim(), 'podman build -t img:1 --platform linux/amd64 .');
  const p = spawnSync('sh', [join(ROOT, 'scripts/docker-podman'), 'push', 'img:1'], { env: { PATH: `${join(s.dir, 'bin')}:/usr/bin:/bin` }, encoding: 'utf8' });
  assert.equal(p.status, 0);
  assert.match(s.calls(), /podman push img:1/);
});
