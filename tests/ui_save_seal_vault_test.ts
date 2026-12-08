// F6: text that becomes agent instructions (task title/description, agent
// instructions, template persona/instructions) is sealed on save, and a save is
// refused while this account's vault is expected but locked.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_save_seal_vault_test.ts

import { test } from 'node:test';
import assert from 'node:assert/strict';

import { keyringFromHex, TEST_USER_ID } from './helpers/vaultTestKeyring.ts';
import { decryptVaultText, encryptVaultText, isVaultArmored } from '../src/ui/utils/vaultContent.ts';
import { sealValuesForSave, VAULT_SAVE_LOCKED_MESSAGE, VaultSaveBlockedError } from '../src/ui/utils/vaultSaveSeal.ts';

const key = await keyringFromHex('11'.repeat(32));
const base = { encrypt: encryptVaultText, isArmored: isVaultArmored, currentUserId: TEST_USER_ID };

test('unlocked vault: every non-empty plain value is sealed, others kept', async () => {
  const already = await encryptVaultText('kept sealed', key);
  const out = await sealValuesForSave(
    { title: 'Fix login', description: 'Steps to reproduce', persona: '', instructions: undefined, goal: already },
    { ...base, activeKey: key, isUnlocked: true, deviceVault: { status: 'unlocked', userId: TEST_USER_ID } },
  );
  assert.ok(isVaultArmored(out.title!) && isVaultArmored(out.description!));
  assert.equal(await decryptVaultText(out.description!, key), 'Steps to reproduce');
  assert.equal(out.persona, '');
  assert.equal(out.instructions, undefined);
  assert.equal(out.goal, already);
});

test('locked vault: a save that needs sealing is refused with the unlock prompt', async () => {
  await assert.rejects(
    sealValuesForSave({ instructions: 'Be careful' }, { ...base, activeKey: null, isUnlocked: false, deviceVault: { status: 'locked', userId: TEST_USER_ID } }),
    (error: unknown) => error instanceof VaultSaveBlockedError && error.code === 'vault_locked' && error.message === VAULT_SAVE_LOCKED_MESSAGE,
  );
});

test('locked vault: nothing to seal (empty or already sealed) still saves', async () => {
  const sealed = await encryptVaultText('x', key);
  const out = await sealValuesForSave({ title: sealed, description: '' }, { ...base, activeKey: null, isUnlocked: false, deviceVault: { status: 'locked' } });
  assert.deepEqual(out, { title: sealed, description: '' });
});

test('another account key: refused, never sealed under the wrong vault', async () => {
  const foreign = await keyringFromHex('22'.repeat(32), 'usr_other');
  await assert.rejects(
    sealValuesForSave({ title: 'x' }, { ...base, activeKey: foreign, isUnlocked: true, deviceVault: { status: 'unlocked' } }),
    (error: unknown) => error instanceof VaultSaveBlockedError && error.code === 'vault_foreign_key',
  );
});

test('no vault on this account: plain values are saved as typed (lower assurance)', async () => {
  const out = await sealValuesForSave({ title: 'Plain' }, { ...base, activeKey: null, isUnlocked: false, deviceVault: { status: 'unsupported' } });
  assert.deepEqual(out, { title: 'Plain' });
});
