/**
 * Apps & Scripts — view types for the mock UI (dev-only, see src/ui/dev/appsDemo.tsx).
 * Vocabulary follows the platform plan: an app has processes on machines, versions that
 * are commits, volumes pinned to one machine, and a share policy. No backend exists yet.
 */

import type { InputDef, InputValues, PickedFile } from '../../components/apps/inputTypes.ts';

export type { InputDef, InputValue, InputValues, PickedFile } from '../../components/apps/inputTypes.ts';

export type AppStatus = 'stopped' | 'starting' | 'running' | 'degraded' | 'failed' | 'stopping';
export type ProcessState = 'stopped' | 'waiting' | 'starting' | 'running' | 'offline' | 'failed' | 'stopping';

export interface AppProcess {
  name: string;
  run: string;
  role: string;
  machine: string;
  needs: string[];
  /** Reachable from a browser through the app's URL. Everything else is internal. */
  exposed: boolean;
  state: ProcessState;
  /** When `state` was entered; drives the simulated transitions. */
  since: number;
  logs: string[];
}

export interface AppVersion {
  number: number;
  commit: string;
  /** Branch or tag the commit was published from. */
  ref: string;
  message: string;
  publishedAt: number;
  /** The version runs a migration, so volumes are snapshotted before it starts. */
  migrates?: boolean;
}

export interface PublishRule {
  mode: 'branch' | 'tag';
  ref: string;
}

export interface Snapshot {
  id: string;
  takenAt: number;
  reason: string;
  sizeMb: number;
  /** The version that last wrote this data. */
  dataVersion: number;
}

export interface Volume {
  name: string;
  machine: string;
  writer: string;
  envVar: string;
  sizeMb: number;
  snapshots: Snapshot[];
}

export interface DevRun {
  source: 'branch' | 'commit' | 'working-tree';
  ref: string;
  /** Uncommitted changes: only the machine holding the working tree can run them. */
  dirty: boolean;
  data: 'empty' | 'prod-snapshot';
  status: 'starting' | 'running' | 'stopping';
  since: number;
}

export type ShareMode = 'private' | 'users' | 'link' | 'public';

export interface Grant {
  id: string;
  label: string;
  email: string;
  /** Absent for an invite to an address with no Ninjy account yet. */
  userId?: string;
  addedAt: number;
  lastOpenedAt?: number;
}

export interface SecretLink {
  id: string;
  token: string;
  createdAt: number;
  /** `null` = does not expire. */
  expiresAt: number | null;
  revokedAt?: number;
}

export interface SharePolicy {
  mode: ShareMode;
  grants: Grant[];
  links: SecretLink[];
}

export interface Session {
  id: string;
  /** Viewer id, or an anonymous label. */
  viewer: string;
  label: string;
  linkToken?: string;
  openedAt: number;
  /** `revoked`: access went away. `owner`: ended by the owner. `closed`: viewer left. */
  ended?: 'revoked' | 'owner' | 'closed';
}

export interface ActivityEntry {
  id: string;
  at: number;
  who: string;
  what: string;
}

export interface SecretSetting {
  name: string;
  machine: string;
  set: boolean;
}

export interface ScriptRun {
  id: string;
  number: number;
  version: number;
  startedAt: number;
  endedAt?: number;
  status: 'running' | 'succeeded' | 'failed' | 'stopped';
  exitCode?: number;
  /** Secrets are dropped before the run is recorded. */
  inputs: InputValues;
  output: string[];
  results: PickedFile[];
  /** Simulation only: what is still to come. */
  pending?: { lines: string[]; exitCode: number; results: PickedFile[]; nextAt: number };
}

export interface InputPreset {
  id: string;
  name: string;
  values: InputValues;
}

/** What to do once a stop has finished. */
export interface AfterStop {
  start?: { version: number };
  snapshot?: { reason: string };
  restore?: { volume: string; snapshotId: string };
}

export interface App {
  id: string;
  name: string;
  kind: 'app' | 'script';
  description: string;
  shape: string;
  repo: string;
  manifestPath: string;
  urlLabel: string;
  status: AppStatus;
  statusNote?: string;
  processes: AppProcess[];
  versions: AppVersion[];
  runningVersion: number | null;
  /** Newest version that has run on the current data; survives a stop. `null` = no data yet. */
  dataVersion: number | null;
  publish: PublishRule;
  /** Simulation only: what "Check for updates" finds. */
  unpublished?: AppVersion;
  volumes: Volume[];
  share: SharePolicy;
  sessions: Session[];
  activity: ActivityEntry[];
  secrets: SecretSetting[];
  dev: DevRun | null;
  afterStop?: AfterStop;
  failNextStart?: boolean;
  inputs: InputDef[];
  runs: ScriptRun[];
  presets: InputPreset[];
  /** Mock only: one-click example values for the Run form. */
  demoFills: Array<{ label: string; values: InputValues }>;
}

export interface Machine {
  name: string;
  online: boolean;
}

export type ViewerId = 'owner' | 'asha' | 'ben' | 'signed-out';

export interface TaskItem {
  id: string;
  title: string;
  who: string;
  done: boolean;
}

export interface AppsState {
  apps: App[];
  machines: Machine[];
  /** Rows "stored" by the Team Tasks example. */
  tasks: TaskItem[];
  showEmpty: boolean;
  /** Freezes timed transitions, so a transitional state can be looked at. */
  paused: boolean;
  seq: number;
  now: number;
}

export type VisitPage =
  | 'opened'
  | 'sign-in'
  | 'no-access'
  | 'stopped'
  | 'link-expired'
  | 'link-revoked'
  | 'session-ended'
  | 'no-page';
