// Delivery records (repo tasks): a task's repo and its delivery row, a
// chain's rows, the owner's repos, and setting a task's repo.
//
//   GET /api/v1/delivery/tasks/{id}   -> { repo | null, row | null }
//   GET /api/v1/delivery/chains/{id}  -> { chain_id, counts, tasks }
//   GET /api/v1/repos                 -> Repo[]
//   PUT /api/v1/tasks/{id}/repo       -> { task_id, repo_id, dest_ref }
//
// Every write publishes task/delivery_changed; wsInvalidation refetches the
// task's view and its chain's rows (tags Delivery row:<task>, rows:<chain>).

import { heimdallApi } from '../heimdallApi';
import { cookieJsonFetch, cookieMutation } from '../cookieFetch';

export type DeliveryState = 'working' | 'no_changes' | 'uncommitted' | 'not_pushed' | 'pushed' | 'landed' | 'attention';
export type WorktreeState = 'none' | 'preparing' | 'ready' | 'missing' | 'failed';

export type DeliveryRow = {
  task_id: string;
  chain_id: string;
  project_id: string;
  repo_id: string;
  dest_ref: string;
  bridge_id: string;
  attempt: number;
  worktree: WorktreeState;
  worktree_path: string;
  branch: string;
  state: DeliveryState;
  base_sha: string;
  head_sha: string;
  commits: number;
  files: number;
  adds: number;
  dels: number;
  landed_sha: string;
  landed_via: '' | 'merge' | 'ancestry' | 'patch' | 'pr';
  landed_at: number;
  source: string;
  observed_at: number;
  note: string;
  updated_at: number;
};

export type TaskRepoInfo = {
  repo_id: string;
  name: string;
  vcs: string;
  remote_url: string;
  clone_url: string;
  dest: string;
};

export type TaskDeliveryView = { repo: TaskRepoInfo | null; row: DeliveryRow | null };

export type ChainDeliveryRows = {
  chain_id: string;
  counts: Array<{ state: DeliveryState; tasks: number }>;
  tasks: DeliveryRow[];
};

export type Repo = {
  repo_id: string;
  name: string;
  vcs: string;
  remote_url: string;
  clone_url: string;
  default_branch: string;
  project_ids: string[];
};

const enc = encodeURIComponent;

export const deliveryApi = heimdallApi.injectEndpoints({
  endpoints: (build) => ({
    getTaskDeliveryView: build.query<TaskDeliveryView, { taskId: string }>({
      queryFn: async ({ taskId }) => {
        try {
          const data = await cookieJsonFetch(`/delivery/tasks/${enc(taskId)}`);
          return { data: { repo: data?.repo ?? null, row: data?.row ?? null } };
        } catch (error: any) {
          return { error: { status: 'CUSTOM_ERROR', error: String(error?.message || error) } as any };
        }
      },
      providesTags: (_r, _e, { taskId }) => [{ type: 'Delivery' as const, id: `row:${taskId}` }],
    }),
    getChainDeliveryRows: build.query<ChainDeliveryRows, { chainId: string }>({
      queryFn: async ({ chainId }) => {
        try {
          const data = await cookieJsonFetch(`/delivery/chains/${enc(chainId)}`);
          return { data: { chain_id: chainId, counts: data?.counts ?? [], tasks: data?.tasks ?? [] } };
        } catch (error: any) {
          return { error: { status: 'CUSTOM_ERROR', error: String(error?.message || error) } as any };
        }
      },
      providesTags: (_r, _e, { chainId }) => [{ type: 'Delivery' as const, id: `rows:${chainId}` }],
    }),
    listRepos: build.query<Repo[], { projectId?: string } | void>({
      queryFn: async (args) => {
        try {
          const project = args && args.projectId ? `?project_id=${enc(args.projectId)}` : '';
          const data = await cookieJsonFetch(`/repos${project}`);
          return { data: Array.isArray(data) ? (data as Repo[]) : [] };
        } catch (error: any) {
          return { error: { status: 'CUSTOM_ERROR', error: String(error?.message || error) } as any };
        }
      },
      providesTags: [{ type: 'Delivery' as const, id: 'repos' }],
    }),
    setTaskRepo: build.mutation<unknown, { taskId: string; chainId?: string; repoId: string; destRef?: string }>({
      queryFn: async ({ taskId, repoId, destRef = '' }) => {
        try {
          return { data: await cookieMutation(`/tasks/${enc(taskId)}/repo`, 'PUT', { repo_id: repoId, dest_ref: destRef }) };
        } catch (error: any) {
          return { error: { status: 'CUSTOM_ERROR', error: String(error?.message || error) } as any };
        }
      },
      invalidatesTags: (_r, _e, { taskId, chainId }) => [
        { type: 'Delivery' as const, id: `row:${taskId}` },
        ...(chainId ? [{ type: 'Delivery' as const, id: `rows:${chainId}` }] : []),
      ],
    }),
  }),
});

export const {
  useGetTaskDeliveryViewQuery,
  useGetChainDeliveryRowsQuery,
  useListReposQuery,
  useSetTaskRepoMutation,
} = deliveryApi;
