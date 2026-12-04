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
  submitted_head_sha?: string;
  submitted_dest_sha?: string;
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
  submitted_commits?: { base_sha: string; state: 'complete' | 'missing_base' | 'unavailable' | 'limit'; commits: string[] };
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

// WD-8 v1 relay. Cached bridge observations are separate from saved Hub refs.
export interface DeliveryDetailRef {
  clone_id: string;
  bridge_id: string;
  branch: string;
  head_sha: string;
  ahead: number | null;
  behind: number | null;
  dirty_files: number | null;
  landed_evidence: 'ancestor' | 'content' | 'none' | null;
  cross_copy: { state: 'same' | 'different'; other_clone_ids: string[] } | null;
  diffstat: { files: number; insertions: number; deletions: number; truncated: boolean } | null;
  as_of: string | null;
}
export interface DeliveryOrphan {
  clone_id: string;
  bridge_id: string;
  kind: 'branch' | 'worktree';
  name: string;
  path: string | null;
  head_sha: string;
  ahead: number | null;
  as_of: string;
}
export type DeliveryUnavailableReason = 'bridge_offline' | 'not_cached' | 'unsupported_vcs';
interface DeliveryDetailsEnvelope {
  v: 1;
  as_of: string | null;
}
export type DeliveryDetails =
  | (DeliveryDetailsEnvelope & { status: 'unavailable'; unavailable_reason: DeliveryUnavailableReason | null })
  | (DeliveryDetailsEnvelope & { status: 'ok'; unavailable_reason: null } &
    ({ refs: DeliveryDetailRef[]; orphans?: never } | { orphans: DeliveryOrphan[]; refs?: never }));
export type DeliveryDetailsRequest = { chainId: string; directoryId: string; taskId?: string };
export function deliveryDetailsPath({ chainId, directoryId, taskId }: DeliveryDetailsRequest) {
  const query = taskId ? `task_id=${encodeURIComponent(taskId)}` : 'orphans=1';
  return `/task-chains/${encodeURIComponent(chainId)}/directories/${encodeURIComponent(directoryId)}/vcs/delivery-details?${query}`;
}

export type TicketAction = 'send_for_review' | 'complete' | 'commit' | 'push' | 'merge';
export interface TicketActionInput {
  action: TicketAction;
  request_id?: string;
  preview?: boolean;
  bridge?: string;
  branch?: string;
  target?: string;
  message?: string;
}
export interface TicketActionResult {
  ok: boolean;
  code: string;
  bridge: string;
  branch: string;
  target: string;
}
