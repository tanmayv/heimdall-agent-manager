import { useMemo } from 'react';
import { useFetchTaskChainSummaryQuery, useFetchTaskSummariesQuery } from '../../api/endpoints/tasks';
import { useGetTaskChainFleetsQuery } from '../../api/endpoints/taskChains';
import { useListBridgesQuery } from '../../api/endpoints/bridgeSupport';
import { useListAgentIdentitiesQuery } from '../../api/endpoints/agents';
import { useGetAgentsLiveQuery, type LiveChain } from '../../api/endpoints/agentsLive';
import type { TaskWire } from '../../api/taskWire';
import { buildTaskNames, type TaskNames } from './taskNames';
import { useDecryptedAgents } from '../vault/useDecryptedAgents';
import { buildFleetMachines, ticketKeys, type FleetMachine } from './ticketModel';

export interface ChainTickets {
  chain: any;
  /** Every task of the chain, workflow stages included. */
  tasks: TaskWire[];
  /** The chain's tickets (no workflow-run stages). */
  tickets: TaskWire[];
  keys: Map<string, string>;
  names: TaskNames;
  fleets: any[];
  bridges: any[];
  machines: FleetMachine[];
  isLoading: boolean;
  error: unknown;
}

/**
 * Both ticket views read the chain summary and lean task list, along with
 * fleet configuration, agent names and bridges. Ticket details can also
 * request live agent status. The RTK Query cache is kept
 * current by the user WebSocket (wsInvalidation.ts); nothing here polls.
 */
export function useChainTickets(chainId: string, { includeAgentStatus = false } = {}): ChainTickets {
  const skip = !chainId;
  const summary = useFetchTaskChainSummaryQuery({ chainId }, { skip });
  const list = useFetchTaskSummariesQuery({ chainId }, { skip });
  const { data: fleetsData } = useGetTaskChainFleetsQuery({ chainId }, { skip });
  const { data: bridgesData } = useListBridgesQuery();
  const { data: identitiesData } = useListAgentIdentitiesQuery();
  const { data: liveData } = useGetAgentsLiveQuery(undefined, { skip: skip || !includeAgentStatus });

  const chain: any = summary.currentData?.chain || null;
  const tasks: TaskWire[] = useMemo(() => list.currentData?.tasks || [], [list.currentData?.tasks]);
  const fleets: any[] = useMemo(() => (Array.isArray(fleetsData) ? fleetsData : []), [fleetsData]);
  const bridges: any[] = useMemo(() => bridgesData?.bridges || [], [bridgesData]);
  const identities: any[] = useMemo(() => identitiesData?.agents || [], [identitiesData]);
  const members: any[] = useMemo(() => (Array.isArray(chain?.members) ? chain.members : []), [chain?.members]);
  const coordinatorInstanceId = String(chain?.coordinator_agent_instance_id || chain?.coordinatorAgentInstanceId || '');

  const liveChain: LiveChain | null = useMemo(() => {
    for (const p of liveData || []) for (const c of p.chains || []) if (c.chainId === chainId) return c;
    return null;
  }, [liveData, chainId]);

  const tickets = useMemo(() => tasks.filter((t) => !t.workflow_run_id), [tasks]);
  const keys = useMemo(() => ticketKeys(tasks), [tasks]);
  // Agent and member names may be sealed: open them on this device (masked
  // while locked), so the board, ticket page and activity never show ciphertext.
  const plainIdentities = useDecryptedAgents(identities);
  const plainMembers = useDecryptedAgents(members);
  const names = useMemo(() => buildTaskNames({ tasks, members: plainMembers, bridges, identities: plainIdentities }), [tasks, plainMembers, bridges, plainIdentities]);
  const machines = useMemo(
    () =>
      includeAgentStatus ? buildFleetMachines({
        tasks,
        members,
        fleets,
        bridges,
        live: liveChain,
        coordinatorInstanceId,
        keys,
        agentName: names.agent,
      }) : [],
    [includeAgentStatus, tasks, members, fleets, bridges, liveChain, coordinatorInstanceId, keys, names],
  );

  return { chain, tasks, tickets, keys, names, fleets, bridges, machines, isLoading: summary.isLoading || list.isLoading, error: summary.error || list.error };
}
