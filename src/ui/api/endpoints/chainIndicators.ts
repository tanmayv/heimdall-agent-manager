import { cookieJsonFetch } from '../cookieFetch';

/** Mirrors domain.Chain_Task_Tally: published tasks; an open blocked or held
 * task counts as blocked, not under its state. */
export type ChainTaskTally = {
  total: number; done: number; inReview: number; inProgress: number;
  ready: number; backlog: number; blocked: number; cancelled: number;
};

/** Mirrors domain.Chain_Indicators (grouped chain list rows and
 * GET /chain-indicators). */
export type ChainIndicators = {
  chainId: string;
  tasks: ChainTaskTally;
  /** Pending attention cards (Actions) for the chain. */
  needsYou: number;
  agentsRunning: number;
  agentsStopped: number;
  /** Unread in the coordinator's conversation. */
  unread: number;
  /** Unread in every other conversation of the chain. */
  unreadOther: number;
  /** Repo-task work not yet landed. */
  toLand: number;
  /** What the chain produced. */
  artifacts: number;
  prs: number;
  lastActivityAt: string;
};

/** Mirrors domain.Chain_Sidebar_Agent (GET /task-chains/{id}/sidebar-agents). */
export type ChainSidebarAgent = {
  agentInstanceId: string;
  agentId: string;
  displayName: string;
  role: string;
  runtimeStatus: string;
  running: boolean;
  coordinator: boolean;
  currentTaskId: string;
  currentTaskTitle: string;
  conversationId: string;
  lastActivityAt: string;
  unread: number;
};

const count = (value: unknown) => {
  const n = Number(value);
  return Number.isFinite(n) && n > 0 ? Math.floor(n) : 0;
};
const text = (value: unknown) => (typeof value === 'string' ? value : '');

export function normalizeChainIndicators(raw: any): ChainIndicators | undefined {
  if (!raw || typeof raw !== 'object' || !text(raw.chain_id)) return undefined;
  const t = raw.tasks || {};
  return {
    chainId: raw.chain_id,
    tasks: {
      total: count(t.total), done: count(t.done), inReview: count(t.in_review), inProgress: count(t.in_progress),
      ready: count(t.ready), backlog: count(t.backlog), blocked: count(t.blocked), cancelled: count(t.cancelled),
    },
    needsYou: count(raw.needs_you),
    agentsRunning: count(raw.agents_running),
    agentsStopped: count(raw.agents_stopped),
    unread: count(raw.unread),
    unreadOther: count(raw.unread_other),
    toLand: count(raw.to_land),
    artifacts: count(raw.artifacts),
    prs: count(raw.prs),
    lastActivityAt: text(raw.last_activity_at),
  };
}

export function normalizeChainSidebarAgent(raw: any): ChainSidebarAgent | undefined {
  if (!raw || typeof raw !== 'object' || !text(raw.agent_instance_id)) return undefined;
  return {
    agentInstanceId: raw.agent_instance_id,
    agentId: text(raw.agent_id),
    displayName: text(raw.display_name),
    role: text(raw.role),
    runtimeStatus: text(raw.runtime_status),
    running: raw.running === true,
    coordinator: raw.coordinator === true,
    currentTaskId: text(raw.current_task_id),
    currentTaskTitle: text(raw.current_task_title),
    conversationId: text(raw.conversation_id),
    lastActivityAt: text(raw.last_activity_at),
    unread: count(raw.unread),
  };
}

const rows = (data: any) => (Array.isArray(data) ? data : Array.isArray(data?.data) ? data.data : []);

/** GET /chain-indicators?ids=…: rows for the listed chains the caller owns. */
export async function fetchChainIndicators(chainIds: string[], signal?: AbortSignal): Promise<ChainIndicators[]> {
  const ids = [...new Set(chainIds.filter(Boolean))].slice(0, 200);
  if (!ids.length) return [];
  const data = await cookieJsonFetch('/chain-indicators?' + new URLSearchParams({ ids: ids.join(',') }), { signal });
  return rows(data).map(normalizeChainIndicators).filter(Boolean) as ChainIndicators[];
}

/** GET /task-chains/{id}/sidebar-agents: the chain's instances, coordinator first. */
export async function fetchChainSidebarAgents(chainId: string, signal?: AbortSignal): Promise<ChainSidebarAgent[]> {
  const data = await cookieJsonFetch(`/task-chains/${encodeURIComponent(chainId)}/sidebar-agents`, { signal });
  return rows(data).map(normalizeChainSidebarAgent).filter(Boolean) as ChainSidebarAgent[];
}
