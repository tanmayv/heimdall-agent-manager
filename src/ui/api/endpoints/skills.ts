// Skills catalog endpoints (docs/plans/skills-catalog-and-usage.md §3.2, §6.7).
//
// Every route is owner-scoped and cookie-authenticated, like memory. Records come
// back SEALED: render paths decrypt through `VaultText` / `useDecryptedText` so a
// vault unlocked after the fetch still resolves, and the form decrypts once when it
// seeds. Writes seal title, description, body and files in this browser before the
// request (`sealSkillText`), and refuse with a clear message while the vault is locked.

import { cookieJsonFetch, cookieJsonFetchEnvelope, cookieMutation, customQueryError } from '../cookieFetch';
import { heimdallApi } from '../heimdallApi';
import { SKILL_DELIVERY_REASONS, SKILL_USAGE_GROUPS, isSkillKind, isSkillUsageQuality } from '../skillCatalog';
import type {
  SkillBridgeDelivery,
  SkillConvertWrite,
  SkillDeliveryReason,
  SkillDetail,
  SkillEffective,
  SkillFile,
  SkillInstall,
  SkillInstallScope,
  SkillInstallWrite,
  SkillRevisionSummary,
  SkillSource,
  SkillSummary,
  SkillUsageEventView,
  SkillUsageGroup,
  SkillUsageQualityRow,
  SkillUsageReport,
  SkillUsageRow,
  SkillWrite,
} from '../skillCatalog';
import { sealSkillText, serializeSkillFiles } from '../../utils/vaultSkills';

/** The Hub's maximum page; the list (≤ 500 catalog skills + built-ins + memory) fits in a few. */
const SKILL_PAGE_LIMIT = 500;
/** Hard stop on paging so a misbehaving cursor can never loop forever. */
const SKILL_PAGE_MAX = 8;

const LIST_TAG = { type: 'Skill' as const, id: 'LIST' };
const INSTALLS_TAG = { type: 'Skill' as const, id: 'INSTALLS' };
const USAGE_TAG = { type: 'Skill' as const, id: 'USAGE' };
const skillTag = (slug: string) => ({ type: 'Skill' as const, id: `skill:${slug}` });

function isUnlocked(api: { getState: () => unknown }): boolean {
  return Boolean((api.getState() as any)?.vault?.isUnlocked);
}

function asArray(value: any): any[] {
  if (Array.isArray(value)) return value;
  if (Array.isArray(value?.items)) return value.items;
  return [];
}

export function normalizeSkillSummary(raw: any): SkillSummary {
  return {
    slug: String(raw?.slug || ''),
    skill_id: String(raw?.skill_id || ''),
    source: String(raw?.source || 'user') as SkillSource,
    source_ref: String(raw?.source_ref || ''),
    status: raw?.status === 'archived' ? 'archived' : String(raw?.status || 'active') as SkillSummary['status'],
    title: String(raw?.title || ''),
    description: String(raw?.description || ''),
    revision: Number(raw?.revision || 0),
    installs_total: Number(raw?.installs_total || 0),
    installs_enabled: Number(raw?.installs_enabled || 0),
    loads_30d: Number(raw?.loads_30d || 0),
    last_used_at: String(raw?.last_used_at || ''),
  };
}

export function normalizeSkillInstall(raw: any): SkillInstall {
  return {
    install_id: String(raw?.install_id || ''),
    skill_id: String(raw?.skill_id || ''),
    slug: String(raw?.slug || ''),
    scope_kind: String(raw?.scope_kind || 'global') as SkillInstallScope,
    scope_id: String(raw?.scope_id || ''),
    enabled: raw?.enabled !== false,
    pinned_revision: Number(raw?.pinned_revision || 0),
    created_at: String(raw?.created_at || ''),
    updated_at: String(raw?.updated_at || ''),
  };
}

export function normalizeSkillDetail(raw: any, slug = ''): SkillDetail {
  return {
    slug: String(raw?.slug || slug),
    content: String(raw?.content || ''),
    skill_id: String(raw?.skill_id || ''),
    source: String(raw?.source || 'builtin') as SkillSource,
    source_ref: String(raw?.source_ref || ''),
    status: raw?.status === 'archived' ? 'archived' : 'active',
    title: String(raw?.title || ''),
    description: String(raw?.description || ''),
    body: String(raw?.body || ''),
    files: String(raw?.files || ''),
    revision: Number(raw?.revision || 0),
    current_revision: Number(raw?.current_revision || raw?.revision || 0),
    blob_hash: String(raw?.blob_hash || ''),
    installs: asArray(raw?.installs).map(normalizeSkillInstall),
    created_at: String(raw?.created_at || ''),
    updated_at: String(raw?.updated_at || ''),
    deliveries: asArray(raw?.deliveries).map(normalizeSkillBridgeDelivery),
  };
}

export function normalizeSkillBridgeDelivery(raw: any): SkillBridgeDelivery {
  const reason = String(raw?.reason || '');
  return {
    bridge_id: String(raw?.bridge_id || ''),
    bridge_label: String(raw?.bridge_label || ''),
    delivered: Number(raw?.delivered || 0),
    skipped: Number(raw?.skipped || 0),
    revision: Number(raw?.revision || 0),
    last_reported_at: String(raw?.last_reported_at || ''),
    reason: ((SKILL_DELIVERY_REASONS as readonly string[]).includes(reason) ? reason : '') as SkillDeliveryReason,
    needs_update: raw?.needs_update === true,
  };
}

/** Normalise a usage report. Quality rows are kept exactly as the API sent them (REQ-SKILL-7). */
export function normalizeSkillUsageReport(raw: any): SkillUsageReport {
  const group = String(raw?.group_by || 'day');
  return {
    group_by: ((SKILL_USAGE_GROUPS as readonly string[]).includes(group) ? group : 'day') as SkillUsageGroup,
    from: String(raw?.from || ''),
    to: String(raw?.to || ''),
    source: raw?.source === 'events' ? 'events' : 'daily',
    rows: asArray(raw?.rows).map((row: any): SkillUsageRow => ({
      key: String(row?.key || ''),
      skill_kind: (isSkillKind(row?.skill_kind) ? row.skill_kind : '') as SkillUsageRow['skill_kind'],
      skill_ref: String(row?.skill_ref || ''),
      loads: Number(row?.loads || 0),
      delivered: Number(row?.delivered || 0),
    })),
    quality: asArray(raw?.quality)
      .filter((row: any) => isSkillUsageQuality(row?.quality))
      .map((row: any): SkillUsageQualityRow => ({
        provider: String(row?.provider || ''),
        transport: String(row?.transport || ''),
        quality: row.quality,
      })),
  };
}

export function normalizeSkillUsageEvent(raw: any): SkillUsageEventView {
  return {
    seq: Number(raw?.seq || 0),
    slug: String(raw?.slug || ''),
    skill_kind: (isSkillKind(raw?.skill_kind) ? raw.skill_kind : 'catalog') as SkillUsageEventView['skill_kind'],
    skill_ref: String(raw?.skill_ref || ''),
    skill_revision: Number(raw?.skill_revision || 0),
    agent_id: String(raw?.agent_id || ''),
    instance_id: String(raw?.instance_id || ''),
    chain_id: String(raw?.chain_id || ''),
    task_id: String(raw?.task_id || ''),
    project_id: String(raw?.project_id || ''),
    bridge_id: String(raw?.bridge_id || ''),
    provider: String(raw?.provider || ''),
    signal: String(raw?.signal || 'skill_tool') as SkillUsageEventView['signal'],
    occurred_at: String(raw?.occurred_at || ''),
  };
}

/** GET /api/v1/skill-usage arguments; every field is optional. */
export type SkillUsageQuery = {
  skill?: string;
  agentId?: string;
  provider?: string;
  /** YYYY-MM-DD (UTC) or RFC 3339. */
  from?: string;
  to?: string;
  groupBy?: SkillUsageGroup;
};

export function skillUsagePath(arg: SkillUsageQuery): string {
  const params = new URLSearchParams();
  if (arg.skill) params.set('skill', arg.skill);
  if (arg.agentId) params.set('agent_id', arg.agentId);
  if (arg.provider) params.set('provider', arg.provider);
  if (arg.from) params.set('from', arg.from);
  if (arg.to) params.set('to', arg.to);
  params.set('group_by', arg.groupBy || 'day');
  return `/skill-usage?${params.toString()}`;
}

export type SkillUsageEventsQuery = { skill?: string; agentId?: string; limit?: number };
export type SkillUsageEventsPage = { rows: SkillUsageEventView[]; next_cursor: string; has_more: boolean };

/** Plain input of a conversion; `installs` is the explicit list the Hub receives. */
export type ConvertSkillInput = {
  /** The memory skill's slug (`mem-…`). */
  memSlug: string;
  /** The memory id, so its cached record is refreshed after the archive. */
  memoryId: string;
  body: SkillConvertWrite;
};

/**
 * Fetch every row of `GET /api/v1/skills`, following the slug keyset cursor. The
 * whole catalog is loaded because title and description are sealed: search runs in
 * the browser over the decrypted rows (§3.6).
 */
export async function fetchAllSkills(signal?: AbortSignal): Promise<SkillSummary[]> {
  const rows: SkillSummary[] = [];
  let cursor = '';
  for (let page = 0; page < SKILL_PAGE_MAX; page += 1) {
    const params = new URLSearchParams({ limit: String(SKILL_PAGE_LIMIT) });
    if (cursor) params.set('cursor', cursor);
    const body = await cookieJsonFetchEnvelope(`/skills?${params.toString()}`, { signal });
    rows.push(...asArray(body?.data ?? body).map(normalizeSkillSummary));
    const next = String(body?.page?.next_cursor || '');
    if (!body?.page?.has_more || !next || next === cursor) break;
    cursor = next;
  }
  return rows;
}

/** Plaintext input for a create; sealed in `createSkill` before it is sent. */
export type CreateSkillInput = {
  slug: string;
  source: Extract<SkillSource, 'user' | 'imported'>;
  title: string;
  description: string;
  body: string;
  files: SkillFile[];
  install?: SkillInstallWrite;
};

/** Plaintext input for an edit. Every edit names the revision it was based on. */
export type UpdateSkillInput = {
  slug: string;
  expectedRevision: number;
  title: string;
  description: string;
  body: string;
  files: SkillFile[];
};

export type SkillInstallsQuery = { skill?: string; scopeKind?: SkillInstallScope; scopeId?: string };

function installsPath(arg: SkillInstallsQuery | void): string {
  const q: SkillInstallsQuery = arg || {};
  const params = new URLSearchParams();
  if (q.skill) params.set('skill', q.skill);
  if (q.scopeKind) params.set('scope_kind', q.scopeKind);
  if (q.scopeKind && q.scopeId) params.set('scope_id', q.scopeId);
  const query = params.toString();
  return `/skill-installs${query ? `?${query}` : ''}`;
}

/** Build the wire body of a create; exported for the vault tests (real endpoint path). */
export async function buildCreateSkillBody(input: CreateSkillInput, unlocked: boolean): Promise<SkillWrite> {
  const sealed = await sealSkillText({
    title: input.title.trim(),
    description: input.description.trim(),
    body: input.body,
    files: serializeSkillFiles(input.files),
  }, unlocked);
  return {
    slug: input.slug,
    source: input.source,
    ...sealed,
    ...(input.install ? { install: input.install } : {}),
  };
}

export async function buildUpdateSkillBody(input: UpdateSkillInput, unlocked: boolean): Promise<Omit<SkillWrite, 'slug' | 'source'>> {
  const sealed = await sealSkillText({
    title: input.title.trim(),
    description: input.description.trim(),
    body: input.body,
    files: serializeSkillFiles(input.files),
  }, unlocked);
  return { ...sealed, expected_revision: input.expectedRevision };
}

export const skillsApi = heimdallApi.injectEndpoints({
  endpoints: (build) => ({
    listSkills: build.query<SkillSummary[], void>({
      queryFn: async () => {
        try {
          return { data: await fetchAllSkills() };
        } catch (error) {
          return { error: customQueryError(error) as any };
        }
      },
      providesTags: [LIST_TAG],
    }),
    getSkill: build.query<SkillDetail, { slug: string; revision?: number }>({
      queryFn: async ({ slug, revision }) => {
        try {
          const suffix = revision && revision > 0 ? `?revision=${encodeURIComponent(String(revision))}` : '';
          const raw = await cookieJsonFetch(`/skills/${encodeURIComponent(slug)}${suffix}`);
          return { data: normalizeSkillDetail(raw, slug) };
        } catch (error) {
          return { error: customQueryError(error) as any };
        }
      },
      providesTags: (_result, _error, { slug }) => [skillTag(slug)],
    }),
    listSkillRevisions: build.query<SkillRevisionSummary[], { slug: string }>({
      queryFn: async ({ slug }) => {
        try {
          const raw = await cookieJsonFetch(`/skills/${encodeURIComponent(slug)}/revisions`);
          return {
            data: asArray(raw).map((row: any) => ({
              revision: Number(row?.revision || 0),
              blob_hash: String(row?.blob_hash || ''),
              created_at: String(row?.created_at || ''),
            })),
          };
        } catch (error) {
          return { error: customQueryError(error) as any };
        }
      },
      providesTags: (_result, _error, { slug }) => [skillTag(slug)],
    }),
    listSkillInstalls: build.query<SkillInstall[], SkillInstallsQuery | void>({
      queryFn: async (arg) => {
        try {
          const raw = await cookieJsonFetch(installsPath(arg));
          return { data: asArray(raw).map(normalizeSkillInstall) };
        } catch (error) {
          return { error: customQueryError(error) as any };
        }
      },
      providesTags: [INSTALLS_TAG],
    }),
    getSkillEffective: build.query<SkillEffective, { agentId: string; projectId?: string }>({
      queryFn: async ({ agentId, projectId }) => {
        try {
          const params = new URLSearchParams({ agent_id: agentId });
          if (projectId) params.set('project_id', projectId);
          const raw = await cookieJsonFetch(`/skill-effective?${params.toString()}`);
          return { data: raw as SkillEffective };
        } catch (error) {
          return { error: customQueryError(error) as any };
        }
      },
      providesTags: [INSTALLS_TAG, LIST_TAG],
    }),
    createSkill: build.mutation<SkillDetail, CreateSkillInput>({
      queryFn: async (input, api) => {
        try {
          const body = await buildCreateSkillBody(input, isUnlocked(api));
          const raw = await cookieMutation('/skills', 'POST', body);
          return { data: normalizeSkillDetail(raw, input.slug) };
        } catch (error) {
          return { error: customQueryError(error) as any };
        }
      },
      invalidatesTags: [LIST_TAG, INSTALLS_TAG],
    }),
    updateSkill: build.mutation<SkillDetail, UpdateSkillInput>({
      queryFn: async (input, api) => {
        try {
          const body = await buildUpdateSkillBody(input, isUnlocked(api));
          const raw = await cookieMutation(`/skills/${encodeURIComponent(input.slug)}`, 'PATCH', body);
          return { data: normalizeSkillDetail(raw, input.slug) };
        } catch (error) {
          return { error: customQueryError(error) as any };
        }
      },
      invalidatesTags: (_result, _error, { slug }) => [LIST_TAG, skillTag(slug)],
    }),
    setSkillArchived: build.mutation<SkillDetail, { slug: string; archived: boolean }>({
      queryFn: async ({ slug, archived }) => {
        try {
          const raw = await cookieMutation(`/skills/${encodeURIComponent(slug)}/${archived ? 'archive' : 'restore'}`, 'POST');
          return { data: normalizeSkillDetail(raw, slug) };
        } catch (error) {
          return { error: customQueryError(error) as any };
        }
      },
      invalidatesTags: (_result, _error, { slug }) => [LIST_TAG, INSTALLS_TAG, skillTag(slug)],
    }),
    putSkillInstall: build.mutation<SkillInstall, SkillInstallWrite>({
      queryFn: async (input) => {
        try {
          const raw = await cookieMutation('/skill-installs', 'PUT', input);
          return { data: normalizeSkillInstall(raw) };
        } catch (error) {
          return { error: customQueryError(error) as any };
        }
      },
      invalidatesTags: (_result, _error, { slug }) => [LIST_TAG, INSTALLS_TAG, skillTag(slug)],
    }),
    deleteSkillInstall: build.mutation<SkillInstall, { installId: string; slug: string }>({
      queryFn: async ({ installId }) => {
        try {
          const raw = await cookieMutation(`/skill-installs/${encodeURIComponent(installId)}`, 'DELETE');
          return { data: normalizeSkillInstall(raw) };
        } catch (error) {
          return { error: customQueryError(error) as any };
        }
      },
      invalidatesTags: (_result, _error, { slug }) => [LIST_TAG, INSTALLS_TAG, skillTag(slug)],
    }),
    getSkillUsage: build.query<SkillUsageReport, SkillUsageQuery>({
      queryFn: async (arg) => {
        try {
          return { data: normalizeSkillUsageReport(await cookieJsonFetch(skillUsagePath(arg))) };
        } catch (error) {
          return { error: customQueryError(error) as any };
        }
      },
      providesTags: [USAGE_TAG],
    }),
    listSkillUsageEvents: build.query<SkillUsageEventsPage, SkillUsageEventsQuery>({
      queryFn: async ({ skill, agentId, limit }) => {
        try {
          const params = new URLSearchParams();
          if (skill) params.set('skill', skill);
          if (agentId) params.set('agent_id', agentId);
          if (limit) params.set('limit', String(limit));
          const query = params.toString();
          const body = await cookieJsonFetchEnvelope(`/skill-usage/events${query ? `?${query}` : ''}`);
          return {
            data: {
              rows: asArray(body?.data ?? body).map(normalizeSkillUsageEvent),
              next_cursor: String(body?.page?.next_cursor || ''),
              has_more: Boolean(body?.page?.has_more),
            },
          };
        } catch (error) {
          return { error: customQueryError(error) as any };
        }
      },
      providesTags: [USAGE_TAG],
    }),
    convertSkill: build.mutation<SkillDetail, ConvertSkillInput>({
      queryFn: async ({ memSlug, body }) => {
        try {
          const raw = await cookieMutation(`/skills/${encodeURIComponent(memSlug)}/convert`, 'POST', body);
          return { data: normalizeSkillDetail(raw, body.slug) };
        } catch (error) {
          return { error: customQueryError(error) as any };
        }
      },
      // The memory is archived in the same transaction: refresh it and its lists.
      invalidatesTags: (_result, _error, { memSlug, memoryId }) => [
        LIST_TAG,
        INSTALLS_TAG,
        skillTag(memSlug),
        { type: 'Memory' as const, id: 'ALL' },
        { type: 'Memory' as const, id: memoryId },
      ],
    }),
  }),
});

export const {
  useListSkillsQuery,
  useGetSkillQuery,
  useLazyGetSkillQuery,
  useListSkillRevisionsQuery,
  useListSkillInstallsQuery,
  useGetSkillEffectiveQuery,
  useCreateSkillMutation,
  useUpdateSkillMutation,
  useSetSkillArchivedMutation,
  usePutSkillInstallMutation,
  useDeleteSkillInstallMutation,
  useGetSkillUsageQuery,
  useListSkillUsageEventsQuery,
  useConvertSkillMutation,
} = skillsApi;
