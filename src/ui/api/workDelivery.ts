export type DeliveryBucket = 'landed' | 'no_work' | 'unknown' | 'not_landed' | 'unpushed' | 'uncommitted' | 'needs_integration';
export interface DeliveryRollup {
  pending_tasks: number;
  needs_integration: number;
  unknown: number;
  landed: number;
}
export interface DeliveryDirectory {
  directory_id: string;
  destination_ref: string;
  origin_sha: string;
  fetched_at: string;
}
export interface DeliveryOverview {
  rollup?: DeliveryRollup | null;
  directories?: DeliveryDirectory[] | null;
}
export interface DeliveryRef {
  clone_id: number;
  directory_id?: string;
  branch: string;
  head_sha: string;
  bucket: DeliveryBucket;
  cause?: string;
  device: string;
  bridge_id: string;
  destination_ref: string;
  provider: string;
  landed_local: boolean;
  stale_base_possible: boolean;
  offline: boolean;
  reported_at: string;
}
export interface DeliveryTask {
  task_id: string;
  title: string;
  state: string;
  bucket?: DeliveryBucket | '';
  refs?: DeliveryRef[] | null;
  integration_task_id?: string;
  integration_source_task_id?: string;
}
export interface DeliveryCheckpoint {
  clone_id: number;
  stage: string;
  device: string;
  branch: string;
  head_sha: string;
  bucket: DeliveryBucket;
  recorded_at: string;
}
export interface ChainDelivery extends DeliveryOverview {
  items?: DeliveryTask[] | null;
  next_cursor?: string;
}
export interface TaskDelivery {
  task: DeliveryTask;
  checkpoints?: DeliveryCheckpoint[] | null;
  next_cursor?: string;
}

export function hasPendingDelivery(bucket?: DeliveryBucket | '' | null) {
  return Boolean(bucket && bucket !== 'landed' && bucket !== 'no_work');
}

export function deliveryPagePath(scope: 'tasks' | 'task-chains', id: string, cursor?: string) {
  const suffix = cursor ? `?cursor=${encodeURIComponent(cursor)}` : '';
  return `/${scope}/${encodeURIComponent(id)}/delivery${suffix}`;
}

// WD-8 relay. Cached bridge observations are separate from the saved Hub refs.
export interface DeliveryDetailRef {
  clone_id: number;
  branch: string;
  head_sha?: string;
  ahead?: number | null;
  behind?: number | null;
  dirty_files?: number | null;
  landed_evidence?: 'ancestor' | 'content' | 'none';
  cross_copy?: { status: 'same' | 'diverged'; other_clone_ids: number[] };
  diffstat?: { files: number; insertions: number; deletions: number };
  as_of?: string;
  device_stale?: boolean;
}
export interface DeliveryOrphan {
  branch?: string;
  worktree?: string;
  head_sha: string;
  ahead?: number | null;
  as_of?: string;
}
export interface DeliveryDetails {
  status?: 'ok' | 'unavailable';
  refs?: DeliveryDetailRef[] | null;
  orphans?: DeliveryOrphan[] | null;
  as_of?: string;
}
export type DeliveryDetailsRequest = { chainId: string; directoryId: string; taskId?: string };
export function deliveryDetailsPath({ chainId, directoryId, taskId }: DeliveryDetailsRequest) {
  const query = taskId ? `task_id=${encodeURIComponent(taskId)}` : 'orphans=1';
  return `/task-chains/${encodeURIComponent(chainId)}/directories/${encodeURIComponent(directoryId)}/vcs/delivery-details?${query}`;
}
