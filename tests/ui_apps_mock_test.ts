// Apps & Scripts mock (dev-only): input validation, secrets, access rules and the simulation.
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_apps_mock_test.ts
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { checkAccess, resolveVisit, sharedWith, shareBadge } from '../src/ui/dev/appsMock/access.ts';
import { defaultValues, displayValue, forHistory, forPreset, refill, validateInput, validateInputs } from '../src/ui/components/apps/inputs.ts';
import { PHOTO_INPUTS, SAMPLE_HEIC, SAMPLE_PHOTOS, SAMPLER_INPUTS, seedState } from '../src/ui/dev/appsMock/seed.ts';
import { activeRun, reduce, SIMULATED_TOKEN, updateAvailable, type Action } from '../src/ui/dev/appsMock/store.ts';
import type { AppsState, AppStatus, InputDef } from '../src/ui/dev/appsMock/types.ts';

const T0 = Date.UTC(2026, 11, 1, 9);
const seed = () => seedState(T0);
const app = (s: AppsState, id: string) => s.apps.find((a) => a.id === id)!;
const play = (s: AppsState, ...actions: Action[]) => actions.reduce(reduce, s);

/** Runs the clock until `done`, in small steps. */
function until(s: AppsState, done: (s: AppsState) => boolean, limitMs = 60_000): AppsState {
  for (let now = s.now; now <= s.now + limitMs; now += 250) {
    s = reduce(s, { type: 'tick', now: s.now + 250 });
    if (done(s)) return s;
  }
  assert.fail('condition never became true');
}

test('every input type is covered by the sampler, and each rejects bad values', () => {
  const types = new Set(SAMPLER_INPUTS.map((d) => d.type));
  assert.deepEqual([...types].sort(), ['choice', 'date', 'file', 'longtext', 'multi-choice', 'number', 'secret', 'text', 'toggle']);

  const base = { name: 'x', label: 'X', required: true };
  const bad: Array<[InputDef, any]> = [
    [{ ...base, type: 'text' }, '   '],
    [{ ...base, type: 'text', minLength: 3 }, 'ab'],
    [{ ...base, required: false, type: 'text', pattern: '[a-z]*' }, '   '],
    [{ ...base, required: false, type: 'longtext', maxLength: 2 }, '   '],
    [{ ...base, required: false, type: 'number' }, '  '],
    [{ ...base, type: 'text', pattern: '[a-z]+' }, 'ab/../c'],
    [{ ...base, type: 'longtext', maxLength: 2 }, 'abc'],
    [{ ...base, type: 'number' }, 'abc'],
    [{ ...base, type: 'number', min: 1 }, '0'],
    [{ ...base, type: 'number', max: 5 }, '6'],
    [{ ...base, type: 'number', min: 100, step: 10 }, '105'],
    [{ ...base, type: 'choice', options: ['a'] }, 'b'],
    [{ ...base, type: 'multi-choice', options: ['a'] }, []],
    [{ ...base, type: 'date' }, '2026-02-31'],
    [{ ...base, type: 'date', min: '2026-01-02' }, '2026-01-01'],
    [{ ...base, type: 'file' }, []],
    [{ ...base, type: 'file', accept: ['.png'] }, [{ name: 'a.exe', sizeBytes: 1 }]],
    [{ ...base, type: 'file', maxSizeMb: 1 }, [{ name: 'a.png', sizeBytes: 1024 * 1024 + 1 }]],
    [{ ...base, type: 'file', maxFiles: 1 }, [{ name: 'a', sizeBytes: 1 }, { name: 'b', sizeBytes: 1 }]],
    [{ ...base, type: 'secret' }, ''],
  ];
  for (const [def, value] of bad) assert.ok(validateInput(def, value), `${def.type} must reject ${JSON.stringify(value)}`);

  const good: Array<[InputDef, any]> = [
    [{ ...base, type: 'number', min: 100, step: 10 }, '110'],
    [{ ...base, type: 'number', min: 0, step: 0.1 }, '0.3'],
    [{ ...base, type: 'date' }, '2028-02-29'],
    [{ ...base, type: 'file', accept: ['.png'] }, [{ name: 'A.PNG', sizeBytes: 1 }]],
    [{ ...base, required: false, type: 'number' }, ''],
    [{ ...base, required: false, type: 'text', minLength: 3 }, ''],
    [{ ...base, type: 'toggle' }, false],
  ];
  for (const [def, value] of good) assert.equal(validateInput(def, value), null);
});

test('secrets and preset files never leave the form', () => {
  const values = { ...defaultValues(PHOTO_INPUTS), photos: SAMPLE_PHOTOS, upload_token: 'hunter2' };
  let s = play(seed(), { type: 'run', appId: 'photo-resize', values }, { type: 'preset-save', appId: 'photo-resize', name: 'P', values });
  s = until(s, (x) => !activeRun(app(x, 'photo-resize')));
  assert.ok(!JSON.stringify(s).includes('hunter2'));
  assert.ok(!('upload_token' in forHistory(PHOTO_INPUTS, values)));
  assert.ok(!('photos' in forPreset(PHOTO_INPUTS, values)));
  assert.equal(refill(PHOTO_INPUTS, values).upload_token, '');
  assert.equal(displayValue(PHOTO_INPUTS[5], 'hunter2'), 'Not kept');
});

test('a run is refused until valid, then streams output and succeeds, fails or stops', () => {
  const defaults = defaultValues(PHOTO_INPUTS);
  const refused = play(seed(), { type: 'run', appId: 'photo-resize', values: defaults });
  assert.equal(activeRun(app(refused, 'photo-resize')), undefined);

  const start = (photos: any) => play(seed(), { type: 'run', appId: 'photo-resize', values: { ...defaults, photos } });
  const finished = (s: AppsState) => !activeRun(app(s, 'photo-resize'));
  const ok = app(until(start(SAMPLE_PHOTOS), finished), 'photo-resize').runs[0];
  assert.deepEqual([ok.status, ok.exitCode, ok.results.length], ['succeeded', 0, 3]);
  assert.ok(ok.endedAt! > ok.startedAt);

  assert.deepEqual(validateInputs(PHOTO_INPUTS, { ...defaults, photos: SAMPLE_HEIC }), {});
  const failed = app(until(start(SAMPLE_HEIC), finished), 'photo-resize').runs[0];
  assert.deepEqual([failed.status, failed.exitCode], ['failed', 2]);

  const stopped = app(play(start(SAMPLE_PHOTOS), { type: 'run-stop', appId: 'photo-resize' }), 'photo-resize').runs[0];
  assert.equal(stopped.status, 'stopped');

  // A second run cannot start over the first, and an offline machine cannot run at all.
  const twice = play(start(SAMPLE_PHOTOS), { type: 'run', appId: 'photo-resize', values: { ...defaults, photos: SAMPLE_HEIC } });
  assert.equal(app(twice, 'photo-resize').runs.length, 3);
  const offline = play(seed(), { type: 'machine', name: 'riverwood', online: false }, { type: 'run', appId: 'photo-resize', values: { ...defaults, photos: SAMPLE_PHOTOS } });
  assert.equal(activeRun(app(offline, 'photo-resize')), undefined);
});

test('visitors get the right page', () => {
  const s = seed();
  const at = (x: AppsState, id: string, viewer: any, link?: string) => resolveVisit(app(x, id), viewer, link, x.now);
  assert.equal(at(s, 'recipe-box', 'signed-out'), 'opened');
  assert.equal(at(s, 'team-tasks', 'asha'), 'opened');
  assert.equal(at(s, 'team-tasks', 'ben'), 'no-access');
  assert.equal(at(s, 'team-tasks', 'signed-out'), 'sign-in');
  assert.equal(at(s, 'photo-resize', 'asha'), 'no-access');
  assert.equal(at(s, 'photo-resize', 'owner'), 'no-page');

  // A stranger is told nothing about whether the app runs.
  const stopped = play(s, { type: 'force-status', appId: 'team-tasks', status: 'stopped' });
  assert.equal(at(stopped, 'team-tasks', 'asha'), 'stopped');
  assert.equal(at(stopped, 'team-tasks', 'ben'), 'no-access');

  for (const page of ['link-expired', 'link-revoked'] as const) {
    assert.equal(at(play(s, { type: 'simulate-visit', page }), 'recipe-box', 'signed-out', SIMULATED_TOKEN), page);
  }
});

test('links: create, use, expire, revoke, and turning the mode off', () => {
  let s = play(seed(), { type: 'share-mode', appId: 'recipe-box', mode: 'link' }, { type: 'link-create', appId: 'recipe-box', lifetimeMs: 60_000 });
  const { token, id } = app(s, 'recipe-box').share.links[0];
  const visit = (x: AppsState) => resolveVisit(app(x, 'recipe-box'), 'signed-out', token, x.now);
  assert.equal(visit(s), 'opened');
  assert.equal(checkAccess(app(s, 'recipe-box'), 'signed-out', undefined, s.now).ok, false);
  s = play(s, { type: 'session-open', appId: 'recipe-box', viewer: 'signed-out', linkToken: token });

  const expired = reduce(s, { type: 'tick', now: s.now + 60_000 });
  assert.equal(visit(expired), 'link-expired');
  assert.equal(app(expired, 'recipe-box').sessions.at(-1)!.ended, 'revoked');
  assert.equal(visit(play(s, { type: 'link-revoke', appId: 'recipe-box', linkId: id })), 'link-revoked');
  assert.equal(visit(play(s, { type: 'share-mode', appId: 'recipe-box', mode: 'private' })), 'link-revoked');
});

test('revoking a person ends their open session; invites and Shared with me', () => {
  let s = play(seed(), { type: 'session-open', appId: 'team-tasks', viewer: 'asha' });
  assert.deepEqual(sharedWith(s.apps, 'asha').map((a) => a.id), ['team-tasks']);
  s = play(s, { type: 'ungrant', appId: 'team-tasks', grantId: 'g-seed-1' });
  assert.ok(app(s, 'team-tasks').sessions.every((x) => x.ended === 'revoked'));
  assert.equal(resolveVisit(app(s, 'team-tasks'), 'asha', undefined, s.now), 'no-access');
  assert.deepEqual(sharedWith(s.apps, 'asha'), []);

  s = play(s, { type: 'grant', appId: 'team-tasks', email: ' BEN@example.com ' }, { type: 'grant', appId: 'team-tasks', email: 'new@example.org' }, { type: 'grant', appId: 'team-tasks', email: 'nonsense' });
  assert.deepEqual(app(s, 'team-tasks').share.grants.map((g) => g.userId), ['ben', undefined]);
  assert.equal(shareBadge(app(s, 'team-tasks'), s.now), 'Shared with 2 people');

  // Scripts refuse every kind of sharing.
  s = play(s, { type: 'share-mode', appId: 'photo-resize', mode: 'public' }, { type: 'grant', appId: 'photo-resize', email: 'ben@example.com' }, { type: 'link-create', appId: 'photo-resize', lifetimeMs: null });
  assert.deepEqual(app(s, 'photo-resize').share, { mode: 'private', grants: [], links: [] });
});

test('an owner-ended session can be opened again', () => {
  let s = play(seed(), { type: 'session-end', appId: 'team-tasks', sessionId: 's-seed-3' });
  assert.equal(resolveVisit(app(s, 'team-tasks'), 'asha', undefined, s.now), 'session-ended');
  s = play(s, { type: 'session-close', appId: 'team-tasks', viewer: 'asha' });
  assert.equal(resolveVisit(app(s, 'team-tasks'), 'asha', undefined, s.now), 'opened');
});

test('start follows the needs graph, stop reverses it, and the newest version starts', () => {
  let s = play(seed(), { type: 'stop', appId: 'team-tasks' });
  const order: string[] = [];
  s = until(s, (x) => {
    for (const p of app(x, 'team-tasks').processes) if (p.state === 'stopped' && !order.includes(p.name)) order.push(p.name);
    return app(x, 'team-tasks').status === 'stopped';
  });
  assert.deepEqual(order, ['web', 'api', 'db']);

  const up: string[] = [];
  s = play(s, { type: 'start', appId: 'team-tasks' });
  s = until(s, (x) => {
    for (const p of app(x, 'team-tasks').processes) if (p.state === 'running' && !up.includes(p.name)) up.push(p.name);
    return app(x, 'team-tasks').status === 'running';
  });
  assert.deepEqual(up, ['db', 'api', 'web']);
  assert.equal(app(s, 'team-tasks').runningVersion, 7);
});

test('updating snapshots first; rolling back runs the older version and offers the update again', () => {
  let s = seed();
  assert.equal(updateAvailable(app(s, 'team-tasks')), true);
  s = until(play(s, { type: 'restart', appId: 'team-tasks' }), (x) => app(x, 'team-tasks').status === 'running');
  assert.equal(app(s, 'team-tasks').runningVersion, 7);
  assert.equal(app(s, 'team-tasks').volumes[0].snapshots[0].reason, 'Before upgrade to v7');
  assert.equal(updateAvailable(app(s, 'team-tasks')), false);
  s = until(play(s, { type: 'restart', appId: 'team-tasks', version: 6 }), (x) => app(x, 'team-tasks').status === 'running');
  assert.equal(app(s, 'team-tasks').runningVersion, 6);
  assert.equal(updateAvailable(app(s, 'team-tasks')), true);
});

test('an offline machine degrades the app, holds a stop, and recovers', () => {
  let s = play(seed(), { type: 'machine', name: 'dawnstar', online: false });
  assert.equal(app(s, 'team-tasks').status, 'degraded');
  assert.equal(app(s, 'recipe-box').status, 'running');
  const back = play(s, { type: 'machine', name: 'dawnstar', online: true });
  assert.equal(app(back, 'team-tasks').status, 'running');

  s = play(s, { type: 'stop', appId: 'team-tasks' });
  for (let i = 0; i < 40; i += 1) s = reduce(s, { type: 'tick', now: s.now + 250 });
  assert.equal(app(s, 'team-tasks').status, 'stopping');
  s = until(play(s, { type: 'machine', name: 'dawnstar', online: true }), (x) => app(x, 'team-tasks').status === 'stopped');
});

test('data changes wait until the app is stopped', () => {
  const restore: Action = { type: 'restore', appId: 'team-tasks', volume: 'db', snapshotId: 'snap-1' };
  const running = play(seed(), restore, { type: 'delete-data', appId: 'team-tasks', volume: 'db' });
  assert.equal(app(running, 'team-tasks').volumes[0].sizeMb, 184);
  const stopped = play(seed(), { type: 'force-status', appId: 'team-tasks', status: 'stopped' }, restore);
  assert.equal(app(stopped, 'team-tasks').volumes[0].sizeMb, 152);
});

test('every state can be forced, transitional ones are held, and a start can fail', () => {
  for (const id of ['team-tasks', 'recipe-box']) {
    for (const status of ['stopped', 'starting', 'running', 'degraded', 'failed', 'stopping'] as AppStatus[]) {
      let s = play(seed(), { type: 'force-status', appId: id, status });
      for (let i = 0; i < 40; i += 1) s = reduce(s, { type: 'tick', now: s.now + 250 });
      assert.equal(app(s, id).status, status, `${id} ${status}`);
    }
  }
  let s = play(seed(), { type: 'force-status', appId: 'recipe-box', status: 'stopped' }, { type: 'fail-next-start', appId: 'recipe-box', fail: true }, { type: 'start', appId: 'recipe-box' });
  s = until(s, (x) => app(x, 'recipe-box').status === 'failed');
  s = until(play(s, { type: 'start', appId: 'recipe-box' }), (x) => app(x, 'recipe-box').status === 'running');
});

test('data is snapshotted once per migration, on every path to a start', () => {
  const tasks = (s: AppsState) => app(s, 'team-tasks');
  const settle = (s: AppsState, status: AppStatus) => until(s, (x) => tasks(x).status === status);
  const stopStart = (s: AppsState) => settle(play(settle(play(s, { type: 'stop', appId: 'team-tasks' }), 'stopped'), { type: 'start', appId: 'team-tasks' }), 'running');
  const upgrades = (s: AppsState) => tasks(s).volumes[0].snapshots.filter((x) => x.reason === 'Before upgrade to v7');

  let s = stopStart(seed());
  assert.equal(tasks(s).runningVersion, 7);
  assert.equal(upgrades(s).length, 1);
  assert.equal(upgrades(s)[0].dataVersion, 6);

  // Same version again, and a rollback that keeps the migrated data: nothing new to protect.
  s = stopStart(s);
  s = settle(play(s, { type: 'restart', appId: 'team-tasks', version: 6 }), 'running');
  s = settle(play(s, { type: 'restart', appId: 'team-tasks' }), 'running');
  assert.equal(upgrades(s).length, 1);

  // Restoring the old data means the next start migrates it again.
  s = settle(play(s, { type: 'restart', appId: 'team-tasks', version: 6, restore: { volume: 'db', snapshotId: upgrades(s)[0].id } }), 'running');
  assert.equal(tasks(s).dataVersion, 6);
  s = settle(play(s, { type: 'restart', appId: 'team-tasks' }), 'running');
  assert.equal(upgrades(s).length, 2);

  // The stopped branch of restart is guarded too, and deleted data needs no copy.
  const stopped = play(seed(), { type: 'force-status', appId: 'team-tasks', status: 'stopped' });
  assert.equal(upgrades(play(stopped, { type: 'restart', appId: 'team-tasks' })).length, 1);
  assert.equal(upgrades(play(stopped, { type: 'force-status', appId: 'team-tasks', status: 'running' })).length, 1);
  assert.equal(upgrades(play(stopped, { type: 'delete-data', appId: 'team-tasks', volume: 'db' }, { type: 'start', appId: 'team-tasks' })).length, 0);
});

test('restarting a healthy process in a failed app settles back to failed; the failed one recovers it', () => {
  const failed = play(seed(), { type: 'force-status', appId: 'team-tasks', status: 'failed' });
  for (const process of ['api', 'db']) {
    const s = until(play(failed, { type: 'restart-process', appId: 'team-tasks', process }), (x) => app(x, 'team-tasks').status === 'failed');
    assert.deepEqual(app(s, 'team-tasks').processes.map((p) => p.state), ['failed', 'running', 'running']);
    assert.match(app(s, 'team-tasks').statusNote!, /^web /);
  }
  until(play(failed, { type: 'restart-process', appId: 'team-tasks', process: 'web' }), (x) => app(x, 'team-tasks').status === 'running');
});

test('a script in a run cannot be moved or removed', () => {
  const values = { ...defaultValues(PHOTO_INPUTS), photos: SAMPLE_PHOTOS };
  const blocked: Action[] = [{ type: 'bind', appId: 'photo-resize', role: 'worker', machine: 'dawnstar' }, { type: 'remove', appId: 'photo-resize' }];
  const s = play(seed(), { type: 'run', appId: 'photo-resize', values }, ...blocked);
  assert.equal(app(s, 'photo-resize').processes[0].machine, 'riverwood');
  assert.equal(app(play(s, { type: 'run-stop', appId: 'photo-resize' }, ...blocked), 'photo-resize'), undefined);
});

test('the degraded note names the machines that are offline now', () => {
  const set = (name: string, online: boolean): Action => ({ type: 'machine', name, online });
  const s = play(seed(), set('riverwood', false), set('dawnstar', false));
  assert.match(app(s, 'team-tasks').statusNote!, /^riverwood and dawnstar are offline/);
  assert.match(app(play(s, set('riverwood', true)), 'team-tasks').statusNote!, /^dawnstar is offline/);
});
