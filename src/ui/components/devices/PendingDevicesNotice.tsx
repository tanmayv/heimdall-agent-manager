import { useState } from 'react';
import { useSelector } from 'react-redux';
import { Icon, IconButton, Link, Text } from '@ui';
import { selectDeviceVault } from '../../store/deviceVaultSlice';
import { buildRouteHash } from '../../utils/appLocation';

const DISMISSED_KEY = 'heimdall.pendingDevicesDismissed';

const NOTICE_CSS = `
@keyframes pending-devices-in { from { transform: translateX(calc(-100% - 16px)); opacity: 0 } to { transform: none; opacity: 1 } }
@media (prefers-reduced-motion: no-preference) { [data-debug-id='vault-pending-devices-banner'] { animation: pending-devices-in 240ms cubic-bezier(0.2, 0.8, 0.2, 1) } }
`;

function readDismissed(): string {
  try { return localStorage.getItem(DISMISSED_KEY) || ''; } catch { return ''; }
}

/**
 * "A device is waiting for approval": a notification that slides in at the top left,
 * under the window chrome, instead of a banner over the page. Dismissing it hides it
 * for this set of waiting devices; a new device brings it back. No code is ever shown
 * here: the code exists only on the new device's screen.
 */
export function PendingDevicesNotice({ top }: { top: number }) {
  const state = useSelector(selectDeviceVault);
  const [dismissed, setDismissed] = useState(readDismissed);
  if (state.status !== 'ready') return null;
  const ids = state.pendingDevices.map((device) => device.deviceId).sort();
  const key = ids.join(',');
  if (!ids.length || dismissed === key) return null;
  const dismiss = () => {
    setDismissed(key);
    try { localStorage.setItem(DISMISSED_KEY, key); } catch { /* the notice still hides for this session */ }
  };
  return (
    <>
      <style>{NOTICE_CSS}</style>
      <div
        data-debug-id="vault-pending-devices-banner"
        role="status"
        style={{ top: top + 8 }}
        className="fixed left-2 z-toast flex w-[min(320px,calc(100%-16px))] items-start gap-3 rounded-[var(--radius-lg)] border border-subtle bg-surface-raised p-3 shadow-panel"
      >
        <Icon name="lock" size={16} className="mt-0.5 shrink-0 text-warning" />
        <div className="min-w-0 flex-1">
          <Text role="title" className="block">{ids.length === 1 ? 'A device is waiting for approval' : `${ids.length} devices are waiting for approval`}</Text>
          <Link data-debug-id="vault-pending-devices-review" href={buildRouteHash('/settings/devices', '')} onClick={dismiss}>Review</Link>
        </div>
        <IconButton icon="close" label="Dismiss" size="sm" data-debug-id="vault-pending-devices-dismiss" onClick={dismiss} />
      </div>
    </>
  );
}
