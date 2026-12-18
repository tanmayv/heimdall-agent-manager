// Sandbox audit timeline for one agent instance (docs/specs/sandboxed-agents.md
// §5.10): answers "why is my agent stuck / why did it die" in one view. Details
// arrive vault-sealed and are decrypted on this device only.
import React from 'react';
import { useListInstanceSandboxEventsQuery } from '../../api/endpoints/agents';
import { sandboxEventLabel, type SandboxEvent } from '../../api/sandboxEvents';
import { VaultText } from '../vault/VaultText';

const TONE_CLASS: Record<string, string> = {
  neutral: 'text-muted',
  success: 'text-success',
  warning: 'text-warning',
  danger: 'text-danger',
};

export function SandboxTimelineList({ events }: { events: SandboxEvent[] }) {
  if (events.length === 0) {
    return <div data-debug-id="sandbox-timeline-empty" className="text-[12px] text-muted">No sandbox activity recorded for this instance.</div>;
  }
  return (
    <ol data-debug-id="sandbox-timeline" className="flex flex-col gap-1.5">
      {events.map((e) => {
        const { label, tone } = sandboxEventLabel(e.kind);
        return (
          <li key={e.id} data-debug-id="sandbox-timeline-event" data-kind={e.kind} className="flex items-baseline gap-2 text-[12px]">
            <time className="shrink-0 tabular-nums text-muted" dateTime={new Date(e.tsMs).toISOString()}>
              {new Date(e.tsMs).toLocaleTimeString()}
            </time>
            <span className={`shrink-0 font-medium ${TONE_CLASS[tone] ?? ''}`}>{label}</span>
            {e.count > 1 ? <span className="shrink-0 text-muted">×{e.count}</span> : null}
            {e.detail ? <VaultText value={e.detail} className="min-w-0 truncate text-muted" /> : null}
          </li>
        );
      })}
    </ol>
  );
}

export function SandboxTimeline({ instanceId }: { instanceId: string }) {
  const query = useListInstanceSandboxEventsQuery({ instanceId }, { skip: !instanceId, pollingInterval: 15000 });
  if (query.isLoading) return <div className="text-[12px] text-muted">Loading sandbox activity…</div>;
  if (query.isError) return <div className="text-[12px] text-muted">Sandbox activity is unavailable.</div>;
  return <SandboxTimelineList events={query.data?.events ?? []} />;
}
