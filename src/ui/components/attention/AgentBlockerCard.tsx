// A live agent blocker in the 'Needs you' deck (AttentionDeck), also reused in
// the structured ACP pane. A permission prompt gets Allow / Deny (POST .../blockers/{id}/resolve); a
// prompt detected in the agent terminal can only be answered there, so it gets
// Open terminal. Resolving hides the card at once; the bridge's next snapshot
// drops it for good (attention_changed refetches), and a failed call brings it back.
// A decision can still be lost after the hub accepted it (the bridge restarts
// before its waiter sees the frame); the hook then re-registers the SAME
// blocker_id, so the hide is lifted after BLOCKER_RESOLVE_CONFIRM_MS and a
// blocker the hub still lists shows again.
import { useCallback, useMemo, useState } from 'react';
import { Button, Icon } from '@ui';
import { apiErrorText } from '../../api/cookieFetch';
import type { AttentionBlockerItem } from '../../api/endpoints/attention';
import { useResolveAgentBlockerMutation } from '../../api/endpoints/extension';
import { hiddenCards as appHiddenCards, type HiddenCards } from '../../services/attention/hiddenCards';
import { buildRouteHash, navigateTo } from '../../utils/appLocation';
import { summarizePermissionInput } from '../extension/permissionCardModel';
import { BOUNDARY_ACCESS_CHOICES, BOUNDARY_BROWSER_RISK, boundaryAccessChoices, boundaryAccessOf, type BlockerDecision, type BlockerScope } from '../extension/blockersModel';
import { useDecryptedText } from '../vault/VaultText';
import { hideKey, isTerminalPromptItem } from './attentionModel';
import { AcpAuthInstructions } from '../chat/AcpAuthInstructions';

/** How long a resolved blocker stays hidden before a still-listed one shows again. */
export const BLOCKER_RESOLVE_CONFIRM_MS = 15_000;

/** Allow / Deny one blocker: hides it at once, restores it (and returns the error) on failure. */
export function useResolveBlocker(hiddenCards: HiddenCards = appHiddenCards) {
  const [resolve] = useResolveAgentBlockerMutation();
  return useCallback(async (item: AttentionBlockerItem, decision: BlockerDecision, scope?: BlockerScope): Promise<string> => {
    const key = hideKey(item);
    hiddenCards.settle(key);
    const boundary = boundaryAccessOf(item);
    const result: any = await resolve({ instanceId: item.action_refs.agent_instance_id, blockerId: item.action_refs.blocker_id, decision, keepalive: true, ...(scope ? { scope } : {}),
      ...(boundary.resource ? { boundary: { resource: boundary.resource, targetSealed: boundary.targetSealed } } : {}) });
    if (result?.error) {
      hiddenCards.unsettle(key);
      return apiErrorText(result.error, 'Could not send the decision.');
    }
    hiddenCards.recheckAfter(key, BLOCKER_RESOLVE_CONFIRM_MS);
    return '';
  }, [resolve, hiddenCards]);
}

/** The blocked agent's conversation (its terminal tab is one click away there). */
export function openBlockerAgent(item: AttentionBlockerItem) {
  navigateTo(buildRouteHash(`/conversations/${encodeURIComponent(item.action_refs.agent_instance_id)}`, ''));
}

/**
 * The target a sandbox asks to reach (§5.12). The hub only ever holds it sealed;
 * it is decrypted here, on the user's device, and never shown as ciphertext.
 */
export function BoundaryAccessTarget({ sealed, debugId = 'attention-boundary-target' }: { sealed: string; debugId?: string }) {
  const { text, isLocked, isDecrypting } = useDecryptedText(sealed);
  if (!sealed) return <span data-debug-id={debugId} className="text-muted">(sealed)</span>;
  if (isLocked) return <span data-debug-id={debugId} className="inline-flex items-center gap-1 text-muted"><Icon name="lock" size={12} />(sealed)</span>;
  if (isDecrypting) return <span data-debug-id={debugId} className="text-muted">…</span>;
  const shown = text && !text.includes('vault:v2:') ? text : '(sealed)';
  return <span data-debug-id={debugId} data-card-text className="select-text break-all font-mono text-primary" title={shown}>{shown}</span>;
}

/** One plain sentence on what the sandboxed agent asks for, outside its box. */
export function boundaryAccessWhy(resource: string): string {
  const who = 'A sandboxed agent';
  if (resource === 'host') return `${who} wants to open a network connection to this address from its box.`;
  if (resource === 'service') return `${who} wants to connect to this service on the bridge machine from its box.`;
  if (resource === 'browser') return `${who} wants to control the shared browser from its box.`;
  return `${who} asks to reach this outside its box.`;
}

/** What a sandboxed agent asks to reach: the resource kind and the decrypted target. */
export function BoundaryAccessSummary({ item, debug = 'attention-boundary' }: { item: AttentionBlockerItem; debug?: string }) {
  const { resource, resourceLabel, targetSealed } = boundaryAccessOf(item);
  return (
    <div data-debug-id={`${debug}-summary`} className="flex flex-col gap-1 text-[13px]">
      <p className="text-primary"><span className="font-medium">{resourceLabel}</span>{': '}<BoundaryAccessTarget sealed={targetSealed} debugId={`${debug}-target`} /></p>
      {resource === 'browser' ? <p data-debug-id={`${debug}-risk`} className="text-[12px] text-warning">{BOUNDARY_BROWSER_RISK}</p> : null}
      <p data-debug-id={`${debug}-why`} className="text-[12px] text-muted">{boundaryAccessWhy(resource)} No answer within two minutes denies it.</p>
    </div>
  );
}

/** What the agent wants to do: tool, summary and the key input line. No ids. */
export function AgentBlockerBody({ item }: { item: AttentionBlockerItem }) {
  const d = item.details;
  const input = useMemo(() => summarizePermissionInput(d.tool_name, (d.input || {}) as Record<string, any>), [d.tool_name, d.input]);
  if (d.blocker_kind === 'boundary_access') {
    return (
      <>
        <h3 data-debug-id="attention-blocker-title" className="text-[17px] font-semibold leading-snug text-primary">Sandbox access request</h3>
        <div className="mt-2"><BoundaryAccessSummary item={item} /></div>
      </>
    );
  }
  if (d.blocker_kind !== 'permission' && d.blocker_kind !== 'terminal_prompt') {
    return d.blocker_kind === 'startup' && d.input?.reason === 'acp_auth_required'
      ? <AcpAuthInstructions guidance={d.summary} />
      : <p className="text-sm text-primary">{d.summary || 'This agent needs attention on the bridge host.'}</p>;
  }
  if (isTerminalPromptItem(item)) {
    return (
      <p data-debug-id="attention-blocker-terminal" className="flex items-center gap-2 text-[14px] text-primary">
        <Icon name="terminal" size={14} className="shrink-0 text-warning" />
        {d.summary || 'The agent is waiting for input in its terminal.'}
      </p>
    );
  }
  return (
    <>
      <h3 data-debug-id="attention-blocker-title" className="text-[17px] font-semibold leading-snug text-primary">
        {d.tool_name ? `Allow ${d.tool_name}?` : 'Allow this action?'}
      </h3>
      {input.text ? (
        <pre data-debug-id="attention-blocker-input" className="mt-2 max-h-48 overflow-auto whitespace-pre-wrap break-words rounded-[var(--radius-md)] border border-subtle bg-surface px-3 py-2 font-mono text-[12px] text-primary">
          {input.text}
        </pre>
      ) : d.summary ? (
        <p data-debug-id="attention-blocker-summary" className="mt-2 text-[13px] text-primary">{d.summary}</p>
      ) : null}
      {input.detail ? <p className="mt-1 text-[12px] text-muted">{input.detail}</p> : null}
    </>
  );
}

/** Allow / Deny (permission) or Open terminal (terminal prompt), with the last error. */
export function AgentBlockerActions({ item, compact = false, hiddenCards, onDone }: { item: AttentionBlockerItem; compact?: boolean; hiddenCards?: HiddenCards; onDone?: (label: string) => void }) {
  const resolveBlocker = useResolveBlocker(hiddenCards);
  const [busy, setBusy] = useState<string | null>(null);
  const [error, setError] = useState('');
  const id = item.action_refs.blocker_id;
  if (item.details.blocker_kind === 'boundary_access') {
    const answer = async (choice: (typeof BOUNDARY_ACCESS_CHOICES)[number]) => {
      setBusy(choice.id);
      setError('');
      const err = await resolveBlocker(item, choice.decision, choice.scope);
      setBusy(null);
      if (err) setError(err);
      else onDone?.(choice.decision === 'allow' ? 'Allowed' : 'Denied');
    };
    return (
      <div className="flex flex-col gap-1.5">
        <div className="flex flex-wrap items-center gap-2">
          {boundaryAccessChoices(boundaryAccessOf(item).resource).map((choice) => (
            <Button key={choice.id} variant={choice.id === 'allow_once' ? 'primary' : 'secondary'} data-debug-id={`attention-blocker-${choice.id}-${id}`}
              data-scope={choice.scope} disabled={!!busy} onClick={() => void answer(choice)}>
              {busy === choice.id ? (choice.decision === 'allow' ? 'Allowing…' : 'Denying…') : choice.label}
            </Button>
          ))}
        </div>
        {error ? <p role="alert" data-debug-id={`attention-blocker-error-${id}`} className="text-[12px] text-danger">{error}</p> : null}
      </div>
    );
  }
  if (item.details.blocker_kind !== 'permission' && item.details.blocker_kind !== 'terminal_prompt') {
    return <Button variant="secondary" data-debug-id={`attention-blocker-open-${id}`} onClick={() => openBlockerAgent(item)}>Open agent</Button>;
  }
  if (isTerminalPromptItem(item)) {
    return (
      <div className="flex flex-wrap items-center gap-2">
        <Button variant="secondary" data-debug-id={`attention-blocker-open-terminal-${id}`} onClick={() => openBlockerAgent(item)}>
          Open terminal
        </Button>
      </div>
    );
  }
  const decide = async (decision: BlockerDecision) => {
    setBusy(decision);
    setError('');
    const err = await resolveBlocker(item, decision);
    setBusy(null);
    if (err) setError(err);
    else onDone?.(decision === 'allow' ? 'Allowed' : 'Denied');
  };
  return (
    <div className="flex flex-col gap-1.5">
      <div className={`flex flex-wrap items-center gap-2 ${compact ? '' : 'justify-start'}`}>
        <Button variant="primary" data-debug-id={`attention-blocker-allow-${id}`} disabled={!!busy} onClick={() => void decide('allow')}>
          {busy === 'allow' ? 'Allowing…' : 'Allow'}
        </Button>
        <Button variant="secondary" data-debug-id={`attention-blocker-deny-${id}`} disabled={!!busy} onClick={() => void decide('deny')}>
          {busy === 'deny' ? 'Denying…' : 'Deny'}
        </Button>
        <Button variant="ghost" data-debug-id={`attention-blocker-open-${id}`} onClick={() => openBlockerAgent(item)}>
          Open agent
        </Button>
      </div>
      {error ? <p role="alert" data-debug-id={`attention-blocker-error-${id}`} className="text-[12px] text-danger">{error}</p> : null}
    </div>
  );
}
