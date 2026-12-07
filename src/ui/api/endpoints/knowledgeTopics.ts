import { cookieJsonFetch, cookieMutation } from '../cookieFetch';
import { decryptVaultText, encryptVaultText, parseVaultEnvelope, type VaultKeyring } from '../../utils/vaultCrypto';

export type TopicHeader = { key: string; title: string; pinned: boolean; last_updated: string; last_verified: string };
export const claimSourceKinds = ['chat_message', 'task', 'decision', 'commit', 'file', 'memory', 'chain', 'conversation', 'agent_instance'] as const;
export type ClaimSource = { kind: typeof claimSourceKinds[number]; id: string };
export type TopicHealth = { possibly_stale: boolean; retrieved_never_cited: boolean; malformed: boolean };
export type TopicClaim = { text: string; sources: ClaimSource[] };
export type TopicSection = { title: string; claims: TopicClaim[]; last_updated: string };
type TopicMeta = { topic_id: string; project_id: string; template_id: string; revision: number; archived?: boolean };
type SealedTopic = TopicMeta & { header: string; sealed_key: string; freshness?: string; sealed_health?: string; sections?: string[] };
export type KnowledgeTopic = TopicMeta & { header: TopicHeader; sections: TopicSection[]; unreadableSections?: number; locked?: boolean; health?: TopicHealth };
type TopicPage = { topics: SealedTopic[] | null; next_id: string };
type TopicWrite =
  | { action: 'create'; topic: KnowledgeTopic }
  | { action: 'replace' | 'pin' | 'metadata'; topic: KnowledgeTopic };

const topicKeyPattern = /^[a-z0-9](?:[a-z0-9-]{0,78}[a-z0-9])?$/;

async function openText(token: string, key: VaultKeyring): Promise<string> {
  const parsed = parseVaultEnvelope(token);
  parsed.payload.fill(0);
  return decryptVaultText(token, key);
}

async function openJson(token: string, key: VaultKeyring): Promise<unknown> {
  return JSON.parse(await openText(token, key));
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function nonBlank(value: unknown): value is string {
  return typeof value === 'string' && value.trim().length > 0;
}

function sourceKind(value: unknown): value is ClaimSource['kind'] {
  return claimSourceKinds.some((kind) => kind === value);
}

function readHeader(value: unknown, slug: string): TopicHeader | undefined {
  if (!topicKeyPattern.test(slug) || !isRecord(value) || !nonBlank(value.title) ||
      typeof value.pinned !== 'boolean' || typeof value.last_updated !== 'string' ||
      typeof value.last_verified !== 'string') return;
  return {
    key: slug, title: value.title, pinned: value.pinned,
    last_updated: value.last_updated, last_verified: value.last_verified,
  };
}

function readSection(value: unknown): TopicSection | undefined {
  if (!isRecord(value) || !nonBlank(value.title) ||
      typeof value.last_updated !== 'string' || !Array.isArray(value.claims) || !value.claims.length) return;

  const claims: TopicClaim[] = [];
  for (const claim of value.claims) {
    if (!isRecord(claim) || !nonBlank(claim.text)) return;
    // A source-free claim is valid. Native writers encode an unset slice as null.
    const refs = claim.sources ?? [];
    if (!Array.isArray(refs)) return;
    const sources: ClaimSource[] = [];
    for (const ref of refs) {
      if (!isRecord(ref) || !sourceKind(ref.kind) || !nonBlank(ref.id)) return;
      sources.push({ kind: ref.kind, id: ref.id });
    }
    claims.push({ text: claim.text, sources });
  }
  return { title: value.title, last_updated: value.last_updated, claims };
}

export async function openKnowledgeTopic(raw: SealedTopic, key: VaultKeyring): Promise<KnowledgeTopic> {
  const header = readHeader(await openJson(raw.header, key), await openText(raw.sealed_key, key));
  if (!header) throw new Error('This topic could not be opened.');
  if (raw.freshness) {
    const stamp = await openJson(raw.freshness, key).catch(() => '');
    if (typeof stamp === 'string' && stamp > header.last_updated) header.last_updated = stamp;
  }

  const opened = await Promise.allSettled((raw.sections || []).map((section) => openJson(section, key)));
  const sections: TopicSection[] = [];
  for (const result of opened) {
    if (result.status !== 'fulfilled') continue;
    const section = readSection(result.value);
    if (section) sections.push(section);
  }
  const health = raw.sealed_health ? await openJson(raw.sealed_health, key).catch(() => undefined) : undefined;
  return { ...raw, header, sections, unreadableSections: opened.length - sections.length,
    health: isRecord(health) ? { possibly_stale: health.possibly_stale === true,
      retrieved_never_cited: health.retrieved_never_cited === true, malformed: health.malformed === true } : undefined };

}

export async function listKnowledgeTopics(project: string, key: VaultKeyring, signal?: AbortSignal, includeArchived = false): Promise<KnowledgeTopic[]> {
  const rows: KnowledgeTopic[] = [];
  let cursor = '';
  do {
    const params = new URLSearchParams({ project_id: project, after_id: cursor });
    if (includeArchived) params.set('include_archived', 'true');
    const page: TopicPage = await cookieJsonFetch(`/knowledge-topics?${params}`, { signal });
    rows.push(...await Promise.all((page.topics || []).filter((row) => includeArchived || !row.archived).map((row) => openKnowledgeTopic(row, key).catch(() => ({
      topic_id: row.topic_id, project_id: row.project_id, template_id: row.template_id, revision: row.revision, archived: row.archived, locked: true,
      header: { key: '', title: 'Encrypted topic', pinned: false, last_updated: '', last_verified: '' }, sections: [],
    })))));
    if (page.next_id && page.next_id <= cursor) throw new Error('Invalid knowledge topic cursor.');
    cursor = page.next_id;
  } while (cursor);
  return rows;
}

export async function getKnowledgeTopic(id: string, key: VaultKeyring, signal?: AbortSignal, includeArchived = false): Promise<KnowledgeTopic> {
  const params = new URLSearchParams({ topic_id: id });
  if (includeArchived) params.set('include_archived', 'true');
  return openKnowledgeTopic(await cookieJsonFetch(`/knowledge-topics?${params}`, { signal }), key);
}

export function setKnowledgeTopicArchived(topic: Pick<TopicMeta, 'topic_id' | 'revision'>, archived: boolean) {
  return cookieMutation('/knowledge-topics', 'POST', { write: {
    action: archived ? 'archive' : 'unarchive', topic_id: topic.topic_id, expected_revision: topic.revision,
  } });
}

export async function writeKnowledgeTopic(input: TopicWrite, key: VaultKeyring) {
  const { action, topic } = input;
  if (!topicKeyPattern.test(topic.header.key) || !topic.header.title.trim()) {
    throw new Error('Enter a question and a key of up to 80 lowercase letters, digits or hyphens.');
  }
  if (action === 'replace' && topic.unreadableSections) throw new Error('Unlock all sections before replacing the answer.');
  if (topic.header.key === 'about-the-user' && topic.project_id !== '') throw new Error('About the user must be global.');
  const { key: slug, ...editable } = topic.header;
  const header = await encryptVaultText(JSON.stringify(editable), key);
  const sections = action === 'create' || action === 'replace'
    ? await Promise.all(topic.sections.map((s) => encryptVaultText(JSON.stringify(s), key))) : [];
  const creation = action === 'create' ? {
    project_id: topic.project_id, template_id: topic.template_id,
    sealed_key: await encryptVaultText(slug, key),
    key_tag: await knowledgeKeyTag(slug, topic.project_id, topic.template_id, key),
  } : { topic_id: topic.topic_id, expected_revision: topic.revision };
  return cookieMutation('/knowledge-topics', 'POST', { write: { action, header, sections, ...creation } });
}

export async function knowledgeKeyTag(slug: string, project: string, role: string, keyring: VaultKeyring): Promise<string> {
  const base = await keyring.ptyBaseKeys?.get(1);
  if (!base) throw new Error('The vault’s original key is unavailable.');
  const bytes = new TextEncoder();
  const mac = await crypto.subtle.deriveKey({
    name: 'HKDF', hash: 'SHA-256', salt: new Uint8Array(32), info: bytes.encode('heimdall-knowledge-key/v1'),
  }, base, { name: 'HMAC', hash: 'SHA-256', length: 256 }, false, ['sign']);
  const tag = new Uint8Array(await crypto.subtle.sign('HMAC', mac, bytes.encode([keyring.userId, project, role, slug].join('\x00'))));
  return Array.from(tag, (b) => b.toString(16).padStart(2, '0')).join('');
}
