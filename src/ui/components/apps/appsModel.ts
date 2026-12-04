/** Names, states and choices of the Apps screens. Pure; tested in tests/ui_apps_test.ts. */
import type { App, AppActor, AppEnv, AppEnvName, AppLink, AppPackage, AppProcessStatus, AppRun, PackageProcess } from '../../api/endpoints/apps';
import { refill } from './inputs.ts';
import type { InputDef, InputValues } from './inputTypes.ts';
import type { Tone } from './ui';

export const APPS_ROUTE = '/apps';
export const APP_TABS = [['processes', 'Processes'], ['scripts', 'Scripts'], ['versions', 'Versions'], ['data', 'Data'], ['settings', 'Settings']] as const;
export type AppTab = (typeof APP_TABS)[number][0];

export function isAppsRoute(path: string): boolean {
  return path === APPS_ROUTE || path.startsWith(`${APPS_ROUTE}/`);
}

export function appHref(slug: string, tab?: AppTab): string {
  return `#${APPS_ROUTE}/${encodeURIComponent(slug)}${tab ? `/${tab}` : ''}`;
}

/** `/apps/<id or slug>[/<tab>]`; an unknown tab is the first one that applies. */
export function parseAppRoute(path: string): { ref: string; tab?: AppTab } {
  const [ref = '', tab = ''] = path.slice(APPS_ROUTE.length + 1).split('/');
  let decoded = ref;
  try { decoded = decodeURIComponent(ref); } catch { /* as it is */ }
  return { ref: decoded, tab: APP_TABS.some(([id]) => id === tab) ? (tab as AppTab) : undefined };
}

export const envOf = (app: App, name: AppEnvName): AppEnv | undefined => app.envs.find((e) => e.name === name);

const OPEN_STATUSES = ['preparing', 'starting', 'running', 'degraded', 'stopping'];

/** A run ends with `finished_at`: a failed one stays open until its processes are gone. */
export const runIsOpen = (run: AppRun | null | undefined): boolean => Boolean(run && !run.finished_at && (OPEN_STATUSES.includes(run.status) || run.status === 'failed'));

/** What Stop stops: a run that is meant to be running. */
export const canStop = (env: AppEnv | undefined): boolean => Boolean(env?.run && runIsOpen(env.run) && env.run.desired === 'running' && env.run.status !== 'failed');

/** Nothing of the environment is running, so its data may be deleted. Scripts count too. */
export const isIdle = (runs: AppRun[]): boolean => !runs.some(runIsOpen);

/** The owner's address; only while there is something to open. */
export function openUrl(env: AppEnv | undefined): string {
  if (!env?.url || !env.run || !['running', 'degraded'].includes(env.run.status)) return '';
  return /^https?:\/\//.test(env.url) ? env.url : '';
}

interface Shown { label: string; tone: Tone }

const RUN_STATUS: Record<string, Shown> = {
  preparing: { label: 'Preparing', tone: 'pending' },
  starting: { label: 'Starting', tone: 'pending' },
  running: { label: 'Running', tone: 'success' },
  degraded: { label: 'Degraded', tone: 'warning' },
  stopping: { label: 'Stopping', tone: 'pending' },
  stopped: { label: 'Stopped', tone: 'neutral' },
  failed: { label: 'Failed', tone: 'danger' },
};

export function runShown(run: AppRun | null | undefined): Shown {
  if (!run) return { label: 'Stopped', tone: 'neutral' };
  if (run.desired === 'stopped' && runIsOpen(run) && run.status !== 'failed') return RUN_STATUS.stopping;
  return RUN_STATUS[run.status] ?? { label: run.status, tone: 'neutral' };
}

/** Who acted for the owner, when it was not the owner: an agent or an AI connection (MCP). Empty otherwise. */
export function actorNote(actor: AppActor | null | undefined): string {
  if (actor?.kind === 'agent') return 'an agent';
  if (actor?.kind === 'mcp') return 'an AI connection';
  return '';
}

/** "Started by an AI connection. Stopped by an agent." for the app's run; empty when the owner did both. */
export function runActorsText(run: AppRun | null | undefined): string {
  if (!run) return '';
  const started = actorNote(run.started_by);
  const stopped = actorNote(run.stopped_by);
  return [started ? `Started by ${started}.` : '', stopped ? `Stopped by ${stopped}.` : ''].filter(Boolean).join(' ');
}

/** A script that ended well is `stopped` with exit code 0. */
export function scriptRunShown(run: AppRun): Shown {
  if (run.status === 'stopped') {
    if (run.exit_code === 0) return { label: 'Succeeded', tone: 'success' };
    return run.stopped_by ? { label: 'Stopped', tone: 'neutral' } : { label: 'Ended', tone: 'neutral' };
  }
  return runShown(run);
}

const PROCESS_STATUS: Record<AppProcessStatus, Shown> = {
  pending: { label: 'Waiting', tone: 'pending' },
  starting: { label: 'Starting', tone: 'pending' },
  running: { label: 'Healthy', tone: 'success' },
  stopping: { label: 'Stopping', tone: 'pending' },
  stopped: { label: 'Stopped', tone: 'neutral' },
  failed: { label: 'Failed', tone: 'danger' },
};

/** A machine that is away can neither be healthy nor be known to have failed. */
export function processShown(status: AppProcessStatus | undefined, machineOnline: boolean): Shown {
  if (!status) return { label: 'Stopped', tone: 'neutral' };
  if (!machineOnline && status !== 'stopped' && status !== 'failed') return { label: 'Machine offline', tone: 'warning' };
  return PROCESS_STATUS[status] ?? { label: status, tone: 'neutral' };
}

const REASONS: Record<string, string> = {
  preparing: 'The machine is fetching and building the code.',
  waiting_for_previous_run: 'Waiting until the previous run has stopped.',
  vault_locked: 'The vault is locked on the machine. Unlock it to go on.',
  grant_missing: 'The machine is not approved to run this app. Approve it under Settings.',
  grant_mismatch: 'The approval on the machine is for other settings. Approve it again under Settings.',
  grant_unreadable: 'The approval on the machine cannot be read. Approve it again under Settings.',
  grant_changed: 'The approval changed while the code was prepared.',
  grant_expired: 'The approval arrived too late or was used before. Approve it again.',
  grant_stale_epoch: 'The approval was sealed before the vault key changed. Approve it again.',
  bridge_offline: 'The machine is offline. It goes on when the machine is back.',
  bridge_unavailable: 'The machine did not answer.',
  no_machine: 'Choose the machine this app runs on, under Settings.',
  secret_missing: 'A secret has no value. Set it under Settings.',
  secret_locked: 'A secret is sealed with a vault key the machine does not hold. Unlock the machine again, or set the secret again.',
  secret_unreadable: 'A secret cannot be read. Set it again under Settings.',
  secrets_too_large: 'The secrets of one process are too large.',
  app_volume_in_use: 'Something else is using the data.',
  app_volume_missing: 'The data is not on its machine any more. Restore the directory, or delete the volume to begin again.',
  app_volume_failed: 'The directory for the data could not be used.',
  volume_on_other_machine: 'The data is on another machine. Bind the role to that machine.',
  commit_differs: 'Another machine of this app does not have the same commit. Push or fetch it there.',
  bridge_without_streams: 'A machine of this app is too old to reach the others. Update it.',
  needs_running_app: 'This script needs the app running.',
  inputs_missing: 'The secrets or files for this run did not arrive.',
  process_failed: 'A process failed.',
  unhealthy: 'A process does not answer its health check.',
  restarting: 'A process ended and is started again.',
  restart_budget_spent: 'A process ended too often.',
  exit_code: 'The script failed with this exit code.',
  unknown_script: 'This version has no such script.',
  manifest_changed: 'The manifest is not the one this version was recorded with.',
  grant_invalid: 'The machine refused the approval. Check the checkout path and the branch or tag.',
  grant_bad_seal: 'The approval was not sealed for this vault.',
  grant_wrong_target: 'The approval was for another machine or an earlier start of it. Approve it again.',
  health_timeout: 'A process did not become healthy in time.',
  manifest_invalid: 'The manifest of this version is not valid.',
  manifest_missing: 'The manifest was not found in this version.',
  ref_not_found: 'The published branch or tag was not found.',
  commit_not_published: 'This commit is not part of the published branch or tag.',
  rule_changed: 'The publish rule changed meanwhile.',
  no_processes: 'This package has only scripts.',
  timeout: 'The script took too long and was stopped.',
  lost: 'Nobody saw this run end. It is not run again by itself.',
};

/** How a reason reads when it is about one machine of a run on several machines; `{m}` is the machine's name. */
const MACHINE_REASONS: Record<string, string> = {
  preparing: '{m} is fetching and building the code.',
  vault_locked: 'The vault is locked on {m}. Unlock it to go on.',
  grant_missing: '{m} is not approved to run this app. Approve it under Settings.',
  grant_mismatch: 'The approval on {m} is for other settings. Approve it again under Settings.',
  grant_unreadable: 'The approval on {m} cannot be read. Approve it again under Settings.',
  bridge_offline: '{m} is offline. The app goes on there when it is back.',
  bridge_unavailable: '{m} did not answer.',
  commit_differs: '{m} does not have the commit the other machines run. Push it, or fetch it there.',
  bridge_without_streams: '{m} is too old to reach the other machines of this app. Update its bridge.',
};

const BRIDGE_ID = /^brg_[A-Za-z0-9_-]+$/;
const BRIDGE_PREFIX = /^(brg_[A-Za-z0-9_-]+): /;

/**
 * A reason as words; `detail` names what it is about. Unknown codes are shown as they are. With `nameOf`, a detail
 * that is a machine (a run on several machines names the one it is about) reads with that machine's name.
 */
export function reasonText(reason: string, detail = '', nameOf?: (bridgeId: string) => string): string {
  if (!reason) return '';
  const text = REASONS[reason] ?? `${reason.replace(/_/g, ' ')}.`;
  if (nameOf && BRIDGE_ID.test(detail)) {
    const machine = nameOf(detail);
    const about = MACHINE_REASONS[reason];
    return about ? about.replace('{m}', machine) : `On ${machine}: ${text}`;
  }
  // A build that failed on another machine: "<bridge>: <message>".
  if (nameOf) detail = detail.replace(BRIDGE_PREFIX, (_, id: string) => `${nameOf(id)}: `);
  return detail ? `${text} (${detail})` : text;
}

export function grantShown(state: string): Shown & { text: string } {
  if (state === 'granted') return { label: 'Approved', tone: 'success', text: 'This machine may prepare and run it unattended.' };
  if (state === 'grant_missing') return { label: 'Not approved', tone: 'warning', text: 'This machine refuses to run it until you approve.' };
  if (state === 'bridge_offline') return { label: 'Offline', tone: 'neutral', text: 'The machine cannot be asked now.' };
  if (state === 'vault_locked') return { label: 'Vault locked', tone: 'warning', text: 'Unlock the vault on this machine.' };
  return { label: state.startsWith('grant_') ? 'Approve again' : 'Unknown', tone: 'warning', text: reasonText(state) };
}

/** Machines an environment names: bound, approved, or running it. */
export function machinesOf(env: AppEnv | undefined): string[] {
  if (!env) return [];
  return [...new Set([...(env.bindings ?? []).map((b) => b.bridge_id), ...(env.run && runIsOpen(env.run) ? [env.run.bridge_id] : []), ...(env.granted_on ?? [])])].filter(Boolean);
}

/**
 * The machine a process runs on: where the run placed it, else where its role is bound, else where the app starts
 * (`fallback`). '' when that is not known yet. As the Hub places them (docs/app-runs.md, "Several machines").
 */
export function machineOfProcess(name: string, role: string, placed: Array<{ name: string; bridge_id: string }>, bindings: AppEnv['bindings'], fallback: string): string {
  return placed.find((p) => p.name === name)?.bridge_id || (bindings ?? []).find((b) => b.role === role)?.bridge_id || fallback;
}

/**
 * Where an unbound role runs, as the Hub's choose_bridge (entries.odin) places a run: the machine the open run started
 * on; else the binding of the package's first process's role (`firstRole`, manifest order); else the first binding
 * (the Hub lists them by role); else the only approved machine.
 */
export function startMachine(env: AppEnv | undefined, firstRole = ''): string {
  if (env?.run && runIsOpen(env.run)) return env.run.bridge_id;
  const bindings = env?.bindings ?? [];
  const bound = (firstRole ? bindings.find((b) => b.role === firstRole) : undefined) ?? bindings[0];
  if (bound?.bridge_id) return bound.bridge_id;
  return env?.granted_on?.length === 1 ? env.granted_on[0] : '';
}

export interface NeedRoute { need: string; machine: string; how: 'direct' | 'hub' | 'unknown' }

/** Where each need of a process resolves: its machine, and whether the call stays on the machine or goes through the Hub. */
export function needRoutes(needs: string[], from: string, machineOf: (name: string) => string): NeedRoute[] {
  return needs.map((need) => {
    const machine = machineOf(need);
    return { need, machine, how: !machine || !from ? 'unknown' : machine === from ? 'direct' : 'hub' };
  });
}

/** Machines an open run uses: where it started, and where its roles are bound. */
export function runMachinesOf(env: AppEnv | undefined): string[] {
  if (!env?.run || !runIsOpen(env.run)) return [];
  return [...new Set([env.run.bridge_id, ...(env.bindings ?? []).map((b) => b.bridge_id)])].filter(Boolean);
}

/** Callers first, so the map reads in the direction of the calls. */
export function inCallOrder<T extends { name: string; needs: string[] }>(processes: T[]): T[] {
  const depth = (p: T, seen: string[]): number => {
    const callers = processes.filter((x) => x.needs.includes(p.name) && !seen.includes(x.name));
    return callers.length === 0 ? 0 : 1 + Math.max(...callers.map((c) => depth(c, [...seen, p.name])));
  };
  return [...processes].sort((a, b) => depth(a, []) - depth(b, []));
}

/** Roles of a package, with who plays them. */
export function rolesOf(pkg: AppPackage | undefined): Array<{ role: string; names: string[]; volumes: string[] }> {
  const roles = new Map<string, { role: string; names: string[]; volumes: string[] }>();
  for (const part of [...(pkg?.processes ?? []), ...(pkg?.scripts ?? [])]) {
    const entry = roles.get(part.role) ?? { role: part.role, names: [], volumes: [] };
    entry.names.push(part.name);
    entry.volumes.push(...part.volumes);
    roles.set(part.role, entry);
  }
  return [...roles.values()];
}

export const secretsOf = (pkg: AppPackage | undefined): string[] => [...new Set([...(pkg?.processes ?? []), ...(pkg?.scripts ?? [])].flatMap((p) => p.secrets))];
export const usersOfVolume = (pkg: AppPackage | undefined, name: string): string[] => [...(pkg?.processes ?? []), ...(pkg?.scripts ?? [])].filter((p) => p.volumes.includes(name)).map((p) => p.name);
export const exposedOf = (pkg: AppPackage | undefined): PackageProcess[] => (pkg?.processes ?? []).filter((p) => p.expose);

/** Why a package cannot have a secret link, or '' when it can. */
export function noLinkReason(pkg: AppPackage | undefined): string {
  if (!pkg?.known) return '';
  if (pkg.processes.length === 0) return 'A secret link opens a page. This package has only scripts, and a script has no page to open: it runs with your inputs, secrets and machine access, so only you can run it.';
  if (exposedOf(pkg).length !== 1) return 'A secret link opens the one process with "expose": true. This package does not have exactly one.';
  return '';
}

/** What Run again puts in the form: never a secret or a file, which the history does not have. */
export function valuesFromRun(defs: InputDef[], inputs: Record<string, unknown> | null): InputValues {
  const kept = defs.filter((d) => d.type !== 'secret' && d.type !== 'file' && inputs?.[d.name] !== undefined);
  return refill(defs, Object.fromEntries(kept.map((d) => [d.name, inputs![d.name] as InputValues[string]])));
}

/** The form after a run took its values: secrets and files are let go. */
export function withoutSecrets(defs: InputDef[], values: InputValues): InputValues {
  return Object.fromEntries(defs.map((d) => [d.name, d.type === 'secret' ? '' : d.type === 'file' ? [] : values[d.name]]));
}

export const LINK_LIFETIMES: Array<{ value: string; label: string; hours: number | null }> = [
  { value: 'revoked', label: 'Until revoked', hours: null },
  { value: '1h', label: '1 hour', hours: 1 },
  { value: '1d', label: '1 day', hours: 24 },
  { value: '7d', label: '7 days', hours: 7 * 24 },
  { value: '30d', label: '30 days', hours: 30 * 24 },
];

export function linkExpiry(link: AppLink, now: number): string {
  if (link.state !== 'active') return '';
  if (!link.expires_at) return 'until revoked';
  const hours = Math.max(1, Math.round((Date.parse(link.expires_at) - now) / 3_600_000));
  return hours < 48 ? `expires in ${hours}h` : `expires in ${Math.round(hours / 24)} days`;
}

/** Manifests hold a relative path below the checkout: the machine's project path is its default. */
export function defaultGrantPath(paths: Array<{ bridge_id?: string; path?: string }> | undefined, bridgeId: string): string {
  return paths?.find((p) => p.bridge_id === bridgeId)?.path ?? '';
}

export function shortCommit(commit: string): string {
  return commit.slice(0, 12);
}

export function runDuration(run: AppRun, now: number): string {
  const from = Date.parse(run.started_at || run.created_at);
  const to = run.finished_at ? Date.parse(run.finished_at) : now;
  const seconds = Math.max(0, Math.round((to - from) / 1000));
  if (!Number.isFinite(seconds)) return '';
  return seconds < 90 ? `${seconds} s` : `${Math.floor(seconds / 60)} min ${seconds % 60} s`;
}
