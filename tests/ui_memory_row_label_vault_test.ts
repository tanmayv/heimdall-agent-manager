// Project/agent detail Memory rows showed "[🔒 Encrypted]" with the vault unlocked:
// the row label was clipped to 120 chars BEFORE decryption, which cut the vault
// envelope so it could no longer authenticate. Labels must be decrypted whole and
// clipped after; byte sizes are measured on the decrypted body.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_memory_row_label_vault_test.ts

import { keyringFromHex } from './helpers/vaultTestKeyring.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';

import { encryptVaultText, decryptVaultText, VAULT_LOCKED_MARKER } from '../src/ui/utils/vaultCrypto.ts';
import { maskVaultArmored } from '../src/ui/utils/vaultContent.ts';
import {
  MEMORY_ROW_LABEL_MAX,
  clipMemoryLabel,
  formatMemoryBytes,
  memoryBodyBytes,
  memoryTitle,
} from '../src/ui/components/memory/memoryModel.ts';

const KEY_HEX = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

test('a sealed title longer than the row limit is never clipped before decryption', async () => {
  const key = await keyringFromHex(KEY_HEX);
  const sealed = await encryptVaultText('Prefer jj over git for worktree edits in every task Workdir the bridge creates', key);
  assert.ok(sealed.length > MEMORY_ROW_LABEL_MAX, 'fixture must exceed the row limit');

  // The old bug: clipping first breaks the envelope, so decryption falls back to the marker.
  const clippedFirst = await decryptVaultText(sealed.slice(0, MEMORY_ROW_LABEL_MAX), key).catch(() => VAULT_LOCKED_MARKER);
  assert.notEqual(clippedFirst, 'Prefer jj over git for worktree edits in every task Workdir the bridge creates');

  // The fix: clipMemoryLabel leaves ciphertext whole, so decryption succeeds.
  const label = clipMemoryLabel(memoryTitle({ title: sealed, type: 'habit' }));
  assert.equal(label, sealed);
  assert.equal(clipMemoryLabel(await decryptVaultText(label, key)), 'Prefer jj over git for worktree edits in every task Workdir the bridge creates');
});

test('a sealed body used as the fallback title decrypts whole', async () => {
  const key = await keyringFromHex(KEY_HEX);
  const body = await encryptVaultText('Run odin tests under $HOME, never /tmp.\nSecond line.', key);
  const label = clipMemoryLabel(memoryTitle({ title: '', body, type: 'fact' }));
  assert.equal(label, body);
  assert.equal(await decryptVaultText(label, key), 'Run odin tests under $HOME, never /tmp.\nSecond line.');
});

test('plaintext labels are clipped after decryption', () => {
  const long = 'x'.repeat(300);
  const clipped = clipMemoryLabel(long);
  assert.equal(clipped.length, MEMORY_ROW_LABEL_MAX);
  assert.ok(clipped.endsWith('…'));
  assert.equal(clipMemoryLabel('short'), 'short');
});

test('memory size is the UTF-8 size of the decrypted body, hidden while sealed', async () => {
  const key = await keyringFromHex(KEY_HEX);
  const plain = 'héllo 🔒';
  const sealed = await encryptVaultText(plain, key);
  assert.equal(memoryBodyBytes(plain), new TextEncoder().encode(plain).length);
  assert.equal(memoryBodyBytes(plain), 11);
  assert.equal(memoryBodyBytes(sealed), null);
  assert.equal(memoryBodyBytes(`see ${sealed}`), null);
  assert.equal(memoryBodyBytes(await decryptVaultText(sealed, key)), 11);
  assert.equal(memoryBodyBytes(''), 0);
  assert.ok(maskVaultArmored(sealed) !== sealed);
});

test('formatMemoryBytes', () => {
  assert.equal(formatMemoryBytes(0), '0 B');
  assert.equal(formatMemoryBytes(842), '842 B');
  assert.equal(formatMemoryBytes(1024), '1 KB');
  assert.equal(formatMemoryBytes(3482), '3.4 KB');
  assert.equal(formatMemoryBytes(12 * 1024 + 300), '12 KB');
  assert.equal(formatMemoryBytes(1.25 * 1024 * 1024), '1.3 MB');
});
