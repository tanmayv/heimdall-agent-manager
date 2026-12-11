import type { VaultKeyring } from './vaultKeyring.ts';
import { isVaultArmored, decryptVaultText, getActiveVaultKey } from './vaultContent.ts';
import type { SearchItem } from '../store/searchTitleSlice.ts';

export const SEARCH_DECRYPT_BATCH_SIZE = 50;

export interface RawSearchItemInput {
  id: string;
  type: 'chain' | 'conversation';
  rawTitle?: string;
  title?: string;
  decryptedTitle?: string;
  projectId?: string;
  status?: string;
  updatedAt?: string;
  [key: string]: any;
}

const yieldEventLoop = (): Promise<void> =>
  new Promise<void>((resolve) => {
    if (typeof setImmediate === 'function') {
      setImmediate(resolve);
    } else {
      setTimeout(resolve, 0);
    }
  });

export async function decryptSearchTitle(
  rawTitle: string,
  activeKey?: VaultKeyring | null,
): Promise<string> {
  if (!rawTitle) return '';
  const resolvedKey = activeKey || getActiveVaultKey();
  if (!resolvedKey || !isVaultArmored(rawTitle)) return rawTitle;
  try {
    return await decryptVaultText(rawTitle, resolvedKey);
  } catch {
    return rawTitle;
  }
}

export async function batchDecryptTitles(
  items: RawSearchItemInput[],
  activeKey?: VaultKeyring | null,
  batchSize: number = SEARCH_DECRYPT_BATCH_SIZE,
): Promise<SearchItem[]> {
  if (!items || items.length === 0) {
    return [];
  }

  const resolvedKey = activeKey || getActiveVaultKey();
  const results: SearchItem[] = [];

  for (let i = 0; i < items.length; i += batchSize) {
    if (i > 0) {
      await yieldEventLoop();
    }
    const chunk = items.slice(i, i + batchSize);
    const decryptedChunk = await Promise.all(
      chunk.map(async (item): Promise<SearchItem> => {
        const rawTitle = String(item.rawTitle ?? item.title ?? '');
        let decryptedTitle = rawTitle;
        if (resolvedKey && isVaultArmored(rawTitle)) {
          try {
            decryptedTitle = await decryptVaultText(rawTitle, resolvedKey);
          } catch {
            decryptedTitle = rawTitle;
          }
        } else if (item.decryptedTitle && !isVaultArmored(item.decryptedTitle)) {
          decryptedTitle = item.decryptedTitle;
        }

        return {
          id: String(item.id),
          type: item.type,
          rawTitle,
          decryptedTitle,
          projectId: item.projectId,
          status: item.status,
          updatedAt: item.updatedAt,
        };
      }),
    );
    results.push(...decryptedChunk);
  }

  return results;
}

// REQ-SEARCH-DECRYPT-NO-LOOP-1: title pre-warm effects (AppShell, Cmd+K palette, chain
// selector) depend on the cached titles they write. A title this keyring cannot open
// used to be written back still armored, which changed the cache, re-ran the effect and
// tried again, forever: a loop that re-rendered the whole shell and froze the tab
// ("page not responding"). Failed titles are now remembered per keyring and per raw
// title, and only titles that actually opened are written, so the effect settles.

/** A chain group as the shell, palette and selector hold it. */
export interface ChainTitleGroup {
  projectId?: string;
  chains: ReadonlyArray<{ chainId: string; title?: string; projectId?: string; status?: string; updatedAt?: string }>;
}

const failedTitleDecrypts = new WeakMap<object, Set<string>>();
const failureKey = (id: string, rawTitle: string) => `${id}\u0000${rawTitle}`;

function failuresFor(key: VaultKeyring): Set<string> {
  let failed = failedTitleDecrypts.get(key as object);
  if (!failed) {
    failed = new Set<string>();
    failedTitleDecrypts.set(key as object, failed);
  }
  return failed;
}

/**
 * Armored chain titles that still need decrypting: not yet open in `cache`, and not
 * already tried and failed with this keyring. A changed raw title (re-sealed) or a new
 * keyring is tried again.
 */
export function chainTitlesToDecrypt(
  groups: ReadonlyArray<ChainTitleGroup>,
  cache: Record<string, Pick<SearchItem, 'decryptedTitle'> | undefined>,
  key: VaultKeyring,
): RawSearchItemInput[] {
  const failed = failedTitleDecrypts.get(key as object);
  const out: RawSearchItemInput[] = [];
  const seen = new Set<string>();
  for (const g of groups || []) {
    for (const ch of g.chains || []) {
      const id = ch.chainId;
      const rawTitle = ch.title || '';
      if (!id || seen.has(id) || !isVaultArmored(rawTitle)) continue;
      const cached = cache[id]?.decryptedTitle;
      if (cached && !isVaultArmored(cached)) continue;
      if (failed?.has(failureKey(id, rawTitle))) continue;
      seen.add(id);
      out.push({ id, type: 'chain', rawTitle, projectId: ch.projectId || g.projectId, status: ch.status, updatedAt: ch.updatedAt });
    }
  }
  return out;
}

/**
 * Decrypts `items` and returns only the titles that opened. Every item that stayed
 * armored is recorded as failed for this keyring, so `chainTitlesToDecrypt` skips it.
 */
export async function decryptChainTitlesOnce(items: RawSearchItemInput[], key: VaultKeyring): Promise<SearchItem[]> {
  const results = await batchDecryptTitles(items, key);
  const failed = failuresFor(key);
  const opened: SearchItem[] = [];
  for (const item of results) {
    if (!item.decryptedTitle || isVaultArmored(item.decryptedTitle)) failed.add(failureKey(item.id, item.rawTitle || ''));
    else opened.push(item);
  }
  return opened;
}
