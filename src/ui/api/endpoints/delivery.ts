// Delivery records (repo tasks): a task's repo and its delivery row, a
// chain's rows, the owner's repos, and setting a task's repo.
//
//   GET /api/v1/delivery/tasks/{id}   -> { repo | null, row | null }
//   GET /api/v1/delivery/chains/{id}  -> { chain_id, counts, tasks }
//   GET /api/v1/repos                 -> Repo[]
//   PUT /api/v1/tasks/{id}/repo       -> { task_id, repo_id, dest_ref }
//
// Details come from the task's machine on demand (checkpoint 5):
//   GET  /api/v1/delivery/tasks/{id}/commits | files | diff?path= | branches | doctor
//   POST /api/v1/delivery/tasks/{id}/refresh   -> TaskDeliveryView (also publishes delivery_changed)
//   GET  /api/v1/delivery/chains/{id}/commits
//   GET  /api/v1/repos/{id}/machines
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

export type DeliveryCommit = {
  sha: string;
  parents: string[];
  author: string;
  email: string;
  at: number; // unix seconds
  subject: string;
  files: number;
  adds: number;
  dels: number;
};
export type DeliveryCommits = { base: string; head: string; commits: DeliveryCommit[]; truncated: boolean };
export type DeliveryFile = { path: string; adds: number; dels: number; binary: boolean };
export type DeliveryFiles = { base: string; head: string; files: DeliveryFile[] };
export type DeliveryPatch = { path: string; base: string; head: string; patch: string; truncated: boolean };
export type DeliveryBranches = {
  branches: Array<{ name: string; at: number }>;
  default_branch: string; // origin's HEAD branch ('' when unknown)
  dest: string; // the task's destination now
  dest_exists: boolean; // false: the first merge creates it
  source: 'clone' | 'remote';
  note: string;
};
export type DeliveryCheck = { name: string; ok: boolean; detail: string; fix: string };
export type DeliveryDoctor = { bridge_id: string; report: { checks: DeliveryCheck[]; ok: boolean } };
export type ChainTaskCommits = { task_id: string; state: DeliveryState; repo_id: string; dest: string; commits: DeliveryCommit[] | null; error: string };
export type MachineRepo = { bridge_id: string; repo_id: string; path: string; kind: 'managed' | 'linked'; seen_at: number };

const enc = encodeURIComponent;

function asError(error: any) {
  return { error: { status: 'CUSTOM_ERROR', error: String(error?.message || error) } as any };
}

// Details are keyed by the head they describe, so a new submit is a new cache
// entry; the tag still lets delivery_changed drop stale lists.
const detailTag = (taskId: string) => ({ type: 'Delivery' as const, id: `details:${taskId}` });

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
    getTaskDeliveryCommits: build.query<DeliveryCommits, { taskId: string; head: string }>({
      queryFn: async ({ taskId }) => {
        try { return { data: await cookieJsonFetch(`/delivery/tasks/${enc(taskId)}/commits`) }; } catch (error) { return asError(error); }
      },
      providesTags: (_r, _e, { taskId }) => [detailTag(taskId)],
    }),
    getTaskDeliveryFiles: build.query<DeliveryFiles, { taskId: string; head: string }>({
      queryFn: async ({ taskId }) => {
        try { return { data: await cookieJsonFetch(`/delivery/tasks/${enc(taskId)}/files`) }; } catch (error) { return asError(error); }
      },
      providesTags: (_r, _e, { taskId }) => [detailTag(taskId)],
    }),
    getTaskDeliveryDiff: build.query<DeliveryPatch, { taskId: string; head: string; path: string }>({
      queryFn: async ({ taskId, path }) => {
        try { return { data: await cookieJsonFetch(`/delivery/tasks/${enc(taskId)}/diff?path=${enc(path)}`) }; } catch (error) { return asError(error); }
      },
      keepUnusedDataFor: 120,
    }),
    getTaskDeliveryBranches: build.query<DeliveryBranches, { taskId: string }>({
      queryFn: async ({ taskId }) => {
        try { return { data: await cookieJsonFetch(`/delivery/tasks/${enc(taskId)}/branches`) }; } catch (error) { return asError(error); }
      },
      keepUnusedDataFor: 300,
    }),
    getTaskDeliveryDoctor: build.query<DeliveryDoctor, { taskId: string; nonce: number }>({
      queryFn: async ({ taskId }) => {
        try { return { data: await cookieJsonFetch(`/delivery/tasks/${enc(taskId)}/doctor`) }; } catch (error) { return asError(error); }
      },
      keepUnusedDataFor: 0,
    }),
    getChainDeliveryCommits: build.query<ChainTaskCommits[], { chainId: string }>({
      queryFn: async ({ chainId }) => {
        try {
          const data = await cookieJsonFetch(`/delivery/chains/${enc(chainId)}/commits`);
          return { data: Array.isArray(data) ? (data as ChainTaskCommits[]) : [] };
        } catch (error) { return asError(error); }
      },
      providesTags: (_r, _e, { chainId }) => [{ type: 'Delivery' as const, id: `rows:${chainId}` }],
    }),
    listRepoMachines: build.query<MachineRepo[], { repoId: string }>({
      queryFn: async ({ repoId }) => {
        try {
          const data = await cookieJsonFetch(`/repos/${enc(repoId)}/machines`);
          return { data: Array.isArray(data) ? (data as MachineRepo[]) : [] };
        } catch (error) { return asError(error); }
      },
    }),
    refreshTaskDelivery: build.mutation<TaskDeliveryView, { taskId: string; chainId?: string }>({
      queryFn: async ({ taskId }) => {
        try { return { data: await cookieMutation(`/delivery/tasks/${enc(taskId)}/refresh`, 'POST', {}) }; } catch (error) { return asError(error); }
      },
      invalidatesTags: (_r, _e, { taskId, chainId }) => [
        { type: 'Delivery' as const, id: `row:${taskId}` },
        detailTag(taskId),
        ...(chainId ? [{ type: 'Delivery' as const, id: `rows:${chainId}` }] : []),
      ],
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
  useGetTaskDeliveryCommitsQuery,
  useGetTaskDeliveryFilesQuery,
  useGetTaskDeliveryDiffQuery,
  useGetTaskDeliveryBranchesQuery,
  useGetTaskDeliveryDoctorQuery,
  useGetChainDeliveryCommitsQuery,
  useListRepoMachinesQuery,
  useRefreshTaskDeliveryMutation,
} = deliveryApi;
