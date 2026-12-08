// REQ-VAULT-MEMORIES-1: Unit Tests for Memories UI Zero-Knowledge Encryption, Decryption,
// and Reusable VaultText Integration.
//
// RUN: node --test tests/ui_memories_vault_test.ts

import { keyringFromHex } from './helpers/vaultTestKeyring.ts';
import { installFetchCapture, installWindowShim, lockVaultFully, makeVaultStore, unlockVault } from './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';

import {
  isVaultArmored,
  encryptVaultText,
  decryptVaultText,
  VAULT_ARMOR_PREFIX,
} from '../src/ui/utils/vaultContent.ts';
import {
  encryptMemoryFields,
  decryptMemoryRecord,
} from '../src/ui/utils/vaultMemories.ts';

const TEST_KEY_HEX_RAW = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
const TEST_KEY_HEX = await keyringFromHex(TEST_KEY_HEX_RAW);
const DIFFERENT_KEY_HEX_RAW = 'fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210';
const DIFFERENT_KEY_HEX = await keyringFromHex(DIFFERENT_KEY_HEX_RAW);

// -----------------------------------------------------------------------------
// Test 4: Memory field encryption encrypts title, description, body, evidence when unlocked
// -----------------------------------------------------------------------------

test('encryptMemoryFields encrypts title, description, body, evidence into "vault:v2:7e57000000000001:e1:<base64>" when vault is unlocked', async () => {
  const rawMemoryPayload = {
    title: 'Secret architectural rule: do not call external API directly',
    description: 'Guidelines for secure outbound network calls from agents',
    body: 'Always route requests through internal proxy: http://proxy.internal:8080 with auth token secret_abc',
    evidence: 'Incident response log incident_9981: raw token leaked to stdout',
    type: 'rule',
    status: 'approved',
    agentIds: ['agt_worker1'],
    projectIds: ['proj_secret'],
    bridgeIds: [],
    templateIds: [],
  };

  // 1. Unlocked vault with valid 256-bit key
  const encrypted = await encryptMemoryFields(rawMemoryPayload, TEST_KEY_HEX);

  // Content fields must be armored
  assert.ok(isVaultArmored(encrypted.title), 'Title must be armored');
  assert.ok(isVaultArmored(encrypted.description), 'Description must be armored');
  assert.ok(isVaultArmored(encrypted.body), 'Body must be armored');
  assert.ok(isVaultArmored(encrypted.evidence), 'Evidence must be armored');

  assert.ok(encrypted.title!.startsWith(VAULT_ARMOR_PREFIX));
  assert.ok(encrypted.description!.startsWith(VAULT_ARMOR_PREFIX));
  assert.ok(encrypted.body!.startsWith(VAULT_ARMOR_PREFIX));
  assert.ok(encrypted.evidence!.startsWith(VAULT_ARMOR_PREFIX));

  // Plaintext must not leak into ciphertext
  assert.ok(!encrypted.title!.includes('Secret architectural rule'));
  assert.ok(!encrypted.description!.includes('Guidelines'));
  assert.ok(!encrypted.body!.includes('http://proxy.internal'));
  assert.ok(!encrypted.body!.includes('secret_abc'));
  assert.ok(!encrypted.evidence!.includes('incident_9981'));

  // Metadata / targeting dimensions must remain strictly plaintext
  assert.equal(encrypted.type, 'rule');
  assert.equal(encrypted.status, 'approved');
  assert.deepEqual(encrypted.agentIds, ['agt_worker1']);
  assert.deepEqual(encrypted.projectIds, ['proj_secret']);
  assert.deepEqual(encrypted.bridgeIds, []);
  assert.deepEqual(encrypted.templateIds, []);

  // 2. Locked vault (null key) preserves plaintext
  const unencrypted = await encryptMemoryFields(rawMemoryPayload, null);
  assert.equal(unencrypted.title, rawMemoryPayload.title);
  assert.equal(unencrypted.description, rawMemoryPayload.description);
  assert.equal(unencrypted.body, rawMemoryPayload.body);
  assert.equal(unencrypted.evidence, rawMemoryPayload.evidence);

  // 3. Idempotency: already armored fields must not be double encrypted
  const alreadyArmored = await encryptMemoryFields(encrypted, TEST_KEY_HEX);
  assert.equal(alreadyArmored.title, encrypted.title);
  assert.equal(alreadyArmored.description, encrypted.description);
  assert.equal(alreadyArmored.body, encrypted.body);
  assert.equal(alreadyArmored.evidence, encrypted.evidence);
});

// -----------------------------------------------------------------------------
// Test 5: Full round-trip encryption, decryption, and transformation of Memory records
// -----------------------------------------------------------------------------

test('Full round-trip encryption and decryption of Memory records', async () => {
  const originalTitle = 'Git rebase conflict avoidance pattern';
  const originalDescription = 'Best practices for keeping worker branch in sync';
  const originalBody = 'Run git fetch origin main && git rebase -X theirs carefully before pushing.';
  const originalEvidence = 'Applied in commit abcdef123 during PR validation.';

  const rawMemory = {
    id: 'mem_123456',
    memory_id: 'mem_123456',
    title: originalTitle,
    description: originalDescription,
    body: originalBody,
    evidence: originalEvidence,
    type: 'fact',
    status: 'active',
    owner_user_id: 'usr_admin',
    created_at: '2026-09-25T14:00:00Z',
  };

  // Encrypt fields
  const encryptedMemory = await encryptMemoryFields(rawMemory, TEST_KEY_HEX);
  assert.ok(isVaultArmored(encryptedMemory.title));
  assert.ok(isVaultArmored(encryptedMemory.description));
  assert.ok(isVaultArmored(encryptedMemory.body));
  assert.ok(isVaultArmored(encryptedMemory.evidence));

  // Decrypt with correct key
  const decryptedMemory = await decryptMemoryRecord(encryptedMemory, TEST_KEY_HEX);
  assert.equal(decryptedMemory.title, originalTitle);
  assert.equal(decryptedMemory.description, originalDescription);
  assert.equal(decryptedMemory.body, originalBody);
  assert.equal(decryptedMemory.evidence, originalEvidence);
  assert.equal(decryptedMemory.id, 'mem_123456');
  assert.equal(decryptedMemory.type, 'fact');
  assert.equal(decryptedMemory.status, 'active');

  // Locked vault (null key) leaves armored fields intact
  const lockedMemory = await decryptMemoryRecord(encryptedMemory, null);
  assert.equal(lockedMemory.title, encryptedMemory.title);
  assert.equal(lockedMemory.body, encryptedMemory.body);

  // Decrypt with incorrect key fails gracefully (leaves original armored string or does not throw)
  const wrongKeyMemory = await decryptMemoryRecord(encryptedMemory, DIFFERENT_KEY_HEX);
  assert.equal(wrongKeyMemory.title, encryptedMemory.title);
  assert.equal(wrongKeyMemory.body, encryptedMemory.body);
});

// -----------------------------------------------------------------------------
// Test 6: Partial memory updates encrypt only provided content fields
// -----------------------------------------------------------------------------

test('encryptMemoryFields handles partial payloads with omitted fields', async () => {
  const partialPayload = {
    title: 'Only updating title',
  };

  const encrypted = await encryptMemoryFields(partialPayload, TEST_KEY_HEX);
  assert.ok(isVaultArmored(encrypted.title));
  assert.equal(encrypted.body, undefined);
  assert.equal(encrypted.description, undefined);
  assert.equal(encrypted.evidence, undefined);

  const decrypted = await decryptMemoryRecord(encrypted, TEST_KEY_HEX);
  assert.equal(decrypted.title, 'Only updating title');
  assert.equal(decrypted.body, undefined);
});

test('memory mutations seal all prose or refuse before fetch, but metadata-only changes still work locked', async () => {
  installWindowShim();
  const { memoryApi } = await import('../src/ui/api/endpoints/memory.ts');
  const store = await makeVaultStore();
  const previousFetch = globalThis.fetch;
  const capture = installFetchCapture();
  const text = { title: 'private title', description: 'private description', body: 'private body', evidence: 'private evidence' };
  const audience = { scope: 'project', projectId: 'proj_test', templateId: 'tmpl_reviewer', agentId: 'agt_reviewer' } as const;
  const scoped = { ...text, ...audience };
  const writes = [
    () => store.dispatch(memoryApi.endpoints.createMemory.initiate(scoped)),
    () => store.dispatch(memoryApi.endpoints.proposeMemory.initiate(scoped)),
    () => store.dispatch(memoryApi.endpoints.updateMemory.initiate({ memoryId: 'mem_test', ...scoped })),
    () => store.dispatch(memoryApi.endpoints.approveMemory.initiate({ memoryId: 'mem_test', ...scoped })),
  ];
  try {
    await lockVaultFully(store);
    for (const write of writes) {
      await assert.rejects(write().unwrap(), (error: any) => error?.error === "Unlock the vault to save memory text.");
    }
    assert.equal(capture.requests.length, 0, 'locked plaintext never reaches fetch');

    const key = await unlockVault(store, TEST_KEY_HEX_RAW);
    for (const write of writes) await write().unwrap();
    assert.deepEqual(capture.requests.map(({ method }) => method), ['POST', 'POST', 'PATCH', 'POST']);
    for (const { body } of capture.requests) {
      for (const field of Object.keys(text) as (keyof typeof text)[]) {
        assert.ok(isVaultArmored(body[field]), field);
        assert.equal(await decryptVaultText(body[field], key), text[field]);
      }
      assert.equal(body.scope, 'project');
      assert.equal(body.project_id, 'proj_test');
      assert.equal(body.template_id, 'tmpl_reviewer');
      assert.equal(body.agent_id, 'agt_reviewer');
      assert.equal(body.agent_ids, undefined, 'the plural legacy key never crosses the wire');
    }
    const sealedBody = capture.requests[0].body.body;

    await lockVaultFully(store);
    capture.reset();
    await store.dispatch(memoryApi.endpoints.approveMemory.initiate({ memoryId: 'mem_test' })).unwrap();
    await store.dispatch(memoryApi.endpoints.updateMemory.initiate({ memoryId: 'mem_test', scope: 'global', title: '' })).unwrap();
    await store.dispatch(memoryApi.endpoints.updateMemory.initiate({ memoryId: 'mem_test', body: sealedBody })).unwrap();
    assert.deepEqual(capture.requests.map(({ body }) => body), [{}, { scope: 'global', title: '' }, { body: sealedBody }]);
  } finally {
    await lockVaultFully(store);
    globalThis.fetch = previousFetch;
  }
});

test('memory writes refuse malformed or mixed armor before fetch, with or without the key', async () => {
  installWindowShim();
  const { memoryApi } = await import('../src/ui/api/endpoints/memory.ts');
  const store = await makeVaultStore();
  const previousFetch = globalThis.fetch;
  const capture = installFetchCapture();
  const refusal = (error: any) => error?.error === 'Memory text contains malformed or mixed vault ciphertext.';
  const update = (body: string) => store.dispatch(memoryApi.endpoints.updateMemory.initiate({ memoryId: 'mem_test', body })).unwrap();
  try {
    const key = await unlockVault(store, TEST_KEY_HEX_RAW);
    const sealed = await encryptVaultText('known ciphertext fixture', key);
    const malformed = 'vault:v2:7e57000000000001:e1:YWJj';
    const mixed = sealed + ' private plaintext suffix';
    const trailingWhitespace = sealed + '\n';
    for (const value of [malformed, mixed, trailingWhitespace]) await assert.rejects(update(value), refusal);

    await lockVaultFully(store);
    for (const value of [malformed, mixed, trailingWhitespace]) {
      await assert.rejects(store.dispatch(memoryApi.endpoints.createMemory.initiate({ scope: 'global', title: value })).unwrap(), refusal);
      await assert.rejects(store.dispatch(memoryApi.endpoints.proposeMemory.initiate({ scope: 'global', description: value })).unwrap(), refusal);
      await assert.rejects(update(value), refusal);
      await assert.rejects(store.dispatch(memoryApi.endpoints.approveMemory.initiate({ memoryId: 'mem_test', evidence: value })).unwrap(), refusal);
    }
    assert.equal(capture.requests.length, 0);
    await update(sealed);
    assert.deepEqual(capture.requests.map(({ body }) => body), [{ body: sealed }]);
  } finally {
    await lockVaultFully(store);
    globalThis.fetch = previousFetch;
  }
});
