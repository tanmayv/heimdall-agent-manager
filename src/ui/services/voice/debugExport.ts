import { getExpectedUserGeneration, getExpectedUserId } from '../../utils/expectedUser';
import { bytesToBase64, encryptVaultText, getActiveVaultKey } from '../../utils/vaultCrypto';
import type { VoiceDebugReport } from './debugReport';

export function voiceDebugFilename(report: VoiceDebugReport) {
  return 'voice-debug-' + report.startedAt.replace(/[:.]/g, '-') + '.json';
}

export async function uploadVoiceDebugReport<T>(report: VoiceDebugReport, upload: (args: {
  name: string; contentBase64: string; kind: 'json'; mime: 'application/json'; ext: '.json';
}) => Promise<T>): Promise<T> {
  const key = getActiveVaultKey();
  const owner = getExpectedUserId();
  const generation = getExpectedUserGeneration();
  if (!key || !owner || key.userId !== owner) throw new Error('Unlock the vault to upload a report.');
  const [name, body] = await Promise.all([
    encryptVaultText(voiceDebugFilename(report), key),
    encryptVaultText(JSON.stringify(report), key),
  ]);
  if (getActiveVaultKey() !== key || getExpectedUserGeneration() !== generation) {
    throw new Error('Vault or account changed.');
  }
  return upload({ name, contentBase64: bytesToBase64(new TextEncoder().encode(body)), kind: 'json', mime: 'application/json', ext: '.json' });
}

export function downloadVoiceDebugReport(report: VoiceDebugReport) {
  const url = URL.createObjectURL(new Blob([JSON.stringify(report)], { type: 'application/json' }));
  const link = document.createElement('a');
  link.href = url;
  link.download = voiceDebugFilename(report);
  document.body.append(link);
  try { link.click(); }
  finally { link.remove(); setTimeout(() => URL.revokeObjectURL(url), 1000); }
}
