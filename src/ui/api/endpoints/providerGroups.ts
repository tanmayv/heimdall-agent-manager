import { heimdallApi } from '../heimdallApi';
import { cookieJsonFetch, cookieMutation, customQueryError } from '../cookieFetch';

/**
 * Provider Groups (REQ-PG-6): a user's named, ordered list of provider/profile/model
 * entries the Hub picks from at launch with a strategy, failing over to the next
 * valid entry on auth/quota faults. Wire shapes mirror
 * src/hub/transport/http/provider_group_handlers.odin.
 */
export const PROVIDER_GROUP_STRATEGIES = ['round_robin', 'lru', 'mru', 'ordered'] as const;
export type ProviderGroupStrategy = typeof PROVIDER_GROUP_STRATEGIES[number];

export interface ProviderGroupEntry {
  position: number;
  provider: string;
  /** '' = the provider's default profile. */
  provider_profile: string;
  /** '' = the provider's default model. */
  model: string;
  /** '' follows the bridge/catalog default; 'pty' or 'acp' pins it. */
  transport: '' | 'pty' | 'acp';
}

export interface ProviderGroup {
  provider_group_id: string;
  name: string;
  description: string;
  strategy: ProviderGroupStrategy;
  revision: number;
  entries: ProviderGroupEntry[];
  created_at: string;
  updated_at: string;
}

export interface ProviderGroupInput {
  name: string;
  description: string;
  strategy: ProviderGroupStrategy;
  entries: ProviderGroupEntry[];
}

export type ProviderGroupSkipReason = 'excluded' | 'cooling_down' | 'not_launchable' | 'no_model' | 'transport_unavailable' | 'acp_not_ready';

export interface ProviderGroupSkip { position: number; reason: ProviderGroupSkipReason | string; cause: string }

export interface ProviderGroupPreview {
  provider_group_id: string;
  bridge_id: string;
  strategy: ProviderGroupStrategy;
  selected: {
    position: number;
    provider: string;
    provider_profile: string;
    /** The resolved model ('' entry model resolves to the provider default). */
    model: string;
    entry_model: string;
    transport: string;
    transport_source: string;
    /** The entry wanted ACP but the bridge is not ready: the launch uses PTY. */
    acp_fallback: boolean;
    acp_fallback_reason?: string;
  };
  skipped: ProviderGroupSkip[];
}

/** The launch's Provider_Unavailable answer when no entry is valid on the bridge. */
export interface ProviderGroupNoValidEntry { noValidEntry: true; message: string; skipped: ProviderGroupSkip[]; retryAfterMs: number }

export type ProviderGroupPreviewResult = ({ noValidEntry: false } & ProviderGroupPreview) | ProviderGroupNoValidEntry;

export interface ProviderGroupPreviewArgs { groupId: string; bridgeId: string; agentId?: string; strategy?: string }

const root = '/provider-groups';
const itemPath = (id: string) => root + '/' + encodeURIComponent(id);

function previewPath({ groupId, bridgeId, agentId, strategy }: ProviderGroupPreviewArgs) {
  const query = new URLSearchParams({ bridge_id: bridgeId });
  if (agentId) query.set('agent_id', agentId);
  if (strategy) query.set('strategy', strategy);
  return itemPath(groupId) + '/resolve-preview?' + query.toString();
}

/** Reads the no-valid-entry error into a result; any other error is rethrown. */
export function previewNoValidEntry(error: any): ProviderGroupNoValidEntry | null {
  const details = error?.details || {};
  const cause = String(error?.errorCause || details.code || '');
  if (cause !== 'provider_group_no_valid_entry') return null;
  return {
    noValidEntry: true,
    message: String(error?.message || 'No entry of this group can launch on this bridge right now.'),
    skipped: Array.isArray(details.skipped) ? details.skipped : [],
    retryAfterMs: Number(error?.retry_after_ms || details.retry_after_ms || 0) || 0,
  };
}

async function run<T>(fn: () => Promise<unknown>) {
  try { return { data: await fn() as T }; } catch (error) { return { error: customQueryError(error) }; }
}

export const providerGroupsApi = heimdallApi.injectEndpoints({
  endpoints: (build) => ({
    listProviderGroups: build.query<ProviderGroup[], void>({
      queryFn: async () => {
        const result = await run<{ provider_groups?: ProviderGroup[] }>(() => cookieJsonFetch(root));
        if ('error' in result) return { error: result.error! };
        return { data: result.data?.provider_groups || [] };
      },
      providesTags: (groups) => [
        { type: 'ProviderGroups' as const, id: 'LIST' },
        ...(groups || []).map((g) => ({ type: 'ProviderGroups' as const, id: g.provider_group_id })),
      ],
    }),
    createProviderGroup: build.mutation<ProviderGroup, ProviderGroupInput>({
      queryFn: (input) => run<ProviderGroup>(() => cookieMutation(root, 'POST', input)),
      invalidatesTags: [{ type: 'ProviderGroups', id: 'LIST' }, 'ProviderGroupPreview'],
    }),
    updateProviderGroup: build.mutation<ProviderGroup, { id: string; expected_revision: number } & ProviderGroupInput>({
      queryFn: ({ id, ...body }) => run<ProviderGroup>(() => cookieMutation(itemPath(id), 'PUT', body)),
      invalidatesTags: (_r, _e, { id }) => [{ type: 'ProviderGroups', id: 'LIST' }, { type: 'ProviderGroups', id }, 'ProviderGroupPreview'],
    }),
    deleteProviderGroup: build.mutation<{ provider_group_id: string; deleted: boolean }, { id: string; expected_revision?: number }>({
      queryFn: ({ id, expected_revision }) => run(() => cookieMutation(
        itemPath(id) + (expected_revision ? '?expected_revision=' + expected_revision : ''), 'DELETE')),
      invalidatesTags: (_r, _e, { id }) => [{ type: 'ProviderGroups', id: 'LIST' }, { type: 'ProviderGroups', id }, 'ProviderGroupPreview'],
    }),
    /**
     * Runs the launch selection for one bridge without launching (POST, but read-only),
     * so it is a query: the validity preview and the instance's next-launch view.
     */
    previewProviderGroup: build.query<ProviderGroupPreviewResult, ProviderGroupPreviewArgs>({
      queryFn: async (args) => {
        try {
          const preview = await cookieMutation(previewPath(args), 'POST') as ProviderGroupPreview;
          return { data: { noValidEntry: false as const, ...preview } };
        } catch (error) {
          const none = previewNoValidEntry(error);
          return none ? { data: none } : { error: customQueryError(error) };
        }
      },
      providesTags: (_r, _e, args) => ['ProviderGroupPreview', { type: 'ProviderGroupPreview' as const, id: args.groupId + '@' + args.bridgeId }],
    }),
    clearProviderGroupCooldowns: build.mutation<{ bridge_id: string; cleared: number }, { bridge_id: string; provider?: string; provider_profile?: string; model?: string }>({
      queryFn: (body) => run(() => cookieMutation(root + '/cooldowns/clear', 'POST', body)),
      invalidatesTags: ['ProviderGroupPreview'],
    }),
  }),
});

export const {
  useListProviderGroupsQuery,
  useCreateProviderGroupMutation,
  useUpdateProviderGroupMutation,
  useDeleteProviderGroupMutation,
  usePreviewProviderGroupQuery,
  useClearProviderGroupCooldownsMutation,
} = providerGroupsApi;
