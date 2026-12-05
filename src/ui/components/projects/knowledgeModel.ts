import type { ClaimSource, KnowledgeTopic, TopicClaim } from '../../api/endpoints/knowledgeTopics';
import { buildRouteHash } from '../../utils/appLocation';

export type KnowledgeScope = 'All' | 'Project' | 'Global';

export function knowledgeHref(projectId = '', topicId = '') {
  const path = projectId ? `/projects/${encodeURIComponent(projectId)}/knowledge` : '/knowledge';
  return buildRouteHash(path, topicId ? new URLSearchParams({ topic: topicId }).toString() : '');
}

export const sourceKey = ({ kind, id }: ClaimSource) => JSON.stringify([kind, id]);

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

export function parseClaims(input: string, previous: TopicClaim[]): TopicClaim[] {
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
  const texts = bullets.map((text) => text.trim()).filter(Boolean);
  // Keep sources on unchanged bullets, even if reordered. A changed bullet
  // keeps its sources only when it is the sole unmatched bullet on both sides.
  const remaining = [...previous];
  const pairs = texts.map((text) => {
    const index = remaining.findIndex((claim) => claim.text.trim() === text);
    return { text, before: index >= 0 ? remaining.splice(index, 1)[0] : undefined };
  });
  const singleEdit = remaining.length === 1 && pairs.filter((pair) => !pair.before).length === 1;
  return pairs.map(({ text, before }) =>
    before || { text, sources: singleEdit ? remaining[0].sources : [] });
}
