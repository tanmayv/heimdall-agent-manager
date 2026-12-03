import { useEffect, useMemo, useRef, useState } from 'react';
import { Button, Modal, ModalBody, ModalFooter, Select } from '@ui';
import { apiErrorText } from '../../api/cookieFetch';
import type { AttentionAssignInput, AttentionItem } from '../../api/endpoints/attention';
import { useListAgentIdentitiesQuery } from '../../api/endpoints/agents';
import { useGetBridgeFleetSettingsQuery } from '../../api/endpoints/bridgeFleet';
import { useBridgeProviderStatus, useListBridgesQuery } from '../../api/endpoints/bridgeSupport';
import { useGetTaskChainFleetsQuery, type TaskChainFleet } from '../../api/endpoints/taskChains';
import { useFetchChainTaskDetailQuery, useFetchTaskChainSummaryQuery, useFetchTaskChainGroupsQuery } from '../../api/endpoints/tasks';
import { bridgeIdOf, bridgeLabel } from '../../utils/bridgeLaunchOptions';
import { composerBridgeOptions } from '../../utils/composerBridgeOptions';
import { assignCandidates, newInstanceDefaults, type AssignCandidate } from './assignModel';
import { cardChainId, cardText } from './compactCardModel';

type Choice = { agent: AssignCandidate; newInstance?: AttentionAssignInput['new_instance'] };

/**
 * Hand a card to an agent: the suggested one, More, or a new instance. It stays
 * open until the hub accepted, because a refused assignment changes nothing.
 */
export function AssignDialog({ item, debug, onAssign, onClose }: {
  item: AttentionItem;
  debug: string;
  /** Rejects when the hub refused. */
  onAssign: (input: AttentionAssignInput, agentName: string) => Promise<void>;
  onClose: () => void;
}) {
  const chainId = cardChainId(item);
  const task = item.kind === 'task' ? item.action_refs : null;
  const fix = item.type === 'fix';
  const identities = useListAgentIdentitiesQuery();
  const fleets = useGetTaskChainFleetsQuery({ chainId }, { skip: !chainId });
  const chain = useFetchTaskChainSummaryQuery({ chainId }, { skip: !chainId });
  const ticket = useFetchChainTaskDetailQuery({ chainId, taskId: task?.task_id ?? '' }, { skip: !task });
  const [view, setView] = useState<'suggested' | 'more' | 'new'>('suggested');
  const [pickedChain, setPickedChain] = useState('');
  const [chainNeeded, setChainNeeded] = useState(false);
  const [sending, setSending] = useState(false);
  const [error, setError] = useState('');
  // A repeat of the same request is the same assignment; changed arguments are a new one.
  const request = useRef({ arguments: '', id: '' });

  const { suggested, inChain, others } = useMemo(() => assignCandidates({
    item, agents: identities.data?.agents ?? [], fleets: fleets.data ?? [],
    coordinatorAgentId: chain.data?.chain?.members?.find((member: any) => member.role === 'coordinator')?.agentId ?? '',
    assignee: ticket.data?.task?.brief?.assignee ?? '', reviewers: ticket.data?.task?.brief?.reviewers ?? [],
  }), [item, identities.data, fleets.data, chain.data, ticket.data]);
  const loading = identities.isLoading || fleets.isLoading || chain.isLoading || ticket.isLoading;
  const failed = [identities, fleets, chain, ticket].find((read) => read.isError);

  const assign = async ({ agent, newInstance }: Choice) => {
    if (sending) return;
    const input = { agent_id: agent.agentId, ...(pickedChain ? { chain_id: pickedChain } : {}), ...(newInstance ? { new_instance: newInstance } : {}) };
    const key = JSON.stringify(input);
    if (request.current.arguments !== key) request.current = { arguments: key, id: crypto.randomUUID() };
    setSending(true);
    setError('');
    try {
      await onAssign({ request_id: request.current.id, ...input }, agent.name);
    } catch (cause: any) {
      if (cause?.details?.code === 'chain_required') setChainNeeded(true);
      setError(cardText(apiErrorText(cause, ''), 160) || 'Could not assign this card. Nothing changed.');
      // A definite refusal left no assignment, so the next try is a new request.
      if (cause?.status < 500) request.current = { arguments: '', id: '' };
      setSending(false);
    }
  };
  // The pressed control may be gone or disabled now: keep focus, and so the keys, inside the dialog.
  const box = useRef<HTMLDivElement>(null);
  useEffect(() => {
    const active = document.activeElement;
    const lost = !active || active === document.body || active.matches(':disabled') || (active === box.current && !sending);
    if (!box.current || !lost) return;
    const target = sending ? null
      : error && !chainNeeded ? box.current.querySelector<HTMLElement>('[data-assign-error]')
        : box.current.querySelector<HTMLElement>('button:not(:disabled), input:not(:disabled)');
    (target ?? box.current).focus();
  });
  const row = (agent: AssignCandidate) => (
    <li key={agent.agentId}>
      <Button width="full" disabled={sending || (chainNeeded && !pickedChain)} data-debug-id={`${debug}-assign-agent-${agent.agentId}`} onClick={() => void assign({ agent })}>{agent.name}</Button>
    </li>
  );

  return (
    <Modal open title="Assign to an agent" size="md" data-debug-id={`${debug}-dialog-assign`} onOpenChange={(open) => { if (!open && !sending) onClose(); }}>
      <ModalBody><div ref={box} tabIndex={-1} className="space-y-3 outline-none">
        <p className="text-sm text-muted">{fix
          ? 'The agent takes over this ticket. You can take it back until it submits.'
          : item.kind === 'agent_blocker' ? 'The agent checks this and reports back. Only you can allow it.'
            : 'The agent checks this and reports back with a recommendation. You still decide.'}</p>
        {chainNeeded ? <ChainPicker value={pickedChain} debug={debug} disabled={sending} onChange={setPickedChain} /> : null}
        {failed ? <p role="alert" className="flex flex-wrap items-center gap-2 text-sm text-danger">Could not load the agents.
          <Button size="sm" data-debug-id={`${debug}-assign-retry`} onClick={() => void failed.refetch()}>Retry</Button></p>
          : loading ? <p role="status" className="text-sm text-muted">Loading agents…</p> : view === 'new' ? (
            <NewInstance debug={debug} agents={[...inChain, ...others]} initial={suggested} fleets={fleets.data ?? []}
              machine={fix ? ticketMachine(ticket.data?.task) : ''} sending={sending} blocked={chainNeeded && !pickedChain} onAssign={(choice) => void assign(choice)} />
          ) : <>
            {suggested ? (
              <Button width="full" variant="primary" disabled={sending || (chainNeeded && !pickedChain)} data-debug-id={`${debug}-assign-suggested`} onClick={() => void assign({ agent: suggested })}>
                {sending ? 'Assigning…' : `Assign to ${suggested.name}`}
              </Button>
            ) : null}
            {view === 'more' || !suggested ? (
              <div data-debug-id={`${debug}-assign-more-list`} className="max-h-[40svh] space-y-3 overflow-y-auto">
                <AgentGroup title="This chain" agents={inChain.filter((agent) => agent !== suggested)} row={row} />
                <AgentGroup title={inChain.length ? 'Your other agents' : 'Your agents'} agents={others.filter((agent) => agent !== suggested)} row={row} />
                {!inChain.length && !others.length ? <p className="text-sm text-muted">No other agent can take this card.</p> : null}
              </div>
            ) : null}
          </>}
        {error ? <p role="alert" tabIndex={-1} data-assign-error data-debug-id={`${debug}-assign-error`} className="text-sm text-danger outline-none">{error}</p> : null}
      </div></ModalBody>
      <ModalFooter>
        {view === 'suggested' && suggested ? <Button variant="ghost" disabled={sending} data-debug-id={`${debug}-assign-more`} onClick={() => setView('more')}>More</Button> : null}
        {view === 'new' ? <Button variant="ghost" disabled={sending} data-debug-id={`${debug}-assign-back`} onClick={() => setView('suggested')}>Back</Button>
          : <Button variant="ghost" disabled={sending || loading || Boolean(failed)} data-debug-id={`${debug}-assign-new`} onClick={() => setView('new')}>New instance…</Button>}
        <Button variant="ghost" disabled={sending} data-debug-id={`${debug}-assign-close`} onClick={onClose}>Close</Button>
      </ModalFooter>
    </Modal>
  );
}

/** A fix continues in the ticket's worktree, so its new instance starts on that machine. */
function ticketMachine(task: any): string {
  return task?.leases?.find((lease: any) => lease.kind === 'work')?.bridge_id || task?.bridgeId || '';
}

function AgentGroup({ title, agents, row }: { title: string; agents: AssignCandidate[]; row: (agent: AssignCandidate) => React.ReactNode }) {
  if (!agents.length) return null;
  return (
    <section>
      <h4 className="mb-1 text-xs font-semibold text-muted">{title}</h4>
      <ul className="grid gap-1.5">{agents.map(row)}</ul>
    </section>
  );
}

/** Asked only when the hub cannot tell which chain the work belongs to. */
function ChainPicker({ value, debug, disabled, onChange }: { value: string; debug: string; disabled: boolean; onChange: (chainId: string) => void }) {
  const { data, isLoading } = useFetchTaskChainGroupsQuery();
  const chains = (data?.groups ?? []).flatMap((group) => group.chains).filter((chain) => chain.status === 'active');
  return (
    <label className="block space-y-1 text-sm text-muted">
      <span>This card has no chain. Choose where the work goes.</span>
      <Select value={value} width="full" disabled={disabled || isLoading} aria-label="Chain" data-debug-id={`${debug}-assign-chain`} onChange={onChange}
        placeholder={isLoading ? 'Loading…' : 'Choose a chain'}
        options={chains.map((chain) => ({ value: chain.chainId, label: cardText(chain.title, 60) || 'Task chain' }))} />
    </label>
  );
}

function NewInstance({ debug, agents, initial, fleets, machine, sending, blocked, onAssign }: {
  debug: string;
  agents: AssignCandidate[];
  initial: AssignCandidate | null;
  fleets: readonly TaskChainFleet[];
  /** The only machine this card's work can run on, when known. */
  machine: string;
  sending: boolean;
  blocked: boolean;
  onAssign: (choice: Choice) => void;
}) {
  const [agentId, setAgentId] = useState((initial ?? agents[0])?.agentId ?? '');
  const [pickedMachine, setMachine] = useState('');
  const [pickedRuntime, setRuntime] = useState('');
  const bridges = useListBridgesQuery();
  const rows = composerBridgeOptions(bridges.data?.bridges ?? []);
  const online = rows.filter((option) => option.disabledReason === null);
  const fleet = fleets.find((entry) => entry.agent_id === agentId);
  const home = machine || fleet?.effective?.bridge_id || fleets.find((entry) => entry.effective?.bridge_id)?.effective?.bridge_id || '';
  const bridgeId = machine || pickedMachine || (online.some((option) => option.id === home) ? home : online[0]?.id ?? '');
  const bridge = rows.find((option) => option.id === bridgeId)?.bridge;
  const status = useBridgeProviderStatus(bridge);
  const settings = useGetBridgeFleetSettingsQuery(bridgeId, { skip: !bridgeId });
  const runtimes = status.capabilities.flatMap((capability) => capability.models.map((model) => ({
    value: JSON.stringify([capability.provider, capability.profile_id || capability.provider, model]),
    label: `${capability.label || capability.provider} · ${model}`,
  })));
  const preset = newInstanceDefaults({ agentId, bridgeId, fleet, settings: settings.currentData, capabilities: status.capabilities });
  const presetKey = preset ? JSON.stringify([preset.provider, preset.provider_profile, preset.model]) : '';
  const runtime = runtimes.some((option) => option.value === pickedRuntime) ? pickedRuntime : presetKey;
  const agent = agents.find((entry) => entry.agentId === agentId);
  const ready = Boolean(agent && bridge && runtime) && status.loaded && !settings.isLoading;
  if (bridges.isLoading) return <p role="status" className="text-sm text-muted">Loading machines…</p>;
  if (!online.length) return <p className="text-sm text-muted">No machine is online.</p>;
  return (
    <div data-debug-id={`${debug}-assign-new-form`} className="space-y-3">
      <label className="block space-y-1 text-sm text-muted"><span>Agent</span>
        <Select value={agentId} width="full" disabled={sending} aria-label="Agent" data-debug-id={`${debug}-assign-new-agent`}
          onChange={(id) => { setAgentId(id); setMachine(''); setRuntime(''); }} options={agents.map((entry) => ({ value: entry.agentId, label: entry.name }))} />
      </label>
      <label className="block space-y-1 text-sm text-muted"><span>Machine</span>
        <Select value={bridgeId} width="full" disabled={sending || Boolean(machine)} aria-label="Machine" data-debug-id={`${debug}-assign-new-machine`}
          onChange={(id) => { setMachine(id); setRuntime(''); }}
          options={rows.map((option) => ({ value: option.id, label: cardText(bridgeLabel(option.bridge), 60, [bridgeIdOf(option.bridge)]) || 'Machine', disabled: option.disabledReason !== null }))} />
      </label>
      <label className="block space-y-1 text-sm text-muted"><span>Model</span>
        <Select value={runtime} width="full" disabled={sending || !runtimes.length} aria-label="Model" data-debug-id={`${debug}-assign-new-model`}
          onChange={setRuntime} placeholder={status.loaded ? 'No model available' : 'Loading…'} options={runtimes} />
      </label>
      <Button width="full" variant="primary" disabled={!ready || sending || blocked} data-debug-id={`${debug}-assign-new-submit`} onClick={() => {
        if (!agent) return;
        const [provider, provider_profile, model] = JSON.parse(runtime) as [string, string, string];
        onAssign({ agent, newInstance: { bridge_id: bridgeId, provider, provider_profile, model } });
      }}>{sending ? 'Assigning…' : 'Start and assign'}</Button>
    </div>
  );
}
