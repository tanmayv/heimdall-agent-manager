// Saves of text that becomes agent instructions (task title/description, agent
// instructions, template persona/instructions) are sealed with the account vault.
// While this account's vault is expected but not unlocked, such a save is refused
// instead of sending plain text: the bridge would withhold or fence it anyway.

import { vaultSendBlock, type VaultSendInputs } from './vaultSendGuard.ts';
import type { VaultKeyring } from './vaultCrypto.ts';
import { decryptEmbeddedVaultTokens, encryptVaultText, getActiveVaultKey, isVaultArmored } from './vaultContent.ts';
import { getExpectedUserId } from './expectedUser.ts';

export const VAULT_SAVE_LOCKED_MESSAGE = 'Unlock your vault to save. Your changes are kept.';

export class VaultSaveBlockedError extends Error {
  readonly code: 'vault_locked' | 'vault_foreign_key';
  constructor(code: 'vault_locked' | 'vault_foreign_key', message: string) {
    super(message);
    this.name = 'VaultSaveBlockedError';
    this.code = code;
  }
}

export interface VaultSaveInputs extends Omit<VaultSendInputs, 'activeKey'> {
  activeKey: VaultKeyring | null;
  encrypt: (plaintext: string, key: VaultKeyring) => Promise<string>;
  isArmored: (value: string) => boolean;
}

/**
 * Returns `values` with every non-empty, not-yet-sealed string sealed. Undefined and
 * empty values are kept as they are. Throws VaultSaveBlockedError when a value needs
 * sealing but the vault is not ready; without a vault on this account the values are
 * returned unchanged (documented lower-assurance mode).
 */
export async function sealValuesForSave<K extends string>(
  values: Partial<Record<K, string | undefined>>,
  input: VaultSaveInputs,
): Promise<Partial<Record<K, string | undefined>>> {
  const keys = Object.keys(values) as K[];
  const needsSeal = keys.some(key => {
    const value = values[key];
    return typeof value === 'string' && value.trim() !== '' && !input.isArmored(value);
  });
  if (!needsSeal) return { ...values };
  const blocked = vaultSendBlock(input);
  if (blocked) {
    throw blocked.code === 'vault_foreign_key'
      ? new VaultSaveBlockedError('vault_foreign_key', blocked.message)
      : new VaultSaveBlockedError('vault_locked', VAULT_SAVE_LOCKED_MESSAGE);
  }
  const key = input.activeKey;
  if (!key || !input.isUnlocked) return { ...values };
  const out: Partial<Record<K, string | undefined>> = {};
  for (const name of keys) {
    const value = values[name];
    out[name] = typeof value === 'string' && value.trim() !== '' && !input.isArmored(value)
      ? await input.encrypt(value, key)
      : value;
  }
  return out;
}

/** Redux-state flavour used by the save mutations. */
export async function sealForSaveFromState<K extends string>(
  state: any,
  values: Partial<Record<K, string | undefined>>,
): Promise<Partial<Record<K, string | undefined>>> {
  return sealValuesForSave(values, {
    activeKey: getActiveVaultKey(),
    isUnlocked: Boolean(state?.vault?.isUnlocked),
    currentUserId: getExpectedUserId(),
    deviceVault: state?.deviceVault,
    encrypt: encryptVaultText,
    isArmored: isVaultArmored,
  });
}

/** Opens sealed persona/instructions on an agent or template row for display and editing. */
export async function openAgentProse<T extends Record<string, any>>(row: T): Promise<T> {
  if (!row || typeof row !== 'object') return row;
  const out: Record<string, any> = { ...row };
  for (const key of ['persona', 'instructions']) {
    if (typeof out[key] === 'string' && out[key]) out[key] = await decryptEmbeddedVaultTokens(out[key]);
  }
  return out as T;
}
