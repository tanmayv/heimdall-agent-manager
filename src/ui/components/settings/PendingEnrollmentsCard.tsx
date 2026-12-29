import { useCallback, useMemo, useState } from 'react';
import { useDispatch } from 'react-redux';
import { Alert, Button, Panel, Text } from '@ui';
import { apiErrorText } from '../../api/cookieFetch';
import { heimdallApi } from '../../api/heimdallApi';
import { useListBridgesWithPendingQuery } from '../../api/endpoints/bridgeSupport';
import { cancelBridgeEnrollment, selectPendingBridgeEnrollments } from '../../api/endpoints/bridges';

/**
 * Fallback only: the hub announces every enrollment start, commit and rollback as
 * resource_changed bridge "bridge_enrollment_changed", which refetches this list
 * (wsInvalidation.ts). The poll covers a missed event, and only while the page is
 * visible (skipPollingIfUnfocused).
 */
export const PENDING_FALLBACK_POLL_MS = 60_000;

/**
 * REQ-EA-6: bridges approved but not enrolled yet. A bridge is enrolled only once
 * its vault key is delivered; until then it is listed here as "Enrolling…" and
 * nowhere else. Replacements remain usable while their pending attempt is shown.
 * Subscribed even from an empty list so attempts started elsewhere become visible.
 */
export default function PendingEnrollmentsCard() {
  const dispatch = useDispatch();
  const query = useListBridgesWithPendingQuery(undefined, {
    pollingInterval: PENDING_FALLBACK_POLL_MS,
    skipPollingIfUnfocused: true,
    refetchOnFocus: true,
  });
  // Best-effort: the main bridge list reports load failures.
  const pending = useMemo(() => selectPendingBridgeEnrollments(query.data?.bridges || []), [query.data]);
  const [cancelling, setCancelling] = useState('');
  const [error, setError] = useState('');

  const cancel = useCallback(
    async (bridgeId: string) => {
      setCancelling(bridgeId);
      setError('');
      try {
        await cancelBridgeEnrollment(bridgeId);
        // A rollback removes a row and a committed race adds one: refresh every
        // bridge list now rather than wait for the WebSocket event.
        dispatch(heimdallApi.util.invalidateTags([{ type: 'Bridges', id: 'LIST' }]));
      } catch (err) {
        setError(apiErrorText(err, 'Could not cancel the enrollment. Try again.'));
      } finally {
        setCancelling('');
      }
    },
    [dispatch],
  );

  if (pending.length === 0) return null;
  return (
    <div data-debug-id="settings-bridges-pending" className="mt-4">
      <Text as="div" role="overline" tone="muted" className="mb-2">
        Enrolling ({pending.length})
      </Text>
      {error ? <div className="mb-2" data-debug-id="settings-bridges-pending-error"><Alert tone="danger" onDismiss={() => setError('')}>{error}</Alert></div> : null}
      <div className="space-y-2">
        {pending.map((p) => (
          <Panel
            key={p.bridge_id}
            padding="sm"
            data-debug-id={`settings-bridge-pending-${p.bridge_id}`}
            className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between"
          >
            <div className="min-w-0 space-y-0.5">
              <Text as="div" role="title" truncate>
                {p.label || p.machine_hostname || p.bridge_id} · {p.replacing ? 'Re-enrolling…' : 'Enrolling…'}
              </Text>
              <Text as="p" role="caption" tone="muted">
                Waiting for your vault key from the approval page. If it does not arrive in time, the enrollment is undone.
              </Text>
            </div>
            <Button
              variant="secondary"
              size="sm"
              data-debug-id={`settings-bridge-pending-cancel-${p.bridge_id}`}
              onClick={() => void cancel(p.bridge_id)}
              loading={cancelling === p.bridge_id}
              disabled={cancelling === p.bridge_id}
            >
              Cancel enrollment
            </Button>
          </Panel>
        ))}
      </div>
    </div>
  );
}
