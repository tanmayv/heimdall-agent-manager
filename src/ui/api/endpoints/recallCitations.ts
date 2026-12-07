// Recall citations per task or conversation (REQ-CITE-4, REQ-CITE-5).
//
// One cache entry per subject keeps the rows read so far and a cursor per
// bridge. A refetch reads only rows after those cursors and merges them in, so
// only an empty cache (a hard refresh) reads from the start. Refetches are
// driven by `refreshKey`, which callers derive from events the view already
// receives (a new agent reply, a task update); there is no polling.
import { heimdallApi } from '../heimdallApi';
import { fetchRecallCitationsEncrypted } from '../../utils/taskChainSearch';
import {
  EMPTY_RECALL,
  mergeRecall,
  recallNeedsTitles,
  type RecallCache,
  type RecallRow,
} from '../../utils/recallCitationsModel';

export type RecallScope = { kind: 'task' | 'conversation'; id: string };

export type RecallCitationsArgs = {
  ownerId: string;
  scope: RecallScope;
  /** Bridges that may hold rows for this subject. */
  bridgeIds: string[];
  /** The cache as last seen by the caller; supplies the cursors. Not part of the cache key. */
  known?: RecallCache;
  /** Changing this triggers an incremental read. Not part of the cache key. */
  refreshKey: string;
};

const PAGE_LIMIT = 200;
/** Pages per bridge per read; the next refresh continues from the cursor. */
const MAX_PAGES = 5;
/** Kept for an hour unused, so reopening a view stays incremental. */
const KEEP_UNUSED_S = 3600;

export function recallCacheKey(args: Pick<RecallCitationsArgs, 'ownerId' | 'scope' | 'bridgeIds'>): string {
  return `recallCitations(${args.ownerId}|${args.scope.kind}:${args.scope.id}|${[...new Set(args.bridgeIds)].sort().join(',')})`;
}

/** Read every listed bridge after its cursor. A bridge that fails is reported, not thrown. */
export async function readRecallPage(
  args: RecallCitationsArgs,
  fetchPage: typeof fetchRecallCitationsEncrypted = fetchRecallCitationsEncrypted,
): Promise<RecallCache> {
  const fullRead = recallNeedsTitles(args.known);
  const page: RecallCache = { ...EMPTY_RECALL, rows: [], cursors: {}, unavailable: {}, fullRead };
  const scope = args.scope.kind === 'task' ? { taskId: args.scope.id } : { conversationId: args.scope.id };
  await Promise.all([...new Set(args.bridgeIds)].filter(Boolean).map(async (bridgeId) => {
    let after = fullRead ? 0 : args.known?.cursors[bridgeId] ?? 0;
    try {
      for (let i = 0; i < MAX_PAGES; i += 1) {
        const res = await fetchPage(bridgeId, args.ownerId, scope, after, PAGE_LIMIT);
        page.rows.push(...res.rows.map((row): RecallRow => ({ ...row, bridge_id: bridgeId })));
        if (!res.titles_available) page.titlesAvailable = false;
        after = Math.max(after, res.next_after);
        if (!res.has_more) break;
      }
      page.cursors[bridgeId] = after;
    } catch (error: any) {
      page.unavailable[bridgeId] = String(error?.code || error?.data?.code || 'unavailable');
    }
  }));
  return page;
}

export const recallCitationsApi = heimdallApi.injectEndpoints({
  endpoints: (build) => ({
    fetchRecallCitations: build.query<RecallCache, RecallCitationsArgs>({
      queryFn: async (args) => {
        if (!args.ownerId || !args.scope.id) return { data: EMPTY_RECALL };
        return { data: await readRecallPage(args) };
      },
      serializeQueryArgs: ({ queryArgs }) => recallCacheKey(queryArgs),
      merge: (current, page) => mergeRecall(current, page),
      forceRefetch: ({ currentArg, previousArg }) => currentArg?.refreshKey !== previousArg?.refreshKey,
      keepUnusedDataFor: KEEP_UNUSED_S,
    }),
  }),
});

export const { useFetchRecallCitationsQuery } = recallCitationsApi;
