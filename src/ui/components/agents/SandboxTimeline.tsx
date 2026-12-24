// Sandbox audit timeline for one agent instance (docs/specs/sandboxed-agents.md
// §5.10): answers "why is my agent stuck / why did it die" in one view. Details
// arrive vault-sealed and are decrypted on this device only.
import React from 'react';
import { useListInstanceSandboxEventsQuery } from '../../api/endpoints/agents';
import {
  executionModeBadge,
  parseSandboxDetail,
  sandboxEventLabel,
  type LaunchMode,
  type SandboxEvent,
} from '../../api/sandboxEvents';
import { useDecryptedText } from '../vault/VaultText';
import Icon from '../Icon';

const TONE_CLASS: Record<string, string> = {
  neutral: 'text-muted',
  success: 'text-success',
  warning: 'text-warning',
  danger: 'text-danger',
};

const POLL_SANDBOX_MS = 15000;

/**
 * Decrypts a sealed detail and shows only the typed wrapper's `.detail` for the
 * same event kind; anything else (locked vault, foreign or malformed payload)
 * shows nothing rather than raw text.
 */
export function SandboxEventDetail({ sealed, kind }: { sealed: string; kind: string }) {
  const { text, isLocked, isDecrypting } = useDecryptedText(sealed);
  if (isLocked) return <span data-debug-id="sandbox-timeline-detail-locked" className="shrink-0 text-muted"><Icon name="lock" size={11} /></span>;
  if (isDecrypting) return null;
  const detail = parseSandboxDetail(text, kind);
  if (!detail) return null;
  return <span data-debug-id="sandbox-timeline-detail" className="min-w-0 truncate text-muted" title={detail}>{detail}</span>;
}

type RenderDetail = (event: SandboxEvent) => React.ReactNode;
const defaultRenderDetail: RenderDetail = (e) => <SandboxEventDetail sealed={e.detail} kind={e.kind} />;

export function SandboxTimelineList({
  events,
  launchMode,
  renderDetail = defaultRenderDetail,
}: {
  events: SandboxEvent[];
  launchMode: LaunchMode | null;
  renderDetail?: RenderDetail;
}) {
  // Host now, but earlier sandbox runs may have left events (launch_failed,
  // limit_hit, stop): show them under the notice, never hide them.
  const hostNotice = launchMode === 'host' ? (
    <div data-debug-id="sandbox-timeline-host" className="text-[12px] text-warning">
      {events.length === 0
        ? 'This instance runs on the host with full machine access, so there is no sandbox activity to show.'
        : 'This instance now runs on the host with full machine access. Events below are from earlier sandboxed runs.'}
    </div>
  ) : null;
  if (events.length === 0) {
    return hostNotice ?? <div data-debug-id="sandbox-timeline-empty" className="text-[12px] text-muted">No sandbox activity recorded for this instance.</div>;
  }
  return (
    <div className="flex flex-col gap-2">
    {hostNotice}
    <ol data-debug-id="sandbox-timeline" className="flex flex-col gap-1.5">
      {events.map((e) => {
        const { label, tone } = sandboxEventLabel(e.kind, e.decision);
        return (
          <li key={e.id} data-debug-id="sandbox-timeline-event" data-kind={e.kind} className="flex items-baseline gap-2 text-[12px]">
            <time className="shrink-0 tabular-nums text-muted" dateTime={new Date(e.tsMs).toISOString()}>
              {new Date(e.tsMs).toLocaleTimeString()}
            </time>
            <span className={`shrink-0 font-medium ${TONE_CLASS[tone] ?? ''}`}>{label}</span>
            {e.count > 1 ? <span className="shrink-0 text-muted">×{e.count}</span> : null}
            {e.detail ? renderDetail(e) : null}
          </li>
        );
      })}
    </ol>
    </div>
  );
}

export function SandboxTimeline({ instanceId }: { instanceId: string }) {
  // One fetch tells us the launch mode. A second subscription to the same cache
  // entry adds polling, and only for sandboxed instances (host ones never emit).
  const probe = useListInstanceSandboxEventsQuery({ instanceId }, { skip: !instanceId });
  const sandboxed = probe.data?.launchMode === 'sandbox';
  useListInstanceSandboxEventsQuery({ instanceId }, { skip: !instanceId || !sandboxed, pollingInterval: POLL_SANDBOX_MS });
  if (probe.isLoading) return <div className="text-[12px] text-muted">Loading sandbox activity…</div>;
  if (probe.isError) return <div className="text-[12px] text-muted">Sandbox activity is unavailable.</div>;
  return <SandboxTimelineList events={probe.data?.events ?? []} launchMode={probe.data?.launchMode ?? null} />;
}

/**
 * "Full machine access" / "Sandboxed" pill for one instance's actual launch mode.
 * `unknown` (the mode could not be read) is badged as host: REQ-SBX-1 never lets
 * full machine access go unbadged.
 */
export function ExecutionModePill({ launchMode, unknown = false }: { launchMode: LaunchMode | null; unknown?: boolean }) {
  if (!launchMode && !unknown) return null;
  const badge = executionModeBadge(launchMode ?? 'host');
  const tooltip = launchMode ? badge.tooltip : `Launch mode unknown; assume full machine access. ${badge.tooltip}`;
  return (
    <span
      data-debug-id="conversation-thread-execution-pill"
      data-execution-mode={badge.kind}
      data-execution-mode-known={launchMode ? 'true' : 'false'}
      title={tooltip}
      aria-label={badge.label}
      className={badge.kind === 'host'
        ? 'inline-flex items-center gap-1 rounded-full border border-warning/30 bg-warning-soft px-2 py-0.5 text-[11px] font-medium text-warning'
        : 'inline-flex items-center gap-1 rounded-full border border-success/30 bg-success-soft px-2 py-0.5 text-[11px] font-medium text-success'}
    >
      <Icon name={badge.kind === 'host' ? 'alert' : 'lock'} size={12} />
      <span className="hidden sm:inline">{badge.label}</span>
    </span>
  );
}

/** Pill wired to the hub: the instance's recorded launch mode. */
export function InstanceExecutionModePill({ instanceId }: { instanceId: string }) {
  const query = useListInstanceSandboxEventsQuery({ instanceId, limit: 1 }, { skip: !instanceId });
  // Nothing while loading; after a failure (or an older hub without launch_mode)
  // fall back to the host badge.
  const settled = query.isError || (query.isSuccess && !query.data?.launchMode);
  return <ExecutionModePill launchMode={query.data?.launchMode ?? null} unknown={settled} />;
}
