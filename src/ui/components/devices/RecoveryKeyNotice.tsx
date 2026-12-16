import { useState, type MouseEvent } from 'react';
import { useSelector } from 'react-redux';
import { Icon, IconButton, Link, Text } from '@ui';
import { selectDeviceVault } from '../../store/deviceVaultSlice';
import { recoveryKeyCreateHref } from './RecoveryKeyRequired';
import { NOTICE_CARD_CLASS } from './PendingDevicesNotice';

export const RECOVERY_KEY_NOTICE_DISMISSED_KEY = 'heimdall.recoveryKeyNoticeDismissed';

function readDismissed(): string {
  try { return localStorage.getItem(RECOVERY_KEY_NOTICE_DISMISSED_KEY) || ''; } catch { return ''; }
}

/**
 * "Set up a recovery key" (REQ-RKB-4): a bottom-right notification, stacked with the
 * pending-devices one by VaultNotices, while the verified vault has no recovery key.
 * Clicking it opens Devices settings with the create flow started; the close button hides it for this account only
 * (another account still sees it). It goes away as soon as a recovery key exists.
 */
export function RecoveryKeyNotice() {
  const state = useSelector(selectDeviceVault);
  const [dismissed, setDismissed] = useState(readDismissed);
  if (state.status !== 'ready' || state.hasRecoveryKey) return null;
  const account = state.accountFingerprint || state.userId;
  if (!account || dismissed === account) return null;
  const href = recoveryKeyCreateHref();
  const open = () => { window.location.hash = href; };
  const dismiss = (e: MouseEvent) => {
    e.stopPropagation();
    setDismissed(account);
    try { localStorage.setItem(RECOVERY_KEY_NOTICE_DISMISSED_KEY, account); } catch { /* the notice still hides for this session */ }
  };
  return (
    <div data-debug-id="vault-recovery-key-notice" data-vault-notice="" role="status" className={`${NOTICE_CARD_CLASS} cursor-pointer`} onClick={open}>
      <Icon name="alert" size={16} className="mt-0.5 shrink-0 text-warning" />
      <div className="min-w-0 flex-1">
        <Text role="title" className="block">Set up a recovery key</Text>
        <Text role="caption" tone="muted" className="block">You need one before adding a bridge, and it keeps your vault safe if this device is lost.</Text>
        <Link data-debug-id="vault-recovery-key-notice-link" href={href} onClick={(e) => e.stopPropagation()}>Set up now</Link>
      </div>
      <IconButton icon="close" label="Dismiss" size="sm" data-debug-id="vault-recovery-key-notice-dismiss" onClick={dismiss} />
    </div>
  );
}
