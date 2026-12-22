// The cloud bridge's Claude sign-in, sealed in the browser (C6.2, the API-key half of
// plan docs/plans/c6-settings-onboarding-increments.md §3.4). The user pastes an
// Anthropic API key or the OAuth token `claude setup-token` prints; it is sealed here
// with the vault keyring under C3.3's AAD
//   heimdall-provider-credential-v1|<owner>|claude|<kind>
// and only the sealed envelope goes to the hub. The plaintext is never stored, logged
// or sent anywhere else, and the panel never shows it again.

import { putProviderCredential, type ProviderCredentialPut } from '../api/endpoints/remoteBridge.ts';
import { sealProviderCredential, type ProviderCredentialKind, type VaultKeyring } from './vaultCrypto.ts';

export const CLAUDE_PROVIDER = 'claude';
const MAX_SECRET_CHARS = 4096;

export class CredentialInputError extends Error {
  constructor(message: string) {
    super(message);
    this.name = 'CredentialInputError';
  }
}

/** Checks the pasted value without echoing it; returns it trimmed. */
export function checkClaudeSecret(raw: string, kind: ProviderCredentialKind): string {
  const secret = raw.trim();
  if (!secret) throw new CredentialInputError(kind === 'api_key' ? 'Paste your API key.' : 'Paste the token from claude setup-token.');
  if (secret.length > MAX_SECRET_CHARS || /\s/.test(secret)) throw new CredentialInputError('That does not look like a single key or token. Paste it again.');
  if (kind === 'api_key' && secret.startsWith('sk-ant-oat')) throw new CredentialInputError('This looks like a token from claude setup-token. Choose that option instead.');
  if (kind === 'oauth_token' && secret.startsWith('sk-ant-api')) throw new CredentialInputError('This looks like an API key. Choose that option instead.');
  return secret;
}

export interface SaveClaudeCredentialInput {
  secret: string;
  kind: ProviderCredentialKind;
  ownerUserId: string;
  /** The unlocked vault keyring (defaults to the active one). */
  keyring?: VaultKeyring | null;
}

/** Seal, then PUT the envelope. Resolves with what the hub stored (kind and time only). */
export async function saveClaudeCredential(input: SaveClaudeCredentialInput, put: (body: ProviderCredentialPut) => Promise<{ kind: ProviderCredentialKind; updatedAt: string }> = putProviderCredential) {
  const secret = checkClaudeSecret(input.secret, input.kind);
  const { aad, envelope } = await sealProviderCredential(secret, input.ownerUserId, CLAUDE_PROVIDER, input.kind, input.keyring);
  return put({ provider: CLAUDE_PROVIDER, kind: input.kind, aad, envelope });
}
