/**
 * In-memory store for the Apps & Scripts mock: a reducer plus a timed simulation.
 * Pure (time arrives as `state.now` through TICK). Tested in tests/ui_apps_mock_test.ts.
 */
import { createNextState } from '@reduxjs/toolkit';
import { checkAccess, DIRECTORY, isEmail, latestSession } from './access.ts';
import { forHistory, forPreset, validateInputs } from '../../components/apps/inputs.ts';
import { planPhotoRun, seedState } from './seed.ts';
import type {
  App, AppProcess, AppsState, AppStatus, DevRun, InputValues, ProcessState, PublishRule, ScriptRun, ShareMode, ViewerId, VisitPage,
} from './types.ts';

export const START_MS = 1_400;
export const STOP_MS = 900;
const DEV_MS = 2_000;
const RUN_LINE_MS = 700;
const LOG_EVERY_MS = 6_000;
const MAX_LOG_LINES = 100;

export type SimulatedVisit = Exclude<VisitPage, 'no-page' | 'session-ended'>;

export type Action =
  | { type: 'tick'; now: number }
  | { type: 'reset' }
  | { type: 'pause'; paused: boolean }
  | { type: 'empty'; empty: boolean }
  | { type: 'machine'; name: string; online: boolean }
  | { type: 'force-status'; appId: string; status: AppStatus }
  | { type: 'fail-next-start'; appId: string; fail: boolean }
  | { type: 'start'; appId: string; version?: number }
  | { type: 'stop'; appId: string }
  | { type: 'restart'; appId: string; version?: number; restore?: { volume: string; snapshotId: string } }
  | { type: 'restart-process'; appId: string; process: string }
  | { type: 'check-updates'; appId: string }
  | { type: 'publish-rule'; appId: string; rule: PublishRule }
  | { type: 'dev-start'; appId: string; dev: Pick<DevRun, 'source' | 'ref' | 'data'> }
  | { type: 'dev-stop'; appId: string }
  | { type: 'snapshot'; appId: string }
  | { type: 'restore'; appId: string; volume: string; snapshotId: string }
  | { type: 'delete-data'; appId: string; volume: string }
  | { type: 'share-mode'; appId: string; mode: ShareMode }
  | { type: 'grant'; appId: string; email: string }
  | { type: 'ungrant'; appId: string; grantId: string }
  | { type: 'link-create'; appId: string; lifetimeMs: number | null }
  | { type: 'link-expire'; appId: string; linkId: string }
  | { type: 'link-revoke'; appId: string; linkId: string }
  | { type: 'session-open'; appId: string; viewer: ViewerId; linkToken?: string }
  | { type: 'session-close'; appId: string; viewer: ViewerId }
  | { type: 'session-end'; appId: string; sessionId: string }
  | { type: 'bind'; appId: string; role: string; machine: string }
  | { type: 'secret-set'; appId: string; name: string }
  | { type: 'remove'; appId: string }
  | { type: 'run'; appId: string; values: InputValues }
  | { type: 'run-stop'; appId: string }
  | { type: 'preset-save'; appId: string; name: string; values: InputValues }
  | { type: 'preset-delete'; appId: string; presetId: string }
  | { type: 'task-toggle'; id: string }
  | { type: 'task-add'; title: string; who: string }
  | { type: 'simulate-visit'; page: SimulatedVisit };

export function newestVersion(app: App): number {
  return Math.max(...app.versions.map((v) => v.number));
}

/** A migration separates data written by `a` from what `b` expects, in either direction. */
export function migrationBetween(app: App, a: number, b: number): boolean {
  return app.versions.some((v) => v.migrates && v.number > Math.min(a, b) && v.number <= Math.max(a, b));
}

/** Starting `version` migrates existing data, so it is copied first. */
export function snapshotsBefore(app: App, version: number): boolean {
  return app.volumes.length > 0 && app.dataVersion !== null && version > app.dataVersion
    && migrationBetween(app, app.dataVersion, version);
}

export function updateAvailable(app: App): boolean {
  return app.runningVersion !== null && app.status !== 'stopped' && newestVersion(app) > app.runningVersion;
}

export function machinesOf(app: App): string[] {
  return [...new Set(app.processes.map((p) => p.machine))];
}

export function activeRun(app: App): ScriptRun | undefined {
  return app.runs.find((r) => r.status === 'running');
}

export function canStart(app: App): boolean {
  return app.kind === 'app' && (app.status === 'stopped' || app.status === 'failed');
}

export function canStop(app: App): boolean {
  return app.kind === 'app' && ['running', 'starting', 'degraded', 'failed'].includes(app.status);
}

/** Mutating data needs every writer down: volumes have a single writer. */
export function dataIsIdle(app: App): boolean {
  return app.status === 'stopped';
}

/** Nothing of it is running: no process, and no script run. */
export function isIdle(app: App): boolean {
  return app.status === 'stopped' && !activeRun(app);
}

export function isOnline(state: AppsState, machine: string): boolean {
  return state.machines.find((m) => m.name === machine)?.online ?? false;
}

function nextId(s: AppsState, prefix: string): string {
  s.seq += 1;
  return `${prefix}-${s.seq}`;
}

function log(app: App, process: string, line: string) {
  const p = app.processes.find((x) => x.name === process);
  if (!p) return;
  p.logs.push(line);
  if (p.logs.length > MAX_LOG_LINES) p.logs.splice(0, p.logs.length - MAX_LOG_LINES);
}

function setProcess(s: AppsState, app: App, name: string, state: ProcessState) {
  const p = app.processes.find((x) => x.name === name)!;
  p.state = state;
  p.since = s.now;
}

function note(s: AppsState, app: App, who: string, what: string) {
  app.activity.unshift({ id: nextId(s, 'a'), at: s.now, who, what });
}

/** Ends every open session whose viewer may no longer open the app. */
function endLostSessions(s: AppsState, app: App) {
  for (const session of app.sessions) {
    if (session.ended) continue;
    const viewer = session.viewer.startsWith('anon') ? 'signed-out' : session.viewer;
    if (checkAccess(app, viewer, session.linkToken, s.now).ok) continue;
    session.ended = 'revoked';
    note(s, app, session.label, 'had their session ended');
  }
}

function beginStart(s: AppsState, app: App, version: number) {
  app.status = 'starting';
  app.statusNote = undefined;
  app.runningVersion = version;
  for (const p of app.processes) {
    p.state = 'waiting';
    p.since = s.now;
    log(app, p.name, `starting v${version}`);
  }
}

function beginStop(s: AppsState, app: App) {
  app.status = 'stopping';
  app.statusNote = undefined;
  for (const p of app.processes) {
    if (p.state === 'stopped') continue;
    if (p.state === 'waiting' || p.state === 'failed') setProcess(s, app, p.name, 'stopped');
    else if (p.state !== 'offline') setProcess(s, app, p.name, 'stopping');
  }
}

function takeSnapshot(s: AppsState, app: App, reason: string) {
  for (const v of app.volumes) v.snapshots.unshift({ id: nextId(s, 'snap'), takenAt: s.now, reason, sizeMb: v.sizeMb, dataVersion: app.dataVersion ?? newestVersion(app) });
}

function restoreSnapshot(app: App, volume: string, snapshotId: string) {
  const v = app.volumes.find((x) => x.name === volume);
  const snap = v?.snapshots.find((x) => x.id === snapshotId);
  if (!v || !snap) return;
  v.sizeMb = snap.sizeMb;
  app.dataVersion = snap.dataVersion;
}

/** The upgrade guard: copy the data before a newer version migrates it. */
function prepareData(s: AppsState, app: App, version: number) {
  if (snapshotsBefore(app, version)) takeSnapshot(s, app, `Before upgrade to v${version}`);
  if (app.volumes.length > 0) app.dataVersion = Math.max(app.dataVersion ?? 0, version);
}

function startVersion(s: AppsState, app: App, version: number) {
  prepareData(s, app, version);
  beginStart(s, app, version);
}

function finishStop(s: AppsState, app: App) {
  const after = app.afterStop;
  app.status = 'stopped';
  app.statusNote = undefined;
  app.runningVersion = null;
  app.afterStop = undefined;
  if (!after) return;
  if (after.snapshot) takeSnapshot(s, app, after.snapshot.reason);
  if (after.restore) restoreSnapshot(app, after.restore.volume, after.restore.snapshotId);
  if (after.start) startVersion(s, app, after.start.version);
}

function settleFailed(app: App, process: AppProcess) {
  app.status = 'failed';
  app.statusNote = `${process.name} did not pass its health check in time.`;
}

function tickApp(s: AppsState, app: App) {
  if (app.status === 'starting') {
    const ready = (p: AppProcess) => p.needs.every((n) => app.processes.find((x) => x.name === n)?.state === 'running');
    for (const p of app.processes) {
      if (p.state === 'waiting' && ready(p) && isOnline(s, p.machine)) setProcess(s, app, p.name, 'starting');
      else if (p.state === 'starting' && s.now - p.since >= START_MS && isOnline(s, p.machine)) {
        if (app.failNextStart && p.exposed) {
          app.failNextStart = false;
          setProcess(s, app, p.name, 'failed');
          log(app, p.name, 'health check timed out');
          settleFailed(app, p);
          return;
        }
        setProcess(s, app, p.name, 'running');
        log(app, p.name, 'health check passed');
      }
    }
    // Another process may have failed before this restart; nothing left to wait for.
    const failed = app.processes.find((p) => p.state === 'failed');
    if (failed && !app.processes.some((p) => p.state === 'starting' || (p.state === 'waiting' && ready(p)))) {
      settleFailed(app, failed);
      return;
    }
    const blocked = app.processes.find((p) => p.state !== 'running' && !isOnline(s, p.machine));
    app.statusNote = blocked ? `Waiting for ${blocked.machine} to come back online.` : undefined;
    if (app.processes.every((p) => p.state === 'running')) app.status = 'running';
  } else if (app.status === 'stopping') {
    for (const p of app.processes) {
      const dependents = app.processes.filter((x) => x.needs.includes(p.name));
      if (p.state === 'stopping' && s.now - p.since >= STOP_MS && isOnline(s, p.machine)
        && dependents.every((x) => x.state === 'stopped' || x.state === 'offline')) {
        setProcess(s, app, p.name, 'stopped');
        log(app, p.name, 'stopped');
      }
    }
    const offline = app.processes.find((p) => p.state !== 'stopped' && !isOnline(s, p.machine));
    app.statusNote = offline ? `${offline.machine} is offline. The stop finishes when it reconnects.` : undefined;
    if (app.processes.every((p) => p.state === 'stopped')) finishStop(s, app);
  } else if (app.status === 'running') {
    for (const p of app.processes) {
      if (s.now - p.since >= LOG_EVERY_MS) {
        p.since = s.now;
        log(app, p.name, p.exposed ? 'GET / 200' : 'health check passed');
      }
    }
  }
  if (app.dev && s.now - app.dev.since >= DEV_MS) {
    if (app.dev.status === 'starting') app.dev.status = 'running';
    else if (app.dev.status === 'stopping') app.dev = null;
  }
}

function finishRun(s: AppsState, run: ScriptRun, status: ScriptRun['status'], exitCode: number) {
  run.status = status;
  run.exitCode = exitCode;
  run.endedAt = s.now;
  run.pending = undefined;
}

function tickRun(s: AppsState, app: App) {
  const run = activeRun(app);
  if (!run?.pending || s.now < run.pending.nextAt) return;
  // The machine holds the output; nothing more arrives until it is back.
  if (!isOnline(s, app.processes[0].machine)) return;
  const line = run.pending.lines.shift();
  if (line !== undefined) {
    run.output.push(line);
    run.pending.nextAt = s.now + RUN_LINE_MS;
    return;
  }
  run.results = run.pending.results;
  finishRun(s, run, run.pending.exitCode === 0 ? 'succeeded' : 'failed', run.pending.exitCode);
}

function setMachine(s: AppsState, name: string, online: boolean) {
  const machine = s.machines.find((m) => m.name === name);
  if (!machine || machine.online === online) return;
  machine.online = online;
  for (const app of s.apps) {
    if (app.kind !== 'app') continue;
    for (const p of app.processes) {
      if (p.machine !== name) continue;
      if (!online && ['running', 'starting', 'stopping'].includes(p.state)) {
        if (p.state === 'starting') setProcess(s, app, p.name, 'waiting');
        else setProcess(s, app, p.name, 'offline');
      } else if (online && p.state === 'offline') {
        setProcess(s, app, p.name, app.status === 'stopping' ? 'stopping' : 'running');
      }
    }
    const offline = [...new Set(app.processes.filter((p) => p.state === 'offline').map((p) => p.machine))];
    if (app.status !== 'running' && app.status !== 'degraded') continue;
    app.status = offline.length > 0 ? 'degraded' : 'running';
    app.statusNote = offline.length > 0
      ? `${offline.join(' and ')} ${offline.length === 1 ? 'is' : 'are'} offline. Processes are never restarted elsewhere.`
      : undefined;
  }
}

function forceStatus(s: AppsState, app: App, status: AppStatus) {
  for (const m of s.machines) setMachine(s, m.name, true);
  const all = (state: ProcessState) => app.processes.forEach((p) => setProcess(s, app, p.name, state));
  app.afterStop = undefined;
  app.statusNote = undefined;
  app.status = status;
  s.paused = status === 'starting' || status === 'stopping';
  if (status === 'stopped') {
    app.runningVersion = null;
    return all('stopped');
  }
  if (app.runningVersion === null) {
    app.runningVersion = newestVersion(app);
    prepareData(s, app, app.runningVersion);
  }
  if (status === 'stopping') return all('stopping');
  if (status === 'starting') {
    all('waiting');
    for (const p of app.processes) if (p.needs.length === 0) setProcess(s, app, p.name, 'starting');
    return;
  }
  all('running');
  if (status === 'failed') {
    const p = app.processes.find((x) => x.exposed) ?? app.processes[0];
    setProcess(s, app, p.name, 'failed');
    log(app, p.name, 'health check timed out');
    settleFailed(app, p);
  } else if (status === 'degraded') {
    app.status = 'running';
    setMachine(s, app.processes[app.processes.length - 1].machine, false);
  }
}

function simulateVisit(s: AppsState, page: SimulatedVisit) {
  const tasks = s.apps.find((a) => a.id === 'team-tasks');
  const recipes = s.apps.find((a) => a.id === 'recipe-box');
  if (!tasks || !recipes) return;
  if (page === 'link-expired' || page === 'link-revoked') {
    recipes.share.mode = 'link';
    recipes.share.links = [{
      id: nextId(s, 'l'), token: SIMULATED_TOKEN, createdAt: s.now - 86_400_000,
      expiresAt: page === 'link-expired' ? s.now - 3_600_000 : null,
      revokedAt: page === 'link-revoked' ? s.now - 3_600_000 : undefined,
    }];
    endLostSessions(s, recipes);
    return;
  }
  tasks.share.mode = 'users';
  const grants = tasks.share.grants.filter((g) => g.userId !== 'ben');
  if (!grants.some((g) => g.userId === 'asha')) grants.push({ id: nextId(s, 'g'), label: 'Asha', email: 'asha@example.com', userId: 'asha', addedAt: s.now });
  tasks.share.grants = grants;
  endLostSessions(s, tasks);
  if (page === 'opened') {
    const last = latestSession(tasks, 'asha');
    if (last?.ended === 'owner') last.ended = 'closed';
  }
  forceStatus(s, tasks, page === 'stopped' ? 'stopped' : 'running');
}

export const SIMULATED_TOKEN = 'demo-link';

/** Where a simulated visitor page lives: who is looking, and at what. */
export function visitTarget(page: SimulatedVisit): { viewer: ViewerId; hash: string } {
  switch (page) {
    case 'sign-in': return { viewer: 'signed-out', hash: '#/visit/team-tasks' };
    case 'no-access': return { viewer: 'ben', hash: '#/visit/team-tasks' };
    case 'link-expired':
    case 'link-revoked': return { viewer: 'signed-out', hash: `#/visit/recipe-box?link=${SIMULATED_TOKEN}` };
    default: return { viewer: 'asha', hash: '#/visit/team-tasks' };
  }
}

function apply(s: AppsState, action: Action): AppsState | void {
  switch (action.type) {
    case 'tick':
      s.now = action.now;
      if (s.paused) return;
      for (const app of s.apps) {
        if (app.kind === 'app') {
          tickApp(s, app);
          endLostSessions(s, app);
        } else tickRun(s, app);
      }
      return;
    case 'reset': return seedState(s.now);
    case 'pause': s.paused = action.paused; return;
    case 'empty': s.showEmpty = action.empty; return;
    case 'machine': setMachine(s, action.name, action.online); return;
    case 'simulate-visit': simulateVisit(s, action.page); return;
    case 'task-toggle': {
      const task = s.tasks.find((t) => t.id === action.id);
      if (task) task.done = !task.done;
      return;
    }
    case 'task-add': s.tasks.push({ id: nextId(s, 't'), title: action.title, who: action.who, done: false }); return;
    default: return applyToApp(s, action);
  }
}

type AppAction = Extract<Action, { appId: string }>;

function applyToApp(s: AppsState, action: AppAction) {
  const app = s.apps.find((a) => a.id === action.appId);
  if (!app) return;
  switch (action.type) {
    case 'force-status': if (app.kind === 'app') forceStatus(s, app, action.status); return;
    case 'fail-next-start': app.failNextStart = action.fail; return;
    case 'start':
      if (canStart(app)) startVersion(s, app, action.version ?? newestVersion(app));
      return;
    case 'stop':
      if (!canStop(app)) return;
      app.afterStop = undefined;
      beginStop(s, app);
      return;
    case 'restart': {
      const start = { version: action.version ?? newestVersion(app) };
      if (canStop(app)) {
        app.afterStop = { start, restore: action.restore };
        beginStop(s, app);
      } else if (canStart(app)) {
        if (action.restore) restoreSnapshot(app, action.restore.volume, action.restore.snapshotId);
        startVersion(s, app, start.version);
      }
      return;
    }
    case 'restart-process':
      if (app.status !== 'running' && app.status !== 'failed') return;
      app.status = 'starting';
      setProcess(s, app, action.process, 'waiting');
      log(app, action.process, 'restarting');
      return;
    case 'check-updates':
      if (!app.unpublished) return;
      app.versions.unshift({ ...app.unpublished, publishedAt: s.now });
      app.unpublished = undefined;
      return;
    case 'publish-rule': app.publish = action.rule; return;
    case 'dev-start':
      app.dev = { ...action.dev, dirty: action.dev.source === 'working-tree', status: 'starting', since: s.now };
      return;
    case 'dev-stop':
      if (app.dev) Object.assign(app.dev, { status: 'stopping', since: s.now });
      return;
    case 'snapshot':
      if (dataIsIdle(app)) takeSnapshot(s, app, 'Taken by you');
      else if (app.status === 'running') {
        app.afterStop = { snapshot: { reason: 'Taken by you' }, start: { version: app.runningVersion ?? newestVersion(app) } };
        beginStop(s, app);
      }
      return;
    case 'restore': if (dataIsIdle(app)) restoreSnapshot(app, action.volume, action.snapshotId); return;
    case 'delete-data': {
      const volume = app.volumes.find((v) => v.name === action.volume);
      if (volume && dataIsIdle(app)) {
        Object.assign(volume, { sizeMb: 0, snapshots: [] });
        app.dataVersion = null;
      }
      return;
    }
    case 'share-mode':
      if (app.kind === 'script' || app.share.mode === action.mode) return;
      app.share.mode = action.mode;
      note(s, app, 'You', { private: 'made the app private', users: 'limited access to specific people', link: 'turned on link sharing', public: 'made the app public' }[action.mode]);
      endLostSessions(s, app);
      return;
    case 'grant': {
      const email = action.email.trim().toLowerCase();
      if (app.kind === 'script' || !isEmail(email) || app.share.grants.some((g) => g.email === email)) return;
      const person = DIRECTORY.find((d) => d.email === email);
      app.share.grants.push({ id: nextId(s, 'g'), label: person?.name ?? email, email, userId: person?.id, addedAt: s.now });
      note(s, app, 'You', person ? `gave ${person.name} access` : `invited ${email}`);
      if (app.share.mode === 'private') app.share.mode = 'users';
      return;
    }
    case 'ungrant': {
      const grant = app.share.grants.find((g) => g.id === action.grantId);
      if (!grant) return;
      app.share.grants = app.share.grants.filter((g) => g !== grant);
      note(s, app, 'You', `removed ${grant.label}`);
      endLostSessions(s, app);
      return;
    }
    case 'link-create': {
      if (app.kind === 'script') return;
      const id = nextId(s, 'l');
      app.share.links.unshift({
        id, token: `k${(s.seq * 2654435761 % 4294967296).toString(36)}${s.seq}`, createdAt: s.now,
        expiresAt: action.lifetimeMs === null ? null : s.now + action.lifetimeMs,
      });
      note(s, app, 'You', 'created a secret link');
      return;
    }
    case 'link-expire':
    case 'link-revoke': {
      const link = app.share.links.find((l) => l.id === action.linkId);
      if (!link) return;
      if (action.type === 'link-expire') link.expiresAt = s.now;
      else {
        link.revokedAt = s.now;
        note(s, app, 'You', 'revoked a secret link');
      }
      endLostSessions(s, app);
      return;
    }
    case 'session-open': {
      if (action.viewer === 'owner') return;
      const last = latestSession(app, action.viewer);
      if (last && !last.ended && last.linkToken === action.linkToken) return;
      if (last && !last.ended) last.ended = 'closed';
      const grant = app.share.grants.find((g) => g.userId === action.viewer);
      const label = DIRECTORY.find((d) => d.id === action.viewer)?.name ?? 'Anonymous visitor';
      if (grant) grant.lastOpenedAt = s.now;
      app.sessions.push({ id: nextId(s, 's'), viewer: action.viewer, label, linkToken: action.linkToken, openedAt: s.now });
      note(s, app, label, action.linkToken ? 'opened the app with a link' : 'opened the app');
      return;
    }
    case 'session-close': {
      // Also clears "ended by the owner", so the visitor can open it again if still allowed.
      const last = latestSession(app, action.viewer);
      if (last && last.ended !== 'revoked') last.ended = 'closed';
      return;
    }
    case 'session-end': {
      const session = app.sessions.find((x) => x.id === action.sessionId);
      if (!session || session.ended) return;
      session.ended = 'owner';
      note(s, app, 'You', `ended a session (${session.label})`);
      return;
    }
    case 'remove': if (isIdle(app)) s.apps = s.apps.filter((a) => a !== app); return;
    case 'bind':
      if (!isIdle(app)) return;
      // A volume is pinned to its machine, so its process cannot move.
      for (const p of app.processes) {
        if (p.role === action.role && !app.volumes.some((v) => v.writer === p.name)) p.machine = action.machine;
      }
      return;
    case 'secret-set': {
      const secret = app.secrets.find((x) => x.name === action.name);
      if (secret) secret.set = true;
      return;
    }
    case 'run': {
      if (app.kind !== 'script' || activeRun(app) || !isOnline(s, app.processes[0].machine)) return;
      if (Object.keys(validateInputs(app.inputs, action.values)).length > 0) return;
      const inputs = forHistory(app.inputs, action.values);
      app.runs.unshift({
        id: nextId(s, 'r'), number: (app.runs[0]?.number ?? 0) + 1, version: newestVersion(app), startedAt: s.now,
        status: 'running', inputs, output: [], results: [],
        pending: { ...planPhotoRun(inputs), nextAt: s.now + RUN_LINE_MS },
      });
      return;
    }
    case 'run-stop': {
      const run = activeRun(app);
      if (!run) return;
      run.output.push('stopped by you');
      finishRun(s, run, 'stopped', 143);
      return;
    }
    case 'preset-save': {
      const values = forPreset(app.inputs, action.values);
      const existing = app.presets.find((p) => p.name === action.name);
      if (existing) existing.values = values;
      else app.presets.push({ id: nextId(s, 'p'), name: action.name, values });
      return;
    }
    case 'preset-delete': app.presets = app.presets.filter((p) => p.id !== action.presetId); return;
  }
}

export function reduce(state: AppsState, action: Action): AppsState {
  return createNextState(state, (draft) => apply(draft as AppsState, action) as void);
}
