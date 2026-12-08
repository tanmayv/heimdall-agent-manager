import { PendingDevicesNotice } from './PendingDevicesNotice';
import { RecoveryKeyNotice } from './RecoveryKeyNotice';

/** Each vault notice card slides in from the left edge. */
const NOTICE_CSS = `
@keyframes vault-notice-in { from { transform: translateX(calc(-100% - 16px)); opacity: 0 } to { transform: none; opacity: 1 } }
@media (prefers-reduced-motion: no-preference) { [data-vault-notice] { animation: vault-notice-in 240ms cubic-bezier(0.2, 0.8, 0.2, 1) } }
`;

/**
 * The top-left vault notifications, under the window chrome. One fixed column stacks
 * them so they never overlap; it lets clicks through where no card is (each card
 * re-enables pointer events), so an empty stack never blocks the page.
 */
export function VaultNotices({ top }: { top: number }) {
  return (
    <div
      data-debug-id="vault-notices"
      style={{ top: top + 8 }}
      className="pointer-events-none fixed left-2 z-toast flex w-[min(320px,calc(100%-16px))] flex-col gap-2"
    >
      <style>{NOTICE_CSS}</style>
      <PendingDevicesNotice />
      <RecoveryKeyNotice />
    </div>
  );
}
