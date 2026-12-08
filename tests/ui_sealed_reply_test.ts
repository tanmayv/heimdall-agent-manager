// Sealed bridge replies: listings and repository reads arrive as one vault envelope
// (src/bridge/sealed_reply.odin) and the UI opens them before any view reads them.
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_sealed_reply_test.ts
import { installFetchCapture, installWindowShim, makeVaultStore, unlockVault, lockVaultFully, clearActiveKey } from './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';

const { encryptVaultText } = await import('../src/ui/utils/vaultContent.ts');
const { openSealedReply } = await import('../src/ui/utils/sealedReply.ts');
const { keyringFromHex } = await import('./helpers/vaultTestKeyring.ts');

const KEY_HEX = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
const OTHER_HEX = 'fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210';
const KEY = await keyringFromHex(KEY_HEX);

const cap = installFetchCapture();
installWindowShim();
const { projectFsApi, resolveFsWriteRoot, orchestrateMultiScopeSearch } = await import('../src/ui/api/endpoints/projectFs.ts');
const { projectVcsApi } = await import('../src/ui/api/endpoints/projectVcs.ts');
const { bridgeFsApi } = await import('../src/ui/api/endpoints/bridgeFs.ts');
const q = { subscribe: false, forceRefetch: true };

/** The envelope a bridge sends for `reply`: only routing fields in the clear. */
async function sealedEnvelope(reply: any): Promise<any> {
  return { type: reply.type, command_id: 'cmd_1', ok: reply.ok, error: { code: '', class: '', cause: '', message: '' }, sealed: await encryptVaultText(JSON.stringify(reply), KEY) };
}

const LISTING = { type: 'fs_list_dir_result', command_id: 'cmd_1', ok: true, path: '/home/me/app', root: '/home/me/app', parent: '', entries: [{ name: 'private-plan.md', is_dir: false }] };

test('openSealedReply opens the envelope to the reply it seals', async () => {
  const envelope = await sealedEnvelope(LISTING);
  assert.ok(!JSON.stringify(envelope).includes('private-plan'), 'the envelope names no file in the clear');
  assert.deepEqual(await openSealedReply(envelope, KEY), LISTING);
});

test('openSealedReply passes through replies without a seal (refusals, older bridges)', async () => {
  const refusal = { type: 'fs_list_dir_result', ok: false, error: { cause: 'vault_locked' } };
  assert.equal(await openSealedReply(refusal, KEY), refusal);
  assert.equal(await openSealedReply(null, KEY), null);
});

test('openSealedReply refuses without a key, with the wrong key, or for another reply type', async () => {
  const envelope = await sealedEnvelope(LISTING);
  await clearActiveKey();
  await assert.rejects(openSealedReply(envelope), /Unlock the vault/);
  await assert.rejects(openSealedReply(envelope, await keyringFromHex(OTHER_HEX)));
  await assert.rejects(openSealedReply({ ...envelope, type: 'vcs_log_result' }, KEY), /does not match/);
  await assert.rejects(openSealedReply({ ...envelope, sealed: 'plain' }, KEY), /not sealed/);
});

test('file browser, quick open, text search, write root and bridge listing open sealed replies', async () => {
  const store = await makeVaultStore();
  await unlockVault(store, KEY_HEX);

  cap.setNextResponse(await sealedEnvelope(LISTING));
  const list = await store.dispatch(projectFsApi.endpoints.listProjectDir.initiate({ projectId: 'proj_1', path: '' }, q));
  assert.equal(list.data.entries[0].name, 'private-plan.md');

  cap.setNextResponse(await sealedEnvelope(LISTING));
  assert.equal(await resolveFsWriteRoot({ projectId: 'proj_1' }, 'brg_1'), '/home/me/app', 'sealed writes bind to the root the sealed listing reports');

  cap.setNextResponse(await sealedEnvelope({ type: 'fs_find_files_result', ok: true, root: '/home/me/app', files: [{ path: 'docs/private-plan.md' }] }));
  const found = await store.dispatch(projectFsApi.endpoints.quickOpenProjectFiles.initiate({ projectId: 'proj_1', query: 'plan' }, q));
  assert.equal(found.data.files[0].path, 'docs/private-plan.md');

  // Text search: the envelope hides which files matched; each matched line keeps its own seal.
  const line = await encryptVaultText('the private plan', KEY);
  cap.setNextResponse(await sealedEnvelope({ type: 'fs_grep_result', ok: true, root: '/home/me/app', matches: [{ path: 'docs/private-plan.md', line_number: 3, line }] }));
  const searched = await store.dispatch(projectFsApi.endpoints.searchProjectFiles.initiate({ projectId: 'proj_1', query: 'plan' }, q));
  assert.equal(searched.data.matches[0].path, 'docs/private-plan.md');
  assert.equal(searched.data.matches[0].line, 'the private plan');

  // Search in Files drawer: same envelope through the multi-scope orchestrator.
  cap.setNextResponse(await sealedEnvelope({ type: 'fs_grep_result', ok: true, root: '/home/me/app', matches: [{ path: 'docs/private-plan.md', line_number: 3, column: 5, line }] }));
  const drawer = await orchestrateMultiScopeSearch({ query: 'plan', scopes: [{ id: 'primary', label: 'Project', kind: 'primary', scopeArgs: { projectId: 'proj_1' } }] });
  assert.deepEqual(drawer.errors, []);
  assert.equal(drawer.totalMatches, 1, 'the sealed match is found');
  assert.equal(drawer.matches[0].path, 'docs/private-plan.md');
  assert.equal(drawer.matches[0].line, 'the private plan', 'the matched line is opened for display');

  cap.setNextResponse(await sealedEnvelope({ ...LISTING, root: '/home/me' }));
  const bridgeList = await store.dispatch(bridgeFsApi.endpoints.listBridgeDir.initiate({ bridgeId: 'brg_1' }, q));
  assert.equal(bridgeList.data.entries[0].name, 'private-plan.md');
  await lockVaultFully(store);
});

test('changes, diff and history views open sealed replies', async () => {
  const store = await makeVaultStore();
  await unlockVault(store, KEY_HEX);

  cap.setNextResponse(await sealedEnvelope({ type: 'vcs_files_result', ok: true, files: [{ path: 'private-plan.md', status: 'modified' }] }));
  const files = await store.dispatch(projectVcsApi.endpoints.listVcsFiles.initiate({ projectId: 'proj_1' }, q));
  assert.equal(files.data.files[0].path, 'private-plan.md');

  cap.setNextResponse(await sealedEnvelope({ type: 'vcs_diff_result', ok: true, file: 'a.md', hunks: [{ lines: [{ text: 'private line' }] }] }));
  const diff = await store.dispatch(projectVcsApi.endpoints.getVcsDiff.initiate({ projectId: 'proj_1', file: 'a.md' }, q));
  assert.equal(diff.data.hunks[0].lines[0].text, 'private line');

  cap.setNextResponse(await sealedEnvelope({ type: 'vcs_log_result', ok: true, entries: [{ summary: 'private commit' }] }));
  const log = await store.dispatch(projectVcsApi.endpoints.listVcsLog.initiate({ projectId: 'proj_1' }, q));
  assert.equal(log.data.entries[0].summary, 'private commit');

  // Locked device: the view gets an error, never the envelope as if it were data.
  await clearActiveKey();
  cap.setNextResponse(await sealedEnvelope({ type: 'vcs_log_result', ok: true, entries: [{ summary: 'private commit' }] }));
  const locked = await store.dispatch(projectVcsApi.endpoints.listVcsLog.initiate({ projectId: 'proj_1' }, q));
  assert.match(String(locked.error?.error), /Unlock the vault/);
  await lockVaultFully(store);
});
