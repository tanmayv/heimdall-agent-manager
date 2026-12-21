// Zero-knowledge vault transformers for catalog skills, modelled on vaultMemories.ts
// (docs/plans/skills-catalog-and-usage.md §1.4, §3.2, §6.7).
//
// A skill's slug is plaintext on the Hub; title, description, body and files are
// whole vault envelopes. `files` travels as ONE sealed JSON string of SkillFile[]
// ('' when the revision has no extra files). Nothing leaves the browser unsealed:
// a write with new plaintext and no key is refused before any request is made.

import type { SkillFile } from '../api/skillCatalog.ts';
import type { VaultKeyring } from './vaultKeyring.ts';
import { decryptVaultText, encryptVaultText, getActiveVaultKey, isVaultArmored } from './vaultContent.ts';
import { parseVaultEnvelope } from './vaultCrypto.ts';

/** The sealed text fields of a skill revision, in wire order. */
export const SKILL_SEALED_FIELDS = ['title', 'description', 'body', 'files'] as const;
export type SkillSealedField = (typeof SKILL_SEALED_FIELDS)[number];

export type SkillSealedText = { title: string; description: string; body: string; files: string };

/** The message every save path shows while the vault is locked. */
export const SKILL_VAULT_LOCKED_MESSAGE = 'Unlock the vault to save this skill. Its text is sealed in this browser before it is sent.';

export class SkillVaultLockedError extends Error {
  constructor() {
    super(SKILL_VAULT_LOCKED_MESSAGE);
    this.name = 'SkillVaultLockedError';
  }
}

/** Serialise extra files for the wire. No files is '' (the Hub stores an empty field). */
export function serializeSkillFiles(files: readonly SkillFile[] | null | undefined): string {
  const list = (files || []).filter((file) => file && file.path);
  if (list.length === 0) return '';
  return JSON.stringify(list.map((file) => ({ path: String(file.path), content: String(file.content ?? '') })));
}

/**
 * Parse a DECRYPTED files field. Returns null while the value is still sealed (vault
 * locked) so callers can show the locked state instead of "no files"; malformed JSON
 * is treated as no files rather than crashing the detail page.
 */
export function parseSkillFiles(value: string | null | undefined): SkillFile[] | null {
  const raw = String(value ?? '').trim();
  if (!raw) return [];
  if (isVaultArmored(raw)) return null;
  try {
    const parsed = JSON.parse(raw);
    if (!Array.isArray(parsed)) return [];
    return parsed
      .filter((item) => item && typeof item.path === 'string')
      .map((item) => ({ path: String(item.path), content: typeof item.content === 'string' ? item.content : '' }));
  } catch {
    return [];
  }
}

/**
 * Seal every non-empty plaintext field. Mirrors `sealMemoryWrite`: an already-armored
 * value passes through only when it is one canonical envelope, and any new plaintext
 * needs the unlocked vault's key. Empty fields stay '' (the Hub accepts them unsealed).
 */
export async function sealSkillText<T extends Partial<SkillSealedText>>(
  payload: T,
  unlocked: boolean,
  activeKey?: VaultKeyring | null,
): Promise<T> {
  let needsKey = false;
  for (const field of SKILL_SEALED_FIELDS) {
    const value = payload[field];
    if (!value) continue;
    if (!isVaultArmored(value)) {
      needsKey = true;
      continue;
    }
    try {
      if (value !== value.trim()) throw new Error('padded');
      parseVaultEnvelope(value).payload.fill(0);
    } catch {
      throw new Error('Skill text contains malformed or mixed vault ciphertext.');
    }
  }
  if (!needsKey) return { ...payload };
  const key = unlocked ? activeKey || getActiveVaultKey() : null;
  if (!key) throw new SkillVaultLockedError();
  const sealed: T = { ...payload };
  for (const field of SKILL_SEALED_FIELDS) {
    const value = sealed[field];
    if (value && !isVaultArmored(value)) {
      (sealed as Record<string, unknown>)[field] = await encryptVaultText(value, key);
    }
  }
  return sealed;
}

/**
 * Decrypt the sealed fields of a skill record (summary or detail). Fields that do not
 * decrypt with this keyring stay armored, so render paths must still mask them.
 */
export async function decryptSkillRecord<T extends Partial<SkillSealedText>>(
  record: T,
  activeKey?: VaultKeyring | null,
): Promise<T> {
  const key = activeKey || getActiveVaultKey();
  if (!key) return record;
  const next: T = { ...record };
  for (const field of SKILL_SEALED_FIELDS) {
    const value = next[field];
    if (value && isVaultArmored(value)) {
      try {
        (next as Record<string, unknown>)[field] = await decryptVaultText(value, key);
      } catch {
        /* keep armored: a foreign or revoked epoch renders as locked */
      }
    }
  }
  return next;
}
