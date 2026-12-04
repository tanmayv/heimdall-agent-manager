import { cookieJsonFetch, cookieMutation } from '../cookieFetch';
import { decryptVaultText, encryptVaultText, parseVaultEnvelope, type VaultKeyring } from '../../utils/vaultCrypto';

export type TopicHeader = { key: string; title: string; pinned: boolean; last_updated: string; last_verified: string };
export type ClaimSource = { kind: 'chat_message' | 'task' | 'decision' | 'commit'; id: string };
export type TopicClaim = { text: string; sources: ClaimSource[] };
export type TopicSection = { title: string; claims: TopicClaim[]; last_updated: string };
type TopicMeta = { topic_id: string; project_id: string; template_id: string; revision: number };
type SealedTopic = TopicMeta & { header: string; sealed_key: string; freshness?: string; sections?: string[] };
export type KnowledgeTopic = TopicMeta & { header: TopicHeader; sections: TopicSection[]; unreadableSections?: number; locked?: boolean };
type TopicPage = { topics: SealedTopic[] | null; next_id: string };
type TopicWrite =
  | { action: 'create'; topic: KnowledgeTopic }
  | { action: 'replace' | 'pin' | 'metadata'; topic: KnowledgeTopic };

async function open<T>(token: string, key: VaultKeyring): Promise<T> {
  const parsed = parseVaultEnvelope(token);
  parsed.payload.fill(0);
  return JSON.parse(await decryptVaultText(token, key)) as T;
}

export async function openKnowledgeTopic(raw: SealedTopic, key: VaultKeyring): Promise<KnowledgeTopic> {
  const header = await open<TopicHeader>(raw.header, key);
  const parsedKey = parseVaultEnvelope(raw.sealed_key);
  parsedKey.payload.fill(0);
  header.key = await decryptVaultText(raw.sealed_key, key);
  if (!/^[a-z0-9](?:[a-z0-9-]{0,78}[a-z0-9])?$/.test(header.key) || !header?.title) throw new Error('This topic could not be opened.');
  if (raw.freshness) {
    const stamp = await open<string>(raw.freshness, key).catch(() => '');
    if (typeof stamp === 'string' && stamp > header.last_updated) header.last_updated = stamp;
  }
  const opened = await Promise.allSettled((raw.sections || []).map((section) => open<TopicSection>(section, key)));
  const sections: TopicSection[] = [];
  for (const row of opened) {
    if (row.status === 'fulfilled' && row.value?.title && Array.isArray(row.value.claims) &&
      row.value.claims.length > 0 && row.value.claims.every((claim) =>
        typeof claim?.text === 'string' && (claim.sources == null || Array.isArray(claim.sources)))) {
      sections.push({ ...row.value, claims: row.value.claims.map((claim) => ({ ...claim, sources: claim.sources || [] })) });
    }
  }
  return { ...raw, header, sections, unreadableSections: opened.length - sections.length };
}

export async function listKnowledgeTopics(project: string, key: VaultKeyring, signal?: AbortSignal): Promise<KnowledgeTopic[]> {
  const rows: KnowledgeTopic[] = [];
  let cursor = '';
  do {
    const params = new URLSearchParams({ project_id: project, after_id: cursor });
    const page: TopicPage = await cookieJsonFetch(`/knowledge-topics?${params}`, { signal });
    rows.push(...await Promise.all((page.topics || []).map((row) => openKnowledgeTopic(row, key).catch(() => ({
      topic_id: row.topic_id, project_id: row.project_id, template_id: row.template_id, revision: row.revision, locked: true,
      header: { key: '', title: 'Encrypted topic', pinned: false, last_updated: '', last_verified: '' }, sections: [],
    })))));
    if (page.next_id && page.next_id <= cursor) throw new Error('Invalid knowledge topic cursor.');
    cursor = page.next_id;
  } while (cursor);
  return rows;
}

export async function getKnowledgeTopic(id: string, key: VaultKeyring, signal?: AbortSignal): Promise<KnowledgeTopic> {
  const params = new URLSearchParams({ topic_id: id });
  return openKnowledgeTopic(await cookieJsonFetch(`/knowledge-topics?${params}`, { signal }), key);
}

export async function writeKnowledgeTopic(input: TopicWrite, key: VaultKeyring) {
  const { action, topic } = input;
  if (!/^[a-z0-9](?:[a-z0-9-]{0,78}[a-z0-9])?$/.test(topic.header.key) || !topic.header.title.trim()) {
    throw new Error('Enter a question and a key of up to 80 lowercase letters, digits or hyphens.');
  }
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
