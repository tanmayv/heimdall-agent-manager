// REQ-SEARCH-DECRYPT-NO-LOOP-1: the chain-title pre-warm effects (AppShell, Cmd+K
// palette, chain selector) depend on the title cache they write. A title the keyring
// cannot open used to be written back still armored, which changed the cache, re-ran
// the effect and decrypted again, forever: the shell re-rendered in a loop and the tab
// froze ("page not responding") after a reload.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_chain_title_decrypt_loop_test.ts

import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { configureStore } from '@reduxjs/toolkit';
import { keyringFromHex } from './helpers/vaultTestKeyring.ts';
import searchTitleReducer, { selectSearchChains, setBulkChainTitles } from '../src/ui/store/searchTitleSlice.ts';
import {
  batchDecryptTitles,
  chainTitlesToDecrypt,
  decryptChainTitlesOnce,
  type ChainTitleGroup,
  type RawSearchItemInput,
} from '../src/ui/utils/vaultSearch.ts';
import { encryptVaultText, isVaultArmored } from '../src/ui/utils/vaultContent.ts';
import type { VaultKeyring } from '../src/ui/utils/vaultKeyring.ts';

const KEY = await keyringFromHex('0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef');
const OTHER_KEY = await keyringFromHex('abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789');

const MAX_PASSES = 20;

type Pass = (groups: ChainTitleGroup[], cache: Record<string, any>, key: VaultKeyring) => Promise<any[] | null>;

/**
 * Runs the effect the way React does: once, then again every time the title cache it
 * depends on changes, until it stops changing. Returns how many passes decrypted.
 */
async function settle(groups: ChainTitleGroup[], key: VaultKeyring, pass: Pass) {
  const store = configureStore({ reducer: { searchTitle: searchTitleReducer } });
  let decryptPasses = 0;
  for (let i = 0; i < MAX_PASSES; i += 1) {
    const before = selectSearchChains(store.getState());
    const opened = await pass(groups, before, key);
    if (opened === null) break; // nothing to decrypt: the effect returned early
    decryptPasses += 1;
    if (opened.length > 0) store.dispatch(setBulkChainTitles(opened));
    if (selectSearchChains(store.getState()) === before) break; // deps unchanged: no re-run
  }
  return { decryptPasses, chains: selectSearchChains(store.getState()) };
}

const fixedPass: Pass = async (groups, cache, key) => {
  const items = chainTitlesToDecrypt(groups, cache, key);
  if (items.length === 0) return null;
  return decryptChainTitlesOnce(items, key);
};

// The pre-fix effect body, kept to prove the test catches the loop.
const legacyPass: Pass = async (groups, cache, key) => {
  const items: RawSearchItemInput[] = [];
  for (const g of groups) for (const ch of g.chains) {
    const raw = ch.title || '';
    const hit = cache[ch.chainId];
    if (isVaultArmored(raw) && (!hit || !hit.decryptedTitle || isVaultArmored(hit.decryptedTitle))) {
      items.push({ id: ch.chainId, type: 'chain', rawTitle: raw });
    }
  }
  if (items.length === 0) return null;
  return batchDecryptTitles(items, key);
};

async function groupsWithOneUnreadableTitle(): Promise<ChainTitleGroup[]> {
  return [{
    projectId: 'prj_1',
    chains: [
      { chainId: 'tc_ok', title: await encryptVaultText('Readable chain', KEY) },
      { chainId: 'tc_bad', title: await encryptVaultText('Sealed with another key', OTHER_KEY) },
    ],
  }];
}

test('legacy effect never settles when one title cannot be decrypted (the freeze)', async () => {
  const groups = await groupsWithOneUnreadableTitle();
  const { decryptPasses } = await settle(groups, KEY, legacyPass);
  assert.equal(decryptPasses, MAX_PASSES, 'the old effect keeps re-running');
});

test('an unreadable title is tried once per keyring, and the effect settles', async () => {
  const groups = await groupsWithOneUnreadableTitle();
  const { decryptPasses, chains } = await settle(groups, KEY, fixedPass);
  assert.equal(decryptPasses, 1);
  assert.equal(chains.tc_ok?.decryptedTitle, 'Readable chain');
  assert.equal(chains.tc_bad, undefined, 'a failed title is not written back armored');
  // A later render (new groups array, same titles) still has nothing to do.
  assert.deepEqual(chainTitlesToDecrypt([...groups], chains, KEY), []);
});

test('a new keyring or a re-sealed title is tried again', async () => {
  const groups = await groupsWithOneUnreadableTitle();
  await settle(groups, KEY, fixedPass);
  assert.deepEqual(chainTitlesToDecrypt(groups, {}, OTHER_KEY).map((i) => i.id), ['tc_ok', 'tc_bad']);

  const resealed: ChainTitleGroup[] = [{ projectId: 'prj_1', chains: [{ chainId: 'tc_bad', title: await encryptVaultText('Now readable', KEY) }] }];
  const items = chainTitlesToDecrypt(resealed, {}, KEY);
  assert.deepEqual(items.map((i) => i.id), ['tc_bad']);
  const opened = await decryptChainTitlesOnce(items, KEY);
  assert.equal(opened[0]?.decryptedTitle, 'Now readable');
});

test('plaintext and already opened titles are skipped', async () => {
  const armored = await encryptVaultText('Open', KEY);
  const groups: ChainTitleGroup[] = [{ chains: [
    { chainId: 'tc_plain', title: 'Plain title' },
    { chainId: 'tc_open', title: armored },
  ] }];
  assert.deepEqual(chainTitlesToDecrypt(groups, { tc_open: { decryptedTitle: 'Open' } }, KEY), []);
});
