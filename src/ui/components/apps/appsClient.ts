/**
 * What the Apps screens do at the Hub. Plain functions, not RTK mutations: an RTK mutation keeps
 * its arguments and answer in the store, and here that would be a secret, a file or a link's URL.
 *
 * Grants, secrets, files and volume deletions are sealed on this device (docs/app-grants.md,
 * docs/app-data.md); the Hub passes them on unread. The documents have exactly the members the
 * bridge accepts (src/contracts/app_wire.odin, src/ctl/app_cmds.odin).
 */
import { cookieJsonFetch, cookieMutation } from '../../api/cookieFetch';
import { appPath, envPath, type App, type AppEnvName, type AppGrant, type AppLink, type AppRelease, type AppRun, type AppVolume } from '../../api/endpoints/apps';
import { fetchBridgeBootId, randomHex } from '../../api/endpoints/shells';
import { bytesToBase64, containsVaultArmored, decryptEmbeddedVaultTokens, encryptVaultCommand, getActiveVaultKey } from '../../utils/vaultContent';
import type { InputDef, InputValues, PickedFile } from './inputTypes';

export const FILE_PART_BYTES = 256 * 1024; // a bridge command holds 1 MiB, sealed and encoded

const enc = encodeURIComponent;

/** Seals an app document (grant, run input, volume delete, stored secret) as a command. */
async function seal(document: object): Promise<string> {
  const key = getActiveVaultKey();
  if (!key) throw new Error('Unlock this device first. This is sealed here, so the Hub cannot read it.');
  return encryptVaultCommand(JSON.stringify(document), key);
}

/** What makes a sealed document usable once, now, by one bridge process. */
function fresh(bootId: string) {
  return { boot_id: bootId, nonce: randomHex(16), timestamp: Date.now() };
}

// ── Runs ──

export interface Started { run: AppRun; note: string }
export interface RunChoice { version?: number; commit?: string }

const inEnv = (app: App, env: AppEnvName, verb: string, body: object): Promise<any> => cookieMutation(envPath(app.app_id, env, verb), 'POST', body);

export const startApp = (app: App, env: AppEnvName, choice: RunChoice = {}): Promise<Started> => inEnv(app, env, 'start', choice);
export const restartApp = (app: App, env: AppEnvName, choice: RunChoice = {}): Promise<Started> => inEnv(app, env, 'restart', choice);
export const rollbackApp = (app: App, version: number): Promise<Started> => inEnv(app, 'prod', 'rollback', { version });
export const stopApp = (app: App, env: AppEnvName): Promise<App> => inEnv(app, env, 'stop', {});
export const checkForUpdates = (app: App, env: AppEnvName): Promise<{ found: boolean; commit: string; reason: string; message: string }> => inEnv(app, env, 'check', {});
export const stopRun = (runId: string): Promise<AppRun> => cookieMutation(`/app-runs/${enc(runId)}/stop`, 'POST', {});

/** The last lines of a process. `known` is how many lines there were before. */
export async function readRunLog(runId: string, process: string, known = 0): Promise<{ lines: string[]; total: number }> {
  const page = 200;
  const get = (offset: number) => cookieJsonFetch(`/app-runs/${enc(runId)}/logs?${new URLSearchParams({ process, offset: String(offset), limit: String(page) })}`);
  let offset = Math.max(0, known - page);
  let data = await get(offset);
  const total = Number(data?.total_lines ?? 0);
  if (total > offset + page || total < known) {
    offset = Math.max(0, total - page);
    data = await get(offset);
  }
  const lines: string[] = Array.isArray(data?.lines) ? data.lines : [];
  if (lines.at(-1) === '') lines.pop();
  return { lines: await Promise.all(lines.map((l) => (containsVaultArmored(l) ? decryptEmbeddedVaultTokens(l) : l))), total };
}

// ── Scripts ──

export interface Submission { document: Record<string, unknown>; secrets: Array<[string, string]>; files: Array<[string, File]> }

/** What the Hub gets and keeps (no secret, no file content), and what is sent sealed. */
export function submissionOf(defs: InputDef[], values: InputValues): Submission {
  const out: Submission = { document: {}, secrets: [], files: [] };
  for (const def of defs) {
    const value = values[def.name];
    if (value === undefined || value === '' || (Array.isArray(value) && value.length === 0)) continue;
    if (def.type === 'secret') {
      out.secrets.push([def.name, String(value)]);
      out.document[def.name] = { secret: true };
    } else if (def.type === 'file') {
      const picked = value as PickedFile[];
      if (picked.some((p) => !p.file)) throw new Error(`${def.label}: choose the files again.`);
      out.document[def.name] = picked.map((p) => ({ name: p.name, size: p.sizeBytes }));
      for (const p of picked) out.files.push([def.name, p.file!]);
    } else {
      out.document[def.name] = value;
    }
  }
  return out;
}

async function sendInput(run: AppRun, bootId: string, part: { kind: string; input: string; name: string; offset: number; data: string }): Promise<void> {
  const sealed = await seal({ bridge_id: run.bridge_id, session_id: run.run_id, app_id: run.app_id, env_id: run.env_id, ...fresh(bootId), ...part });
  await cookieMutation(`/app-runs/${enc(run.run_id)}/inputs`, 'POST', { sealed });
}

async function sendInputs(run: AppRun, inputs: Submission): Promise<void> {
  const bootId = await fetchBridgeBootId(run.bridge_id);
  for (const [input, data] of inputs.secrets) await sendInput(run, bootId, { kind: 'app_run_secret', input, name: '', offset: 0, data });
  for (const [input, file] of inputs.files) {
    let offset = 0;
    do {
      const bytes = new Uint8Array(await file.slice(offset, offset + FILE_PART_BYTES).arrayBuffer());
      await sendInput(run, bootId, { kind: 'app_run_file', input, name: file.name, offset, data: bytes.length ? bytesToBase64(bytes) : '' });
      offset += bytes.length;
      if (bytes.length === 0) break;
    } while (offset < file.size);
    if (offset !== file.size) throw new Error(`${file.name} changed while it was read.`);
  }
}

/** Starts a script run. If a secret or file does not arrive, the run is stopped: it would only wait. */
export async function runScript(app: App, env: AppEnvName, script: string, defs: InputDef[], values: InputValues): Promise<Started> {
  const inputs = submissionOf(defs, values);
  const sealed = inputs.secrets.length > 0 || inputs.files.length > 0;
  if (sealed && !getActiveVaultKey()) throw new Error('Unlock this device first. Secrets and files are sealed here.');
  // Text: the Hub checks exactly what was sent, and refuses any body with a member named "token".
  const started: Started = await cookieMutation(envPath(app.app_id, env, 'scripts', script, 'runs'), 'POST', { inputs: JSON.stringify(inputs.document) });
  if (!sealed) return started;
  try {
    await sendInputs(started.run, inputs);
  } catch (error) {
    const why = error instanceof Error ? error.message : 'unknown error';
    const stopped = await stopRun(started.run.run_id).then(() => true, () => false);
    throw new Error(`The secrets or files did not arrive (${why}). ${stopped ? 'The run was stopped.' : 'Stop the run and try again.'}`);
  }
  return started;
}

// ── Settings, grants ──

export const updateRelease = (app: App, release: AppRelease): Promise<App> => cookieMutation(appPath(app.app_id), 'PATCH', { release });
export const bindRole = (app: App, env: AppEnvName, role: string, bridgeId: string): Promise<App> =>
  cookieMutation(envPath(app.app_id, env, 'bindings', role), bridgeId ? 'PUT' : 'DELETE', bridgeId ? { bridge_id: bridgeId } : undefined);

/** Asks each bridge, so it takes a moment. */
export async function readGrants(appId: string, env: AppEnvName): Promise<AppGrant[]> {
  const data = await cookieJsonFetch(envPath(appId, env, 'grants'));
  return Array.isArray(data?.grants) ? data.grants : [];
}

export interface GrantInput { bridgeId: string; path: string; release: AppRelease }

export function grantDocument(app: App, envId: string, grant: GrantInput, bootId: string) {
  return {
    bridge_id: grant.bridgeId, session_id: envId, kind: 'app_grant', ...fresh(bootId), app_id: app.app_id,
    project_id: app.project_id, project_path: grant.path, manifest_path: app.manifest_path, ref_kind: grant.release.kind, ref: grant.release.ref,
  };
}

function envId(app: App, env: AppEnvName): string {
  const found = app.envs.find((e) => e.name === env);
  if (!found) throw new Error('The app has no such environment.');
  return found.env_id;
}

export async function approveGrant(app: App, env: AppEnvName, grant: GrantInput): Promise<void> {
  const sealed = await seal(grantDocument(app, envId(app, env), grant, await fetchBridgeBootId(grant.bridgeId)));
  await cookieMutation(envPath(app.app_id, env, 'grants'), 'POST', { bridge_id: grant.bridgeId, sealed });
}

export async function revokeGrant(app: App, env: AppEnvName, bridgeId: string): Promise<void> {
  const bootId = await fetchBridgeBootId(bridgeId);
  const sealed = await seal({ bridge_id: bridgeId, session_id: envId(app, env), kind: 'app_grant_remove', ...fresh(bootId), app_id: app.app_id });
  await cookieMutation(envPath(app.app_id, env, 'grants', 'revoke'), 'POST', { bridge_id: bridgeId, sealed });
}

// ── Secrets and volumes ──

export async function putSecret(app: App, env: AppEnvName, name: string, value: string): Promise<void> {
  const sealed = await seal({ type: 'app_secret', app_id: app.app_id, env_id: envId(app, env), name, value });
  await cookieMutation(envPath(app.app_id, env, 'secrets', name), 'PUT', { sealed });
}

export const removeSecret = (app: App, env: AppEnvName, name: string): Promise<void> => cookieMutation(envPath(app.app_id, env, 'secrets', name), 'DELETE');

export async function deleteVolume(app: App, env: AppEnvName, volume: AppVolume, confirm: string): Promise<void> {
  const bootId = await fetchBridgeBootId(volume.bridge_id);
  const sealed = await seal({ bridge_id: volume.bridge_id, session_id: volume.env_id, kind: 'app_volume_delete', ...fresh(bootId), app_id: app.app_id, name: volume.name });
  await cookieMutation(envPath(app.app_id, env, 'volumes', volume.volume_id, 'delete'), 'POST', { confirm, sealed });
}

// ── App deletion ──

interface DeleteItem { id: string; env_id: string; bridge_id: string; name: string; removed?: boolean }
export interface AppDeletePreview {
  app_id: string;
  slug: string;
  references: { app_id: string; slug: string; env: AppEnvName; name: string }[];
  grants: DeleteItem[];
  volumes: DeleteItem[];
}

export const previewAppDeletion = (appId: string, signal?: AbortSignal): Promise<AppDeletePreview> =>
  cookieJsonFetch(`${appPath(appId)}/deletion`, { signal });

export async function deleteApp(plan: AppDeletePreview, confirm: string): Promise<void> {
  if (confirm !== plan.slug) throw new Error('Type the app slug to confirm deletion.');
  const bootIds = new Map<string, Promise<string | null>>();
  const orders = (items: DeleteItem[], kind: 'app_grant_remove' | 'app_volume_delete') =>
    Promise.all(items.filter((item) => !item.removed).map(async (item) => {
      if (!bootIds.has(item.bridge_id)) bootIds.set(item.bridge_id, fetchBridgeBootId(item.bridge_id).catch(() => null));
      const bootId = await bootIds.get(item.bridge_id);
      if (!bootId) return null; // let the Hub stop runs and report the exact pending machine work
      const sealed = await seal({
        bridge_id: item.bridge_id, session_id: item.env_id, kind, ...fresh(bootId), app_id: plan.app_id,
        ...(kind === 'app_volume_delete' ? { name: item.name } : {}),
      });
      return { id: item.id, sealed };
    }));
  const [grants, volumes] = await Promise.all([orders(plan.grants ?? [], 'app_grant_remove'), orders(plan.volumes ?? [], 'app_volume_delete')]);
  await cookieMutation(appPath(plan.app_id), 'DELETE', {
    confirm, references: plan.references ?? [], grants: grants.filter(Boolean), volumes: volumes.filter(Boolean),
  });
}

// ── Secret links ──

/** The URL is in this answer and nowhere else: show it, and let go of it. */
export const createLink = (app: App, hours: number | null): Promise<{ link: AppLink; url: string }> =>
  cookieMutation(envPath(app.app_id, 'prod', 'links'), 'POST', hours === null ? {} : { expires_in_hours: hours });
export const revokeLink = (app: App, linkId: string): Promise<void> => cookieMutation(envPath(app.app_id, 'prod', 'links', linkId, 'revoke'), 'POST', {});
export const turnOffAllLinks = (): Promise<{ revoked: number }> => cookieMutation('/app-links/off', 'POST', {});
