// Recovery key before bridges (REQ-RKB-3). The hub refuses a bridge approval until
// the account's verified directory holds an approved recovery key (HTTP 400, reason
// `recovery_key_required`); the UI blocks the same step up front and points to
// /settings/devices, where the key is created. Browser approvals are never blocked.

import { useSelector } from 'react-redux';
import { Alert, Link } from '@ui';
import { ApiError } from '../../api/cookieFetch';
import { selectDeviceVault } from '../../store/deviceVaultSlice';
import { buildRouteHash } from '../../utils/appLocation';

export const RECOVERY_KEY_REQUIRED_REASON = 'recovery_key_required';

export const RECOVERY_KEY_REQUIRED_MESSAGE = 'Set up a recovery key in Devices settings before adding a bridge, so you keep access to your vault if this device is lost.';

/** The Settings page that creates a recovery key. */
export function recoveryKeySettingsHref(): string {
  return buildRouteHash('/settings/devices', '');
}

/** Route param that makes Settings › Devices open the create-recovery-key flow at once. */
export const RECOVERY_KEY_CREATE_PARAM = 'recovery=create';

/** Settings › Devices with the recovery-key creation already started. */
export function recoveryKeyCreateHref(): string {
  return buildRouteHash('/settings/devices', RECOVERY_KEY_CREATE_PARAM);
}

/** True for the hub's refusal of a bridge approval made without a recovery key. */
export function isRecoveryKeyRequiredError(err: unknown): boolean {
  return err instanceof ApiError && err.details?.reason === RECOVERY_KEY_REQUIRED_REASON;
}

/** Adding a bridge waits for a recovery key; approving a browser never does. */
export function bridgeAddBlocked(hasRecoveryKey: boolean, isBrowser = false): boolean {
  return !isBrowser && !hasRecoveryKey;
}

/** The verified vault's answer: does this account have an approved recovery key? */
export function useHasRecoveryKey(): boolean {
  return useSelector(selectDeviceVault).hasRecoveryKey;
}

/** The warning shown in place of a bridge-add step until a recovery key exists. */
export function RecoveryKeyRequiredAlert({ debugId }: { debugId: string }) {
  return (
    <Alert tone="warning" title="Set up a recovery key first" data-debug-id={debugId}>
      A bridge can only be added once your account has a recovery key, so you do not lose access to your vault if this device is lost.{' '}
      <Link data-debug-id={`${debugId}-link`} href={recoveryKeyCreateHref()}>Set up a recovery key</Link>
    </Alert>
  );
}
