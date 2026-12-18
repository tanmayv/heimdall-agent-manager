// Remembered sandbox access answers for one project (docs/specs/sandboxed-agents.md
// §5.12): what a sandboxed agent was allowed or denied for a whole chain or
// project. Targets are decrypted on this device; Revoke takes effect on the
// next request (bridges never cache a decision) and resets open streams.
import { useState } from 'react';
import { Button } from '@ui';
import { apiErrorText } from '../../api/cookieFetch';
import {
  useListSandboxAccessDecisionsQuery,
  useRevokeSandboxAccessDecisionMutation,
  type SandboxAccessDecision,
} from '../../api/endpoints/sandboxAccess';
import { BOUNDARY_RESOURCE_LABELS, type BoundaryResource } from '../extension/blockersModel';
import { BoundaryAccessTarget } from '../attention/AgentBlockerCard';

function resourceLabel(resource: string): string {
  return BOUNDARY_RESOURCE_LABELS[resource as BoundaryResource] ?? (resource || 'Outside access');
}

function createdLabel(at: string): string {
  const ms = Date.parse(at);
  return Number.isFinite(ms) ? new Date(ms).toLocaleString() : at;
}

export function SandboxAccessDecisionsList({ decisions, onRevoke, busy = '', error = '' }: {
  decisions: SandboxAccessDecision[];
  onRevoke: (decision: SandboxAccessDecision) => void;
  busy?: string;
  error?: string;
}) {
  if (decisions.length === 0) {
    return <p data-debug-id="sandbox-access-empty" className="text-[12px] text-muted">No remembered sandbox access answers for this project.</p>;
  }
  return (
    <div className="flex flex-col gap-2">
      <ul data-debug-id="sandbox-access-decisions" className="flex flex-col gap-2">
        {decisions.map((d) => (
          <li key={d.decisionId} data-debug-id="sandbox-access-decision" data-decision-id={d.decisionId}
            className="flex items-start justify-between gap-2 rounded-[var(--radius-md)] border border-subtle px-2 py-1.5 text-[12px]">
            <div className="flex min-w-0 flex-col gap-0.5">
              <BoundaryAccessTarget sealed={d.targetSealed} debugId="sandbox-access-target" />
              <span className="text-muted">
                <span data-debug-id="sandbox-access-resource">{resourceLabel(d.resource)}</span>
                {' · '}
                <span data-debug-id="sandbox-access-decision-value" className={d.decision === 'allow' ? 'text-success' : 'text-danger'}>{d.decision === 'allow' ? 'Allowed' : 'Denied'}</span>
                {' · '}
                <span data-debug-id="sandbox-access-scope">{d.scope === 'chain' ? 'This chain' : 'Whole project'}</span>
                {' · '}
                <time dateTime={d.createdAt}>{createdLabel(d.createdAt)}</time>
                {d.revokedAt ? <>{' · '}<span data-debug-id="sandbox-access-revoked" className="text-muted">Revoked <time dateTime={d.revokedAt}>{createdLabel(d.revokedAt)}</time></span></> : null}
              </span>
            </div>
            {d.revokedAt ? null : (
              <Button variant="secondary" data-debug-id={`sandbox-access-revoke-${d.decisionId}`} disabled={busy === d.decisionId} onClick={() => onRevoke(d)}>
                {busy === d.decisionId ? 'Revoking…' : 'Revoke'}
              </Button>
            )}
          </li>
        ))}
      </ul>
      {error ? <p role="alert" data-debug-id="sandbox-access-error" className="text-[12px] text-danger">{error}</p> : null}
    </div>
  );
}

/**
 * The project's remembered answers, with Revoke. "Show revoked" makes this the
 * audit view of revocations (§5.12): each one with when it was revoked.
 */
export function SandboxAccessDecisions({ projectId }: { projectId: string }) {
  const [showRevoked, setShowRevoked] = useState(false);
  const query = useListSandboxAccessDecisionsQuery({ projectId, includeRevoked: showRevoked }, { skip: !projectId });
  const [revoke] = useRevokeSandboxAccessDecisionMutation();
  const [busy, setBusy] = useState('');
  const [error, setError] = useState('');
  if (query.isLoading) return <p className="text-[12px] text-muted">Loading sandbox access…</p>;
  if (query.isError) return <p className="text-[12px] text-muted">Sandbox access answers are unavailable.</p>;
  const onRevoke = async (d: SandboxAccessDecision) => {
    setBusy(d.decisionId);
    setError('');
    const result: any = await revoke({ decisionId: d.decisionId, projectId });
    setBusy('');
    if (result?.error) setError(apiErrorText(result.error, 'Could not revoke the answer.'));
  };
  return (
    <div className="flex flex-col gap-2">
      <label className="inline-flex items-center gap-1.5 text-[12px] text-muted">
        <input type="checkbox" data-debug-id="sandbox-access-show-revoked" checked={showRevoked} onChange={(e) => setShowRevoked(e.target.checked)} />
        Show revoked
      </label>
      <SandboxAccessDecisionsList decisions={query.data ?? []} onRevoke={(d) => void onRevoke(d)} busy={busy} error={error} />
    </div>
  );
}
