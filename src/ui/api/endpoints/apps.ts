/**
 * Apps & Scripts reads (docs/apps-api.md). Every query carries the `App` tag, which a hub
 * `app` event and every action invalidate. Actions are in components/apps/appsClient.ts: an
 * RTK mutation would keep its arguments and answer in the store, and some hold a secret.
 */
import { heimdallApi } from '../heimdallApi';
import { cookieJsonFetch, customQueryError } from '../cookieFetch';
import { decryptVaultLabel, getActiveVaultKey, maskVaultArmored } from '../../utils/vaultContent';
import type { InputDef } from '../../components/apps/inputTypes';

export type AppEnvName = 'prod' | 'dev';
export type AppRunStatus = 'preparing' | 'starting' | 'running' | 'degraded' | 'stopping' | 'stopped' | 'failed';
export type AppProcessStatus = 'pending' | 'starting' | 'running' | 'stopping' | 'stopped' | 'failed';

export interface AppActor { kind: string; id: string }
export interface AppRelease { kind: 'branch' | 'tag'; ref: string }
export interface AppVersion {
  version_id: string; number: number; commit: string; source_ref: string; manifest_hash: string; created_at: string; newest: boolean;
}
export interface AppProcessRow {
  name: string; role: string; bridge_id: string; session_id: string; status: AppProcessStatus;
  restart_count: number; exit_code?: number | null; started_at: string; finished_at: string;
}
export interface AppRun {
  run_id: string; app_id: string; env_id: string; version_id: string; script: string; source: string; commit: string;
  status: AppRunStatus; desired: 'running' | 'stopped'; reason: string; reason_detail: string; bridge_id: string; dirty: boolean;
  inputs: Record<string, unknown> | null; exit_code?: number | null; started_by: AppActor; stopped_by?: AppActor | null;
  created_at: string; started_at: string; finished_at: string; processes: AppProcessRow[] | null;
}
export interface AppEnv {
  env_id: string; name: AppEnvName; url_label: string; url: string; desired: 'running' | 'stopped'; status: AppRunStatus;
  update_available: boolean; run?: AppRun | null; bindings: Array<{ role: string; bridge_id: string }> | null; granted_on: string[] | null;
}
export interface App {
  app_id: string; project_id: string; slug: string; name: string; description: string; state: string; deleting?: boolean; manifest_path: string;
  release: AppRelease; newest_version?: AppVersion | null; checked_at: string; check_error: string; envs: AppEnv[];
  created_at: string; updated_at: string;
}
export interface PackageProcess {
  name: string; role: string; port: string; health: string; restart: string;
  needs: string[]; secrets: string[]; volumes: string[]; expose: boolean;
}
export interface PackageScript {
  name: string; role: string; needs: string[]; secrets: string[]; volumes: string[]; inputs: InputDef[];
  timeout_seconds: number; stops_app: boolean;
}
export interface AppPackage { known: boolean; commit: string; processes: PackageProcess[]; scripts: PackageScript[] }
export interface AppSecret {
  name: string; version: number; set: boolean; from?: { app_id: string; env_id: string; name: string } | null; changed_by: AppActor; changed_at: string;
}
export interface AppVolume { volume_id: string; env_id: string; name: string; bridge_id: string; state: 'pending' | 'ready' | 'deleted'; created_at: string; updated_at: string }
/** Never has a token: the hub shows a link's URL once, in the answer that made it. */
export interface AppLink {
  link_id: string; env_id: string; state: 'active' | 'expired' | 'revoked'; created_by: AppActor;
  created_at: string; expires_at: string; revoked_at: string; last_opened_at: string;
}
export interface AppGrant { bridge_id: string; granted_at: string; state: string }

const enc = encodeURIComponent;
export const appPath = (ref: string, ...rest: string[]) => ['/apps', ref, ...rest].map((part, i) => (i === 0 ? part : enc(part))).join('/');
export const envPath = (appId: string, env: AppEnvName, ...rest: string[]) => appPath(appId, 'envs', env, ...rest);

async function label(text: string): Promise<string> {
  try { return maskVaultArmored(await decryptVaultLabel(text, getActiveVaultKey())); }
  catch { return maskVaultArmored(text); }
}

/** Odin writes an empty list as null. */
const list = <T>(value: T[] | null | undefined): T[] => (Array.isArray(value) ? value : []);

export async function readApp(raw: App): Promise<App> {
  return { ...raw, name: (await label(raw.name || '')) || raw.slug, description: await label(raw.description || ''), envs: list(raw.envs) };
}

export function readPackage(raw: any): AppPackage {
  const lists = (p: any) => ({ needs: list<string>(p.needs), secrets: list<string>(p.secrets), volumes: list<string>(p.volumes) });
  return {
    known: Boolean(raw?.known),
    commit: String(raw?.commit || ''),
    processes: list<any>(raw?.processes).map((p) => ({ ...p, ...lists(p) })),
    scripts: list<any>(raw?.scripts).map((s) => ({ ...s, ...lists(s), inputs: list(s.inputs) })),
  };
}

async function read<T>(path: string, map: (data: any) => T | Promise<T>): Promise<{ data: T } | { error: any }> {
  try { return { data: await map(await cookieJsonFetch(path)) }; }
  catch (error) { return { error: customQueryError(error) }; }
}

type EnvArg = { appId: string; env: AppEnvName };
const tags = (id: string) => [{ type: 'App' as const, id }];

export const appsApi = heimdallApi.injectEndpoints({
  endpoints: (build) => ({
    listApps: build.query<App[], void>({
      queryFn: () => read('/apps', (data) => Promise.all(list<App>(data?.apps).map(readApp))),
      providesTags: [{ type: 'App', id: 'LIST' }],
    }),
    /** `ref` is an id or a slug. A slug is not in an event, so LIST covers it: every event names LIST. */
    fetchApp: build.query<App, { ref: string }>({
      queryFn: ({ ref }) => read(appPath(ref), readApp),
      providesTags: [{ type: 'App', id: 'LIST' }],
    }),
    appVersions: build.query<AppVersion[], { appId: string }>({
      queryFn: ({ appId }) => read(appPath(appId, 'versions'), (data) => list<AppVersion>(data?.versions)),
      providesTags: (_r, _e, { appId }) => tags(appId),
    }),
    appPackage: build.query<AppPackage, EnvArg & { commit?: string }>({
      queryFn: ({ appId, env, commit }) => read(envPath(appId, env, 'package') + (commit ? `?commit=${enc(commit)}` : ''), readPackage),
      providesTags: (_r, _e, { appId }) => tags(appId),
    }),
    appRuns: build.query<AppRun[], EnvArg>({
      queryFn: ({ appId, env }) => read(`${envPath(appId, env, 'runs')}?limit=100`, (data) => list<AppRun>(data?.runs)),
      providesTags: (_r, _e, { appId }) => tags(appId),
    }),
    appRun: build.query<AppRun, { appId: string; runId: string }>({
      queryFn: ({ runId }) => read(`/app-runs/${enc(runId)}`, (data) => data as AppRun),
      providesTags: (_r, _e, { appId }) => tags(appId),
    }),
    appSecrets: build.query<AppSecret[], EnvArg>({
      queryFn: ({ appId, env }) => read(envPath(appId, env, 'secrets'), (data) => list<AppSecret>(data?.secrets)),
      providesTags: (_r, _e, { appId }) => tags(appId),
    }),
    appVolumes: build.query<AppVolume[], EnvArg>({
      queryFn: ({ appId, env }) => read(envPath(appId, env, 'volumes'), (data) => list<AppVolume>(data?.volumes)),
      providesTags: (_r, _e, { appId }) => tags(appId),
    }),
    appLinks: build.query<AppLink[], { appId: string }>({
      queryFn: ({ appId }) => read(envPath(appId, 'prod', 'links'), (data) => list<AppLink>(data?.links)),
      providesTags: (_r, _e, { appId }) => tags(appId),
    }),
  }),
});

/** What an app's event or action may have changed. */
export function appChangedTags(appId: string) {
  return [{ type: 'App' as const, id: 'LIST' }, { type: 'App' as const, id: appId }];
}

export const {
  useListAppsQuery, useFetchAppQuery, useAppVersionsQuery, useAppPackageQuery, useAppRunsQuery, useAppRunQuery,
  useAppSecretsQuery, useAppVolumesQuery, useAppLinksQuery,
} = appsApi;
