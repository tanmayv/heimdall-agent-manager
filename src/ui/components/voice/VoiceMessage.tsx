import { useEffect, useState } from 'react';
import { Icon } from '@ui';
import type { VaultKeyring } from '../../utils/vaultCrypto';
import { decryptVaultText, isVaultArmored } from '../../utils/vaultContent';

export function VoiceBadge({ interrupted }: { interrupted?: boolean }) {
  const label = interrupted ? 'Interrupted voice reply' : 'Voice call message';
  return <span title={label} aria-label={label} className="inline-flex text-muted" data-debug-id="voice-message-badge">
    <Icon name="mic" size={12} />
  </span>;
}
export function InterruptedVoiceBody({ body, heard, vault }: { body: string; heard?: number; vault: VaultKeyring | null }) {
  const [opened, setOpened] = useState<{ source: string; key: VaultKeyring; text: string }>();
  useEffect(() => {
    let live = true;
    if (vault && isVaultArmored(body)) {
      void decryptVaultText(body, vault).then(text => { if (live) setOpened({ source: body, key: vault, text }); }).catch(() => {});
    }
    return () => { live = false; };
  }, [body, vault]);
  const text = isVaultArmored(body) ? (opened?.source === body && opened?.key === vault ? opened.text : '') : body;
  const index = Math.min(heard ?? 0, text.length);
  if (!text) return <span className="text-muted">Locked voice reply</span>;
  return <p className="whitespace-pre-wrap">
    {text.slice(0, index)}
    <span className="text-muted" data-debug-id="voice-message-unheard" title={heard === undefined ? "Playback position unavailable" : "Not played before interruption"}>{text.slice(index)}</span>
  </p>;
}
