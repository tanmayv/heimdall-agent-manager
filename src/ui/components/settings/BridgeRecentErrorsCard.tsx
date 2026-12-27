import React, { useMemo, useState } from 'react';
import { Accordion, Badge, Button, Spinner, StatusPill, Text } from '@ui';
import {
  type BridgeEvent,
  useListBridgeEventsQuery,
  usePurgeBridgeEventsMutation,
} from '../../api/endpoints/bridgeSupport';
import {
  bridgeEventDisplayTime,
  bridgeEventLevelTone,
  formatBridgeEventFields,
  formatRelativeTime,
} from './bridgeEvents';

export const BRIDGE_RECENT_ERRORS_DEFAULT_LIMIT = 20;

/**
 * Presentational list — no hooks, so it renders under react-dom/server in tests.
 * `now` is injected for deterministic relative times.
 */
export function BridgeRecentErrorsList({ bridgeId, events, now }: { bridgeId: string; events: BridgeEvent[]; now?: number }) {
  const nowMs = now ?? Date.now();
  if (events.length === 0) {
    return (
      <Text as="p" role="caption" tone="muted" data-debug-id={`settings-bridge-errors-empty-${bridgeId}`}>
        No warnings or errors reported.
      </Text>
    );
  }
  return (
    <ul data-debug-id={`settings-bridge-errors-list-${bridgeId}`} className="flex flex-col divide-y divide-subtle">
      {events.map((event) => (
        <li
          key={event.id}
          data-debug-id={`settings-bridge-error-${bridgeId}-${event.id}`}
          className="flex flex-wrap items-center gap-x-2 gap-y-1 py-1.5"
          title={formatBridgeEventFields(event.fields)}
        >
          <StatusPill tone={bridgeEventLevelTone(event.level)} data-debug-id={`settings-bridge-error-level-${bridgeId}-${event.id}`}>
            {event.level}
          </StatusPill>
          <Text as="span" role="body-sm" className="min-w-0 break-words">{event.message}</Text>
          {/* The code is what to quote when reporting the problem. */}
          <Badge tone="neutral" className="font-mono" data-debug-id={`settings-bridge-error-code-${bridgeId}-${event.id}`}>{event.code}</Badge>
          {event.count > 1 ? (
            <Text as="span" role="caption" tone="muted" data-debug-id={`settings-bridge-error-count-${bridgeId}-${event.id}`}>×{event.count}</Text>
          ) : null}
          <Text as="span" role="caption" tone="muted" className="ml-auto" data-debug-id={`settings-bridge-error-time-${bridgeId}-${event.id}`}>
            {formatRelativeTime(bridgeEventDisplayTime(event), nowMs)}
          </Text>
        </li>
      ))}
    </ul>
  );
}

/**
 * "Recent errors" for one bridge, inside its Diagnostics. Collapsed by default
 * (no request until opened); the hub renders `message`, so nothing here
 * interprets codes.
 */
export default function BridgeRecentErrorsCard({ bridgeId }: { bridgeId: string }) {
  const [open, setOpen] = useState(false);
  const { data, isFetching, error, refetch } = useListBridgeEventsQuery(
    { bridgeId, limit: BRIDGE_RECENT_ERRORS_DEFAULT_LIMIT },
    { skip: !open },
  );
  const [purgeEvents, { isLoading: purging }] = usePurgeBridgeEventsMutation();
  const events = useMemo(() => data?.events ?? [], [data]);

  return (
    <div data-debug-id={`settings-bridge-errors-${bridgeId}`}>
      <Accordion value={open ? ['errors'] : []} onChange={(next) => setOpen(next.includes('errors'))}>
        <Accordion.Item value="errors" debugId={`settings-bridge-errors-toggle-${bridgeId}`}
          title={<span className="inline-flex items-center gap-2"><Text as="span" role="label">Recent errors</Text>{open && isFetching ? <Spinner size="sm" /> : null}</span>}>
          <div className="space-y-2">
            {error ? (
              <div role="alert" data-debug-id={`settings-bridge-errors-error-${bridgeId}`}>
                <Text as="p" role="caption" tone="danger">Could not load this bridge's recent errors. Select Refresh to try again.</Text>
              </div>
            ) : (
              <BridgeRecentErrorsList bridgeId={bridgeId} events={events} />
            )}
            {data?.has_more ? (
              <Text as="p" role="caption" tone="muted">Showing the newest {events.length}. Older events are kept for 7 days.</Text>
            ) : null}
            <div className="flex flex-wrap items-center gap-2">
              <Button variant="secondary" size="sm" data-debug-id={`settings-bridge-errors-refresh-${bridgeId}`} disabled={isFetching} onClick={() => void refetch()}>
                Refresh
              </Button>
              <Button
                variant="ghost"
                size="sm"
                data-debug-id={`settings-bridge-errors-purge-${bridgeId}`}
                disabled={purging || events.length === 0}
                loading={purging}
                onClick={() => void purgeEvents({ bridgeId })}
              >
                Clear list
              </Button>
            </div>
          </div>
        </Accordion.Item>
      </Accordion>
    </div>
  );
}
