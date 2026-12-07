import type { ClaimSource, KnowledgeTopic, TopicClaim } from '../../api/endpoints/knowledgeTopics';
import { buildRouteHash } from '../../utils/appLocation';

export type KnowledgeScope = 'All' | 'Project' | 'Global';

export function knowledgeHref(projectId = '', topicId = '') {
  const path = projectId ? `/projects/${encodeURIComponent(projectId)}/knowledge` : '/knowledge';
  return buildRouteHash(path, topicId ? new URLSearchParams({ topic: topicId }).toString() : '');
}

export const sourceKey = ({ kind, id }: ClaimSource) => JSON.stringify([kind, id]);

// Status labels shown under a topic. Broken (repeated claims) and Stale need
// attention and use the warning tone.
export function topicHealth(topic: KnowledgeTopic): { label: string; warning: boolean } {
  const label = [
    topic.archived && 'Archived',
    topic.locked && 'Locked',
    topic.health?.malformed && 'Broken',
    topic.health?.possibly_stale && 'Stale',
    topic.health?.retrieved_never_cited && 'Never cited',
  ].filter(Boolean).join(' · ');
  return { label, warning: Boolean(topic.health?.malformed || topic.health?.possibly_stale) };
}

export function topicSources(topic: KnowledgeTopic): ClaimSource[] {
  const sources = new Map<string, ClaimSource>();
  for (const section of topic.sections) {
    for (const claim of section.claims) {
      for (const source of claim.sources) sources.set(sourceKey(source), source);
    }
  }
  return [...sources.values()];
}

export function shortAnswer(topic: KnowledgeTopic) {
  return topic.sections[0]?.claims[0]?.text || '';
}

export function sortTopics(topics: KnowledgeTopic[]) {
  return [...topics].sort((a, b) =>
    Number(!!a.archived) - Number(!!b.archived) ||
    Number(b.header.pinned) - Number(a.header.pinned) ||
    b.header.last_updated.localeCompare(a.header.last_updated) ||
    a.header.title.localeCompare(b.header.title) ||
    a.topic_id.localeCompare(b.topic_id));
}

export function filterTopics(topics: KnowledgeTopic[], scope: KnowledgeScope, query: string) {
  const term = query.trim().toLocaleLowerCase();
  return topics.filter((topic) =>
    (scope === 'All' || Boolean(topic.project_id) === (scope === 'Project')) &&
    (!term || [topic.header.title, shortAnswer(topic)].some((text) => text.toLocaleLowerCase().includes(term))));
}

export function topicSlug(title: string) {
  return title.normalize('NFKD').replace(/\p{M}/gu, '').toLowerCase()
    .replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '').slice(0, 80).replace(/-$/, '') || 'topic';
}

// Continuation lines are indented so existing multi-line claims round-trip,
// including a line that happens to start with "- ". New bullets start with "- ".
export function formatClaims(claims: TopicClaim[]) {
  return claims.map(({ text }) => '- ' + text.replaceAll('\n', '\n  ')).join('\n');
}


function parseBulletText(input: string): string[] {
  const bullets: string[] = [];
  for (const line of input.split('\n')) {
    if (/^-\s/.test(line) || line === '-') {
      bullets.push(line.slice(2));
    } else if (bullets.length) {
      bullets[bullets.length - 1] += '\n' + line.replace(/^  /, '');
    } else {
      bullets.push(line);
    }
  }
  return bullets.map((text) => text.trim()).filter(Boolean);
}

function groupByText(texts: string[]) {
  const groups = new Map<string, number[]>();
  texts.forEach((text, index) => {
    const prior = groups.get(text);
    if (prior) prior.push(index);
    else groups.set(text, [index]);
  });
  return groups;
}

function words(text: string) {
  return new Set(text.toLocaleLowerCase().match(/[\p{L}\p{N}]+/gu) || []);
}

function similarity(existing: Set<string>, edited: Set<string>) {
  let shared = 0;
  let substantial = false;
  for (const word of existing) {
    if (!edited.has(word)) continue;
    shared += 1;
    substantial ||= word.length >= 3;
  }
  return substantial ? 2 * shared / (existing.size + edited.size) : 0;
}

export function reconcileClaims(input: string, previous: TopicClaim[]): { claims: TopicClaim[]; unresolved: TopicClaim[] } {
  const texts = parseBulletText(input);
  const edits = texts.map((text): TopicClaim => ({ text, sources: [] }));
  const used = new Set<number>();
  const matched = new Set<number>();
  const pair = (before: number, after: number) => {
    used.add(before);
    matched.add(after);
    const original = previous[before];
    edits[after] = original.text.trim() === texts[after]
      ? original : { text: texts[after], sources: original.sources };
  };

  const oldGroups = groupByText(previous.map((claim) => claim.text.trim()));
  const newGroups = groupByText(texts);
  const ambiguousText = new Set<string>();
  for (const [text, oldIndices] of oldGroups) {
    const newIndices = newGroups.get(text);
    if (!newIndices) continue;
    if (oldIndices.length === newIndices.length) {
      // Unchanged bullets may move. If repeated text has unchanged multiplicity,
      // preserve relative order within that group.
      oldIndices.forEach((index, n) => pair(index, newIndices[n]));
    } else {
      // Inserting/deleting one copy of identical text cannot identify whose
      // sources belong to the surviving copies.
      ambiguousText.add(text);
    }
  }

  const oldRemaining = previous.flatMap((claim, index) => !used.has(index) && !ambiguousText.has(claim.text.trim())
    ? [{ index, terms: words(claim.text) }] : []);
  const newRemaining = texts.flatMap((text, index) => !matched.has(index) && !ambiguousText.has(text)
    ? [{ index, terms: words(text) }] : []);

  // Match recognizable rewrites only if each side clearly prefers the other.
  // Exact matches above remove unchanged and moved lines first. Keep this
  // bounded for very large pastes, where manual resolution is safer anyway.
  if (oldRemaining.length * newRemaining.length <= 4096) {
    type Match = { index: number; score: number; nextScore: number };
    const oldBest = new Map<number, Match>();
    const newBest = new Map<number, Match>();
    const consider = (best: Map<number, Match>, from: number, to: number, score: number) => {
      const current = best.get(from);
      if (!current || score > current.score) best.set(from, { index: to, score, nextScore: current?.score || 0 });
      else current.nextScore = Math.max(current.nextScore, score);
    };
    for (const old of oldRemaining) for (const edit of newRemaining) {
      const score = similarity(old.terms, edit.terms);
      consider(oldBest, old.index, edit.index, score);
      consider(newBest, edit.index, old.index, score);
    }
    const clear = (match: Match) => match.score >= 0.5 && match.score - match.nextScore >= 0.1;
    for (const [index, candidate] of oldBest) {
      const reverse = newBest.get(candidate.index);
      if (reverse?.index === index && clear(candidate) && clear(reverse)) pair(index, candidate.index);
    }
  }
  return {
    claims: edits,
    unresolved: previous.filter((claim, index) => !used.has(index) && claim.sources.length > 0),
  };
}
