import type { Project } from '../../api/endpoints/projects';
import type { ChainIndicators } from '../../api/endpoints/chainIndicators';
import type { ChainListItem } from '../../api/endpoints/tasks';
import { VERDICT_META, WARNING_TONE, shortAge } from '../shell/sidebarChainModel';

/**
 * One coordinator per project, many small chains: which group a chain belongs
 * to, the short line under its name, the project's status line, and which
 * messages of the project's chat belong to a chain. Pure helpers shared by the
 * sidebar, the chains panel and the chat.
 */

export type ProjectChainGroupId = 'waiting' | 'working' | 'idle' | 'resolved';

export const PROJECT_CHAIN_GROUPS: { id: ProjectChainGroupId; label: string }[] = [
  { id: 'waiting', label: 'Waiting on you' },
  { id: 'working', label: 'Working' },
  { id: 'idle', label: 'Idle' },
  { id: 'resolved', label: 'Resolved' },
];

const plural = (n: number, one: string, many = `${one}s`) => `${n} ${n === 1 ? one : many}`;

export function isChainOpen(chain: Pick<ChainListItem, 'status'>): boolean {
  return !chain.status || chain.status === 'active';
}

/**
 * The coordinator runs all of these chains, so its own process says nothing
 * about one of them: a chain is working when a ticket of it is in progress or
 * in review and someone is there to do it.
 */
export function projectChainGroup(chain: Pick<ChainListItem, 'status'>, ind: ChainIndicators | undefined): ProjectChainGroupId {
  if (!isChainOpen(chain)) return 'resolved';
  if (!ind) return 'idle';
  if (ind.needsYou > 0) return 'waiting';
  return ind.tasks.inProgress + ind.tasks.inReview > 0 && ind.agentsRunning > 0 ? 'working' : 'idle';
}

/** The line under a chain's name. Empty when the group already says it all. */
export function projectChainLine(chain: Pick<ChainListItem, 'status'>, ind: ChainIndicators | undefined): string {
  const group = projectChainGroup(chain, ind);
  if (group === 'resolved') return chain.status === 'cancelled' ? 'Cancelled' : '';
  if (!ind) return '';
  const t = ind.tasks;
  if (group === 'waiting') return ind.needsYou === 1 ? '1 item needs you' : `${ind.needsYou} items need you`;
  if (group === 'working') {
    return [t.inProgress ? `${t.inProgress} in progress` : '', t.inReview ? `${t.inReview} in review` : ''].filter(Boolean).join(', ');
  }
  if (t.blocked) return `${plural(t.blocked, 'ticket')} blocked`;
  if (t.inProgress + t.inReview > 0) return 'Waiting for an agent';
  if (!t.total) return 'Not started';
  if (t.done + t.cancelled === t.total) return 'All tickets done';
  return t.ready ? `${t.ready} up next` : t.done ? 'Nothing in progress' : 'Not started';
}

export function projectChainGlyph(chain: Pick<ChainListItem, 'status'>, ind: ChainIndicators | undefined) {
  const group = projectChainGroup(chain, ind);
  if (group === 'waiting') return { ...VERDICT_META.needs_you };
  if (group === 'working') return { ...VERDICT_META.running };
  if (group === 'resolved') {
    if (chain.status === 'cancelled') return { icon: 'close' as const, tone: 'text-muted', label: 'Cancelled' };
    return chain.status === 'completed' || chain.status === 'done'
      ? { ...VERDICT_META.done, label: 'Done' }
      : { ...VERDICT_META.done, tone: 'text-muted', label: 'Closed' };
  }
  return ind?.tasks.blocked ? { ...VERDICT_META.blocked } : { ...VERDICT_META.idle };
}

/** "2/4 · 4m"; a resolved chain shows its age alone. */
export function projectChainMeta(chain: Pick<ChainListItem, 'status' | 'updatedAt'>, ind: ChainIndicators | undefined, now: number): string {
  const age = shortAge(ind?.lastActivityAt || chain.updatedAt, now);
  const total = ind ? ind.tasks.total - ind.tasks.cancelled : 0;
  if (!isChainOpen(chain) || !total) return age;
  return [`${ind!.tasks.done}/${total}`, age].filter(Boolean).join(' · ');
}

export interface ProjectChainRow { chain: ChainListItem; indicators?: ChainIndicators }

/** The panel's groups in order, newest first in each; empty groups are left out. */
export function groupProjectChains(
  chains: readonly ChainListItem[], indicatorsOf: (chain: ChainListItem) => ChainIndicators | undefined, homeChainId = '',
): { id: ProjectChainGroupId; label: string; rows: ProjectChainRow[] }[] {
  const rows = new Map<ProjectChainGroupId, ProjectChainRow[]>();
  for (const chain of chains) {
    if (chain.chainId === homeChainId) continue;
    const indicators = indicatorsOf(chain);
    const id = projectChainGroup(chain, indicators);
    rows.set(id, [...(rows.get(id) ?? []), { chain, indicators }]);
  }
  return PROJECT_CHAIN_GROUPS.filter(g => rows.has(g.id)).map(g => ({ ...g, rows: rows.get(g.id)! }));
}

/* ---- Sidebar ---- */

export interface ProjectStatus { text: string; tone: string }

/** One line under a project's name: what needs you, else what is moving. */
export function projectStatus(project: Pick<Project, 'coordinator_chain_id'>, rows: readonly ProjectChainRow[], needsYou = 0): ProjectStatus {
  const count = { waiting: 0, working: 0, blocked: 0, open: 0 };
  for (const { chain, indicators } of rows) {
    if (chain.chainId === project.coordinator_chain_id && !indicators?.needsYou) continue;
    const group = projectChainGroup(chain, indicators);
    if (group === 'resolved') continue;
    count.open += 1;
    if (group === 'waiting') count.waiting += 1;
    else if (group === 'working') count.working += 1;
    else if (indicators?.tasks.blocked) count.blocked += 1;
  }
  const waiting = Math.max(count.waiting, needsYou);
  const working = count.working ? `${plural(count.working, 'chain')} working` : '';
  if (waiting) return { text: [waiting === 1 ? '1 needs you' : `${waiting} need you`, working].filter(Boolean).join(' · '), tone: WARNING_TONE };
  if (count.blocked) return { text: [`${count.blocked} blocked`, working].filter(Boolean).join(' · '), tone: WARNING_TONE };
  if (working) return { text: working, tone: 'text-info' };
  if (count.open) return { text: plural(count.open, 'open chain'), tone: 'text-muted' };
  return { text: project.coordinator_chain_id ? 'Quiet' : 'No coordinator yet', tone: 'text-muted' };
}

/** Projects the sidebar lists: active, without the built-in one for loose chats. Those with a coordinator come first. */
export function sidebarProjects(projects: readonly any[]): Project[] {
  const listed = projects.filter(p => p?.project_id && String(p.state || 'active').toLowerCase() === 'active'
    && !p.is_default_conversations && p.slug !== 'conversation') as Project[];
  return [...listed.filter(p => p.coordinator_chain_id), ...listed.filter(p => !p.coordinator_chain_id)];
}

export function newProjectCoordinatorSearch(projectId: string): string {
  return new URLSearchParams({ intent: 'agent', project_id: projectId, coordinator: '1' }).toString();
}

/* ---- Chat ---- */

interface ChainMessage { messageId: string; isUser: boolean; createdUnixMs: number; metadata?: any; peer?: unknown }

export function messageChainIds(message: { metadata?: any }): string[] {
  const ids = message.metadata?.chain_ids;
  return Array.isArray(ids) ? [...new Set(ids.filter((id): id is string => typeof id === 'string' && id !== ''))] : [];
}

/** How long after a chain is created its first mention still counts as starting it. */
export const CHAIN_START_MS = 30 * 60 * 1000;

export interface MessageChains { started: string[]; about: string[] }

/**
 * For each coordinator message, the chains it started (shown below it) and the
 * ones it is about (shown above it). A chain is started by the first loaded
 * message that names it, when that message follows the chain's creation closely.
 */
export function chainsByMessage(messages: readonly ChainMessage[], chains: readonly Pick<ChainListItem, 'chainId' | 'createdAt'>[]): Map<string, MessageChains> {
  const created = new Map(chains.map(c => [c.chainId, Date.parse(c.createdAt || '')]));
  const seen = new Set<string>();
  const out = new Map<string, MessageChains>();
  for (const message of messages) {
    if (message.isUser) continue;
    const entry: MessageChains = { started: [], about: [] };
    for (const id of messageChainIds(message)) {
      const at = created.get(id);
      if (at === undefined) continue;
      const age = message.createdUnixMs - at;
      // The two clocks are the same hub's, so a small negative age is rounding only.
      const starts = !seen.has(id) && age >= -5000 && age <= CHAIN_START_MS;
      seen.add(id);
      (starts ? entry.started : entry.about).push(id);
    }
    if (entry.started.length || entry.about.length) out.set(message.messageId, entry);
  }
  return out;
}

/**
 * The messages to show for one chain: those that name it, and the coordinator's
 * untagged replies to a user message that named it, so an answer is never hidden.
 */
export function messagesForChain<T extends ChainMessage>(messages: readonly T[], chainId: string): T[] {
  let inherits = false;
  return messages.filter(message => {
    const ids = messageChainIds(message);
    const names = ids.includes(chainId);
    if (message.isUser) inherits = names;
    // What another project's coordinator said answers nobody here.
    if (message.peer) return false;
    return names || (!message.isUser && !ids.length && inherits);
  });
}
