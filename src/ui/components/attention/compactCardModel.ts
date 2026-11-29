import type { AttentionItem, AttentionLink, AttentionPlanRef } from '../../api/endpoints/attention';

/** Match the shared REQ-ASK tokens on decrypted names as well as plaintext. */
const ID = /\b(?:act|agt|art|arun|bda|bdl|bfam|bot|brg|btk|blk|cap|cha|chain|chat|chb|chm|cmd|cmt|crd|dir|evt|fleet|hlat|icmt|inst|iss|launch|lease|lsp|lspcfg|mem|msg|proj|proposal|psub|ptr|sh|snb|sub|task|tmpl|trg|usr|wdep|wfd|winput|wrun)_[a-z0-9_-]+\b/gi;
const HASH = /\b(?=[a-f0-9]{7,}\b)(?=[a-f0-9]*[a-f])(?=[a-f0-9]*[0-9])[a-f0-9]+\b|\b(?:[a-f0-9]{40}|[a-f0-9]{64}|[a-z][a-z0-9_]*_[a-f0-9]{12,})\b/gi;
export function cardText(value: unknown, max: number, refs: readonly unknown[] = []): string {
  if (typeof value !== 'string') return '';
  const privateRefs = new Set(refs.filter((ref): ref is string => typeof ref === 'string' && ref.length >= 5));
  const clean = value.replace(/vault:[^\s]+/g, '')
    .replace(/[a-z0-9_-]+/gi, (word) => privateRefs.has(word) ? '' : word)
    .replace(ID, '').replace(HASH, '').replace(/\s+/g, ' ').trim();
  const chars = Array.from(clean);
  return chars.length > max ? chars.slice(0, max - 1).join('').trimEnd() + '…' : clean;
}

export function cardGist(item: AttentionItem): string[] {
  return (Array.isArray(item.gist) ? item.gist : []).slice(0, 3)
    .map((line) => cardText(line, 120, Object.values(item.action_refs))).filter(Boolean);
}

export function cardChainId(item: AttentionItem): string {
  return item.context.chain_id || ('chain_id' in item.action_refs ? item.action_refs.chain_id : '') || '';
}

export type AttentionCardStack = { key: string; title: string; cards: AttentionItem[][] };

/** The first (most urgent) row sets the stack position. Keep each memory guard. */
export function stackAttention(items: readonly AttentionItem[]): AttentionCardStack[] {
  const stacks = new Map<string, AttentionCardStack>();
  const memories = new Map<string, AttentionItem[]>();
  for (const item of items) {
    const chainId = cardChainId(item);
    const key = chainId || 'standalone';
    let stack = stacks.get(key);
    if (!stack) {
      stack = { key, title: item.context.chain_title || (chainId ? 'Task chain' : 'Other attention'), cards: [] };
      stacks.set(key, stack);
    }
    if (item.kind === 'memory' && item.memory_group) {
      let members = memories.get(key);
      if (!members) {
        members = [];
        memories.set(key, members);
        stack.cards.push(members);
      }
      members.push(item);
    } else stack.cards.push([item]);
  }
  return [...stacks.values()];
}

export type CompactLink =
  | { kind: 'artifact' | 'task' | 'chat'; id: string; label: string }
  | { kind: 'plan'; id: string; label: string; plan: AttentionPlanRef };

export function namedLinks(item: AttentionItem): CompactLink[] {
  const links: CompactLink[] = [];
  const seen = new Set<string>();
  const refs = Object.values(item.action_refs);
  const plans = Array.isArray(item.plan_refs) ? item.plan_refs : [];
  for (const plan of plans) {
    const label = cardText(plan?.label, 40, [...refs, plan?.task_id]) || 'Plan';
    if (plan?.kind === 'plan' && typeof plan.task_id === 'string' && plan.task_id &&
      Number.isSafeInteger(plan.attempt_no) && plan.attempt_no > 0) {
      links.push({ kind: 'plan', id: `${plan.task_id}:${plan.attempt_no}`, label, plan });
    }
    if (links.length >= 3) return links;
  }

  const declared: AttentionLink[] = Array.isArray(item.links) ? item.links : [];
  const defaults: AttentionLink[] = item.kind === 'task'
    ? [{ label: 'Ticket', ref: `task:${item.action_refs.task_id}` }]
    : item.kind === 'message' ? [{ label: 'Chat', ref: `chat:${item.action_refs.conversation_id}` }] : [];
  for (const link of [...declared, ...defaults]) {
    const match = typeof link?.ref === 'string' && /^(artifact:\/\/|task:|chat:)([A-Za-z0-9_-]+)$/.exec(link.ref);
    if (!match || seen.has(link.ref)) continue;
    const kind = match[1].startsWith('artifact') ? 'artifact' : match[1] === 'task:' ? 'task' : 'chat';
    if (kind === 'artifact' && !match[2].startsWith('art_')) continue;
    const label = cardText(link.label, 40, [...refs, match[2]]) || (kind === 'artifact' ? 'Artifact' : kind === 'task' ? 'Ticket' : 'Chat');
    links.push({ kind, id: match[2], label });
    seen.add(link.ref);
    if (links.length >= 3) break;
  }
  return links;
}
