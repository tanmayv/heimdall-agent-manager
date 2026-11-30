import { normalizeMarkdownSource, renderInlineMarkdown } from '../markdownRender';
import type { AttentionItem, AttentionLink, AttentionPlanRef } from '../../api/endpoints/attention';

/** Match the shared REQ-ASK tokens on decrypted names as well as plaintext. */
const ID = /\b(?:act|agt|art|arun|bda|bdl|bfam|bot|brg|btk|blk|cap|cha|chain|chat|chb|chm|cmd|cmt|crd|dir|evt|fleet|hlat|icmt|inst|iss|launch|lease|lsp|lspcfg|mem|msg|proj|proposal|psub|ptr|sh|snb|sub|task|tmpl|trg|usr|wdep|wfd|winput|wrun)_[a-z0-9_-]+\b/gi;
const HASH = /\b(?=[a-f0-9]{7,}\b)(?=[a-f0-9]*[a-f])(?=[a-f0-9]*[0-9])[a-f0-9]+\b|\b(?:[a-f0-9]{40}|[a-f0-9]{64}|[a-z][a-z0-9_]*_[a-f0-9]{12,})\b/gi;

/** Text without IDs, hashes and sealed tokens. */
export function withoutIds(value: string, refs: readonly unknown[] = []): string {
  const privateRefs = new Set(refs.filter((ref): ref is string => typeof ref === 'string' && ref.length >= 5));
  return value.replace(/vault:[^\s]+/g, '')
    .replace(/[a-z0-9_-]+/gi, (word) => privateRefs.has(word) ? '' : word)
    .replace(ID, '').replace(HASH, '');
}

export function cardText(value: unknown, max: number, refs: readonly unknown[] = []): string {
  if (typeof value !== 'string') return '';
  const clean = withoutIds(value, refs).replace(/\s+/g, ' ').trim();
  const chars = Array.from(clean);
  return chars.length > max ? chars.slice(0, max - 1).join('').trimEnd() + '…' : clean;
}

/** Gist lines as inline Markdown. Only the text shown loses IDs: a link keeps its address. */
export function cardGist(item: AttentionItem): string[] {
  const refs = Object.values(item.action_refs);
  return (Array.isArray(item.gist) ? item.gist : []).slice(0, 3)
    .filter((line) => cardText(line, 120, refs))
    // The hub allows 120 characters; the cut is only for older rows.
    .map((line) => renderInlineMarkdown(Array.from(line.replace(/vault:[^\s]+/g, '')).slice(0, 240).join(''), (text) => withoutIds(text, refs)));
}

const HEADLINE_MAX = 90;
/** A line that is a block of its own: list, quote, table, fence, indented code, raw HTML. */
const BLOCK = /^(?:\s{4}|\t|\s*(?:[-*+]\s|\d+[.)]\s|[>|<]|```|~~~))/;
const ENTITIES: Record<string, string> = { '&amp;': '&', '&lt;': '<', '&gt;': '>', '&quot;': '"', '&#39;': "'" };

/**
 * A chat question whose first line can stand as the card's headline: that line
 * as plain text, and the message after it. null when the line is no plain
 * sentence of its own or the headline would lose part of it (a link, an ID, its end).
 */
export function chatLead(source: string, refs: readonly unknown[] = []): { headline: string; rest: string } | null {
  const [line, ...after] = normalizeMarkdownSource(source).replace(/\r\n?/g, '\n').replace(/^(?:[ \t]*\n)+/, '').split('\n');
  const next = after[0] ?? '';
  // Text right below is the same paragraph, a rule makes it a heading, and dashes a table.
  if (BLOCK.test(line) || /^\s*(?:-{2,}|=+|[-*_](?:\s+[-*_]){2,})\s*$/.test(line)) return null;
  const isHeading = /^#{1,6}\s/.test(line);
  if (!isHeading && next.trim() && !/^\s{0,3}(?:[-*+]\s|\d+[.)]\s|>|```|~~~|#{1,6}\s)/.test(next)) return null;
  const html = renderInlineMarkdown(line.replace(/^#{1,6}\s+(.*?)(?:\s+#+)?\s*$/, '$1'));
  if (/<(?:a|button)\b/.test(html)) return null;
  const headline = html.replace(/<[^>]+>/g, '').replace(/&(?:amp|lt|gt|quot|#39);/g, (entity) => ENTITIES[entity]).replace(/\s+/g, ' ').trim();
  if (!headline || /[*`~|]|__|\[id\]|\]\(/.test(headline) || cardText(headline, HEADLINE_MAX, refs) !== headline) return null;
  return { headline, rest: `${after.join('\n')}\n` };
}

export function cardChainId(item: AttentionItem): string {
  return item.context.chain_id || ('chain_id' in item.action_refs ? item.action_refs.chain_id : '') || '';
}

/** The group a memory shares a card with. One an agent has or returned stands alone, with its recommendation. */
function memoryGroup(item: AttentionItem): string {
  return item.kind === 'memory' && item.memory_group && !item.assignment ? cardChainId(item) || item.memory_group : '';
}

/** One entry per card, in the given order. Memories of one chain share a card; each keeps its own guard. */
export function groupCards(items: readonly AttentionItem[]): AttentionItem[][] {
  const cards: AttentionItem[][] = [];
  const memories = new Map<string, AttentionItem[]>();
  for (const item of items) {
    const key = memoryGroup(item);
    if (!key) { cards.push([item]); continue; }
    const members = memories.get(key);
    if (members) members.push(item);
    else {
      const group = [item];
      memories.set(key, group);
      cards.push(group);
    }
  }
  return cards;
}

/** Stays the same while a group loses members, so the shown card keeps its place. */
export function cardKey(members: readonly AttentionItem[]): string {
  const group = memoryGroup(members[0]);
  return group ? `memory:${group}` : members[0].card_id;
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

/** Where Open goes, when one of the card's links can go there too. */
export function linkedSource(item: AttentionItem): string {
  if (item.kind === 'task') return `task:${item.action_refs.task_id}`;
  if (item.kind === 'message') return `chat:${item.action_refs.conversation_id}`;
  if (item.kind === 'approval' && item.action_refs.task_id && cardChainId(item)) return `task:${item.action_refs.task_id}`;
  return '';
}

/** The card already shows a link to this target, so no button repeats it. */
export function linksTo(links: readonly CompactLink[], target: string): boolean {
  return Boolean(target) && links.some((link) => `${link.kind}:${link.id}` === target);
}
