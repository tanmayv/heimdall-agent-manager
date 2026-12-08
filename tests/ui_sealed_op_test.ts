// Sealed bridge operations (F1): the UI seals what the bridge will act on.
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_sealed_op_test.ts
import { makeVaultStore } from './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';

const { sealBridgeOp } = await import('../src/ui/api/sealedOp.ts');
const { sealPermissionDecision } = await import('../src/ui/api/endpoints/extension.ts');
const { saveBridgeBrowserConfig } = await import('../src/ui/components/browser/browserApi.ts');
const { setActiveVaultKey, decryptVaultCommand } = await import('../src/ui/utils/vaultCrypto.ts');
const { keyringFromHex } = await import('./helpers/vaultTestKeyring.ts');
const { sealLspStart, lspWorkingDir } = await import('../src/ui/lsp/lspSeal.ts');

const BOOT = '0a1b2c3d4e5f60718293a4b5c6d7e8f9';

interface Call { method: string; path: string; body: any }
function serve(routes: Record<string, any>): Call[] {
  const calls: Call[] = [];
  (globalThis as any).fetch = async (input: any, init: any = {}) => {
    const url = String(input).replace(/^.*\/api\/v1/, '');
    const method = init.method ?? 'GET';
    calls.push({ method, path: url, body: init.body ? JSON.parse(init.body) : undefined });
    const answer = routes[`${method} ${url}`];
    if (answer === undefined) return new Response(JSON.stringify({ error: { code: 'not_found', message: 'not found' } }), { status: 404 });
    return new Response(JSON.stringify({ data: answer }), { status: 200 });
  };
  return calls;
}

async function unlocked<T>(body: (key: any) => Promise<T>): Promise<T> {
  const key: any = await keyringFromHex('00112233445566778899aabbccddeeff'.repeat(2));
  setActiveVaultKey(key);
  try { return await body(key); } finally { setActiveVaultKey(null); }
}

test('a sealed op is bound to the bridge, boot, kind and target, and carries its params', async () => {
  await unlocked(async (key) => {
    serve({ 'GET /bridges/brg_1/public-key': { unseal_boot_id: BOOT } });
    const sealed = await sealBridgeOp('brg_1', 'fs_delete', '/home/u/p', { path: 'a.txt', recursive: false }, () => 1_900_000_000_000);
    const doc = JSON.parse(await decryptVaultCommand(sealed, key));
    assert.deepEqual(Object.keys(doc).sort(), ['boot_id', 'bridge_id', 'kind', 'nonce', 'params', 'session_id', 'timestamp']);
    assert.equal(doc.bridge_id, 'brg_1');
    assert.equal(doc.boot_id, BOOT);
    assert.equal(doc.kind, 'fs_delete');
    assert.equal(doc.session_id, '/home/u/p');
    assert.equal(doc.timestamp, 1_900_000_000_000);
    assert.match(doc.nonce, /^[0-9a-f]{32}$/);
    assert.deepEqual(doc.params, { path: 'a.txt', recursive: false });
  });
});

test('sealing refuses a locked device and an offline bridge', async () => {
  serve({});
  await assert.rejects(sealBridgeOp('brg_1', 'browser_config', 'brg_1', {}), /Unlock this device/);
  await unlocked(async () => {
    serve({ 'GET /bridges/brg_1/public-key': { unseal_boot_id: '' } });
    await assert.rejects(sealBridgeOp('brg_1', 'browser_config', 'brg_1', {}), /boot id/);
  });
});

test('a permission decision is sealed for the agent instance bridge', async () => {
  await unlocked(async (key) => {
    serve({ 'GET /agent-instances/inst_1': { agent_instance_id: 'inst_1', bridge_id: 'brg_9' }, 'GET /bridges/brg_9/public-key': { unseal_boot_id: BOOT } });
    const doc = JSON.parse(await decryptVaultCommand(await sealPermissionDecision('inst_1', 'blk_1', 'allow', 'ok'), key));
    assert.equal(doc.bridge_id, 'brg_9');
    assert.equal(doc.kind, 'permission_decision');
    assert.equal(doc.session_id, 'blk_1');
    assert.deepEqual(doc.params, { agent_instance_id: 'inst_1', decision: 'allow', message: 'ok' });
  });
});

test('saving the browser path sends the seal of that path', async () => {
  await unlocked(async (key) => {
    const calls = serve({
      'GET /bridges/brg_1/public-key': { unseal_boot_id: BOOT },
      'PUT /bridges/brg_1/browser': { type: 'browser_config_result', ok: true, configured_binary: '/usr/bin/chromium', resolved_binary: '/usr/bin/chromium', available: true, source: 'configured', problem: '' },
    });
    await saveBridgeBrowserConfig('brg_1', '/usr/bin/chromium');
    const put = calls.find((c) => c.method === 'PUT')!;
    assert.equal(put.body.browser_binary, '/usr/bin/chromium');
    const doc = JSON.parse(await decryptVaultCommand(put.body.sealed_op, key));
    assert.equal(doc.kind, 'browser_config');
    assert.equal(doc.session_id, 'brg_1');
    assert.deepEqual(doc.params, { browser_binary: '/usr/bin/chromium' });
  });
});

test('git panel writes are sealed for the repo root with the values they act on', async () => {
  const { projectVcsApi } = await import('../src/ui/api/endpoints/projectVcs.ts');
  const e = (projectVcsApi as any).endpoints;
  const store = await makeVaultStore();
  await unlocked(async (key) => {
    const calls = serve({
      'GET /bridges/brg_1/public-key': { unseal_boot_id: BOOT },
      'GET /projects/p1/fs?limit=1&bridge_id=brg_1': { ok: true, root: '/home/u/p1' },
      'POST /projects/p1/vcs/stage?bridge_id=brg_1': { ok: true },
      'POST /projects/p1/vcs/commit?bridge_id=brg_1&worktree_path=%2Fhome%2Fu%2Fwt': { ok: true },
      'POST /projects/p1/vcs/sync?bridge_id=brg_1': { ok: true },
    });
    const cases: Array<[any, string, string, string, Record<string, unknown>]> = [
      [e.stageVcsFile.initiate({ projectId: 'p1', bridgeId: 'brg_1', file: 'a.ts' }), '/vcs/stage', 'vcs_stage', '/home/u/p1', { path: 'a.ts' }],
      [e.commitVcs.initiate({ projectId: 'p1', bridgeId: 'brg_1', message: 'fix', worktree_path: '/home/u/wt' }), '/vcs/commit', 'vcs_commit', '/home/u/wt', { message: 'fix', amend: false }],
      [e.syncVcs.initiate({ projectId: 'p1', bridgeId: 'brg_1' }), '/vcs/sync', 'vcs_sync', '/home/u/p1', {}],
    ];
    for (const [thunk, path, kind, root, params] of cases) {
      const res = await store.dispatch(thunk);
      assert.ok(!res?.error, `${kind} errored: ${JSON.stringify(res?.error)}`);
      const post = calls.filter((c) => c.method === 'POST' && c.path.includes(path)).at(-1)!;
      const doc = JSON.parse(await decryptVaultCommand(post.body.sealed_op, key));
      assert.equal(doc.kind, kind);
      assert.equal(doc.session_id, root);
      assert.deepEqual(doc.params, params);
    }
  });
});

test('lsp start seals the server the Hub resolves, bound to the bridge', async () => {
  await unlocked(async (key) => {
    const calls = serve({
      'GET /bridges/brg_1/public-key': { unseal_boot_id: BOOT },
      'GET /bridges/brg_1/lsp-servers/resolve?language=go&path=%2Fw%2Fp%2Fmain.go': {
        config: { cmd: 'gopls', args: 'serve', root_markers: 'go.mod', dir_prefix: '' },
      },
    });
    const sealed = await sealLspStart({ bridgeId: 'brg_1', language: 'go', filePath: '/w/p/main.go', rootPath: '/w/p' });
    const doc = JSON.parse(await decryptVaultCommand(sealed, key));
    assert.equal(doc.kind, 'lsp_start');
    assert.equal(doc.bridge_id, 'brg_1');
    assert.equal(doc.session_id, 'brg_1');
    assert.deepEqual(doc.params, { cmd: 'gopls', args: 'serve', cwd: '/w/p', file_path: '/w/p/main.go', root_markers: 'go.mod' });
    assert.ok(calls.some((c) => c.path.startsWith('/bridges/brg_1/lsp-servers/resolve')));
  });
  await assert.rejects(sealLspStart({ bridgeId: 'brg_1', language: 'go', filePath: '/w/x.go', rootPath: '' }, async () => ({ cmd: 'gopls', args: '', root_markers: '', dir_prefix: '' })), /Unlock this device/);
  assert.equal(lspWorkingDir({ dir_prefix: '/srv' }, '/w/a.go', '/w'), '/srv');
  assert.equal(lspWorkingDir({ dir_prefix: '' }, '/w/a.go', ''), '/w');
});

test('setting a shell port seals the port for that session', async () => {
  await unlocked(async (key) => {
    const { shellsApi } = await import('../src/ui/api/endpoints/shells.ts');
    const calls = serve({
      'GET /bridges/brg_1/public-key': { unseal_boot_id: BOOT },
      'GET /shells/sh_1': { session: { session_id: 'sh_1', bridge_id: 'brg_1' } },
      'POST /shells/sh_1/port': { session: { session_id: 'sh_1', server_port: 8080 } },
    });
    const { configureStore } = await import('@reduxjs/toolkit');
    const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
    const store = configureStore({ reducer: { [heimdallApi.reducerPath]: heimdallApi.reducer }, middleware: (g) => g().concat(heimdallApi.middleware) });
    const out: any = await store.dispatch(shellsApi.endpoints.setShellPort.initiate({ sessionId: 'sh_1', server_port: 8080 }));
    assert.ok(!out.error, JSON.stringify(out.error));
    const post = calls.find((c) => c.method === 'POST')!;
    assert.equal(post.body.server_port, 8080);
    const doc = JSON.parse(await decryptVaultCommand(post.body.sealed_op, key));
    assert.equal(doc.kind, 'shell_set_port');
    assert.equal(doc.session_id, 'sh_1');
    assert.deepEqual(doc.params, { server_port: 8080 });
  });
});
