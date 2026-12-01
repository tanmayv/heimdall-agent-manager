/** The three simulated examples. Everything is invented and lives in memory. */
import type { App, AppProcess, AppsState, InputDef, InputValues, PickedFile } from './types.ts';

const MIN = 60_000;
const HOUR = 60 * MIN;
const DAY = 24 * HOUR;

export const APPS_DOMAIN = 'apps.ninjy.example';

function proc(partial: Pick<AppProcess, 'name' | 'run' | 'role' | 'machine'> & Partial<AppProcess>, now: number): AppProcess {
  return { needs: [], exposed: false, state: 'running', since: now - 3 * HOUR, logs: [], ...partial };
}

export const PHOTO_INPUTS: InputDef[] = [
  { name: 'photos', type: 'file', label: 'Photos', help: 'JPG, PNG or HEIC, up to 10 files of 20 MB each.', required: true, accept: ['.jpg', '.jpeg', '.png', '.heic'], maxFiles: 10, maxSizeMb: 20 },
  { name: 'width', type: 'number', label: 'Width', help: 'Height keeps the aspect ratio.', required: true, default: 1200, min: 100, max: 6000, step: 10, unit: 'px' },
  { name: 'format', type: 'choice', label: 'Format', default: 'webp', required: true, options: ['webp', 'jpg', 'png'] },
  { name: 'keep_metadata', type: 'toggle', label: 'Keep metadata', help: 'Camera, date and location stay in the file.', default: false },
  { name: 'prefix', type: 'text', label: 'Name prefix', help: 'Added before each file name.', default: 'web-', maxLength: 24, pattern: '[a-zA-Z0-9_-]*', patternHint: 'Use letters, numbers, dashes and underscores only.' },
  { name: 'upload_token', type: 'secret', label: 'Upload token', help: 'Optional. Uploads results when set. Never kept with the run.' },
];

/** One of each field type, for the field sampler page. */
export const SAMPLER_INPUTS: InputDef[] = [
  { name: 'title', type: 'text', label: 'Report title', required: true, minLength: 3, maxLength: 60, default: 'Weekly summary' },
  { name: 'notes', type: 'longtext', label: 'Notes', help: 'Shown at the top of the report.', maxLength: 400 },
  { name: 'copies', type: 'number', label: 'Copies', default: 1, min: 1, max: 20, step: 1, required: true },
  { name: 'layout', type: 'choice', label: 'Layout', options: ['compact', 'comfortable', 'full page'], required: true },
  { name: 'sections', type: 'multi-choice', label: 'Sections', help: 'At least one.', options: ['Summary', 'Tasks', 'People', 'Costs'], default: ['Summary'], required: true },
  { name: 'draft', type: 'toggle', label: 'Mark as draft', default: true },
  { name: 'from', type: 'date', label: 'From date', required: true, min: '2026-01-01', max: '2026-12-31', default: '2026-11-23' },
  { name: 'logo', type: 'file', label: 'Logo', help: 'One PNG or SVG, up to 2 MB.', accept: ['.png', '.svg'], maxFiles: 1, maxSizeMb: 2 },
  { name: 'api_key', type: 'secret', label: 'API key', required: true, help: 'Cleared after every run.' },
];

export const SAMPLE_PHOTOS: PickedFile[] = [
  { name: 'harbour.jpg', sizeBytes: 4_812_000 },
  { name: 'orchard.png', sizeBytes: 7_340_000 },
  { name: 'market.jpg', sizeBytes: 3_105_000 },
];

/** Passes validation but fails when run: the simulated build has no HEIC decoder. */
export const SAMPLE_HEIC: PickedFile[] = [{ name: 'IMG_0042.heic', sizeBytes: 2_950_000 }];

export function planPhotoRun(values: InputValues): { lines: string[]; exitCode: number; results: PickedFile[] } {
  const files = (values.photos as PickedFile[] | undefined) ?? [];
  const { width, format, prefix } = values as Record<string, string>;
  const lines = [
    `resize: ${files.length} ${files.length === 1 ? 'file' : 'files'}, width ${width}, format ${format}, metadata ${values.keep_metadata ? 'kept' : 'removed'}`,
  ];
  const results: PickedFile[] = [];
  for (const file of files) {
    lines.push(`reading ${file.name}`);
    if (file.name.toLowerCase().endsWith('.heic')) {
      lines.push(`error: ${file.name}: no HEIC decoder in this build`);
      return { lines, exitCode: 2, results };
    }
    const name = `${prefix ?? ''}${file.name.replace(/\.[^.]+$/, '')}.${format}`;
    lines.push(`wrote ${name}`);
    results.push({ name, sizeBytes: Math.round(file.sizeBytes / 9) });
  }
  lines.push(`done: ${results.length} written`);
  return { lines, exitCode: 0, results };
}

export function seedApps(now: number): App[] {
  const okInputs: InputValues = { photos: SAMPLE_PHOTOS.slice(0, 2), width: '1200', format: 'webp', keep_metadata: false, prefix: 'web-' };
  const badInputs: InputValues = { photos: SAMPLE_HEIC, width: '800', format: 'jpg', keep_metadata: true, prefix: '' };
  const ok = planPhotoRun(okInputs);
  const bad = planPhotoRun(badInputs);

  const recipeBox: App = {
    id: 'recipe-box', name: 'Recipe Box', kind: 'app', shape: 'Frontend only',
    description: 'Family recipes as a static site.',
    repo: 'recipe-box', manifestPath: '.ninjy/apps/recipe-box.json', urlLabel: 'recipe-box',
    status: 'running',
    processes: [proc({
      name: 'web', run: 'npm run preview', role: 'web', machine: 'riverwood', exposed: true,
      logs: ['serving dist on 127.0.0.1:41207', 'health check passed', 'GET / 200'],
    }, now)],
    versions: [
      { number: 4, commit: '8c1f0de', ref: 'main', message: 'Add winter soups', publishedAt: now - 2 * DAY },
      { number: 3, commit: '51ab92c', ref: 'main', message: 'Larger photos on phones', publishedAt: now - 9 * DAY },
      { number: 2, commit: 'e07d3b4', ref: 'main', message: 'Search by ingredient', publishedAt: now - 20 * DAY },
    ],
    runningVersion: 4, dataVersion: null,
    publish: { mode: 'branch', ref: 'main' },
    unpublished: { number: 5, commit: 'b9244f1', ref: 'main', message: 'Print view for recipes', publishedAt: now },
    volumes: [],
    share: { mode: 'public', grants: [], links: [] },
    sessions: [
      { id: 's-seed-1', viewer: 'anon-1', label: 'Anonymous visitor', openedAt: now - 14 * MIN },
      { id: 's-seed-2', viewer: 'anon-2', label: 'Anonymous visitor', openedAt: now - 3 * MIN },
    ],
    activity: [
      { id: 'a-seed-1', at: now - 3 * MIN, who: 'Anonymous visitor', what: 'opened the app' },
      { id: 'a-seed-2', at: now - 5 * DAY, who: 'You', what: 'made the app public' },
    ],
    secrets: [], dev: null, inputs: [], runs: [], presets: [], demoFills: [],
  };

  const teamTasks: App = {
    id: 'team-tasks', name: 'Team Tasks', kind: 'app', shape: 'Frontend, backend and database',
    description: 'A shared to-do list with its own database.',
    repo: 'team-tasks', manifestPath: '.ninjy/apps/team-tasks.json', urlLabel: 'team-tasks',
    status: 'running',
    processes: [
      proc({ name: 'web', run: 'npm start', role: 'web', machine: 'riverwood', needs: ['api'], exposed: true, logs: ['listening on 127.0.0.1:42110', 'api resolved to 127.0.0.1:38551', 'health check passed'] }, now),
      proc({ name: 'api', run: './server', role: 'backend', machine: 'dawnstar', needs: ['db'], logs: ['connected to db', 'migrations up to date', 'health check passed'] }, now),
      proc({ name: 'db', run: './run-postgres', role: 'data', machine: 'dawnstar', logs: ['database system is ready to accept connections'] }, now),
    ],
    versions: [
      { number: 7, commit: '3fd81aa', ref: 'tasks-v7', message: 'Due dates', publishedAt: now - 5 * HOUR, migrates: true },
      { number: 6, commit: 'a640c2e', ref: 'tasks-v6', message: 'Faster list loading', publishedAt: now - 6 * DAY },
      { number: 5, commit: '90be7d1', ref: 'tasks-v5', message: 'Assign tasks to people', publishedAt: now - 15 * DAY, migrates: true },
    ],
    runningVersion: 6, dataVersion: 6,
    publish: { mode: 'tag', ref: 'tasks-v*' },
    volumes: [{
      name: 'db', machine: 'dawnstar', writer: 'db', envVar: 'DB_DIR', sizeMb: 184,
      snapshots: [
        { id: 'snap-2', takenAt: now - 6 * DAY, reason: 'Taken by you', sizeMb: 171, dataVersion: 6 },
        { id: 'snap-1', takenAt: now - 15 * DAY, reason: 'Before upgrade to v5', sizeMb: 152, dataVersion: 4 },
      ],
    }],
    share: {
      mode: 'users',
      grants: [{ id: 'g-seed-1', label: 'Asha', email: 'asha@example.com', userId: 'asha', addedAt: now - 10 * DAY, lastOpenedAt: now - 25 * MIN }],
      links: [],
    },
    sessions: [{ id: 's-seed-3', viewer: 'asha', label: 'Asha', openedAt: now - 25 * MIN }],
    activity: [
      { id: 'a-seed-3', at: now - 25 * MIN, who: 'Asha', what: 'opened the app' },
      { id: 'a-seed-4', at: now - 10 * DAY, who: 'You', what: 'gave Asha access' },
    ],
    secrets: [{ name: 'MAIL_KEY', machine: 'dawnstar', set: true }, { name: 'SESSION_KEY', machine: 'dawnstar', set: false }],
    dev: null, inputs: [], runs: [], presets: [], demoFills: [],
  };

  const photoResize: App = {
    id: 'photo-resize', name: 'Photo Resize', kind: 'script', shape: 'Script, runs once and exits',
    description: 'Resizes photos for the web, then exits.',
    repo: 'photo-tools', manifestPath: '.ninjy/apps/photo-resize.json', urlLabel: '',
    status: 'stopped',
    processes: [proc({ name: 'resize', run: './resize', role: 'worker', machine: 'riverwood', state: 'stopped' }, now)],
    versions: [
      { number: 3, commit: 'c5507e2', ref: 'main', message: 'Add webp output', publishedAt: now - 4 * DAY },
      { number: 2, commit: '7712fa0', ref: 'main', message: 'Name prefix option', publishedAt: now - 30 * DAY },
    ],
    runningVersion: null, dataVersion: null,
    publish: { mode: 'branch', ref: 'main' },
    volumes: [],
    share: { mode: 'private', grants: [], links: [] },
    sessions: [], activity: [], secrets: [], dev: null,
    inputs: PHOTO_INPUTS,
    runs: [
      { id: 'r-seed-2', number: 2, version: 3, startedAt: now - 20 * HOUR, endedAt: now - 20 * HOUR + 1_900, status: 'failed', exitCode: bad.exitCode, inputs: badInputs, output: bad.lines, results: bad.results },
      { id: 'r-seed-1', number: 1, version: 3, startedAt: now - 3 * DAY, endedAt: now - 3 * DAY + 4_200, status: 'succeeded', exitCode: 0, inputs: okInputs, output: ok.lines, results: ok.results },
    ],
    presets: [{ id: 'p-seed-1', name: 'Blog images', values: { width: '1600', format: 'webp', keep_metadata: false, prefix: 'blog-' } }],
    demoFills: [
      { label: 'add sample photos', values: { photos: SAMPLE_PHOTOS } },
      { label: 'add a file that fails', values: { photos: SAMPLE_HEIC } },
    ],
  };

  return [recipeBox, teamTasks, photoResize];
}

export function seedState(now: number): AppsState {
  return {
    apps: seedApps(now),
    machines: [{ name: 'riverwood', online: true }, { name: 'dawnstar', online: true }],
    tasks: [
      { id: 't1', title: 'Book the venue', who: 'Asha', done: true },
      { id: 't2', title: 'Send the invitations', who: 'You', done: false },
      { id: 't3', title: 'Order name badges', who: 'Asha', done: false },
    ],
    showEmpty: false,
    paused: false,
    seq: 100,
    now,
  };
}
