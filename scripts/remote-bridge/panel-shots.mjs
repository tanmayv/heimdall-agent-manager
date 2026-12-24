// panel-shots.mjs: screenshots of Settings > Cloud bridge in the states the C6.2 ceremony
// run went through (.run/ceremony-states.json, written by ceremony-e2e.mjs), and of the
// Cloudflare exposure copy.
//
//   node scripts/remote-bridge/panel-shots.mjs [--out docs/evidence/c6.2-cloud-bridge]
//
// It builds a one-page bundle of the real RemoteBridgePanelView with Vite (the app's
// Tailwind/PostCSS pipeline and @ui alias) and VITE_REMOTE_WORKER_ORIGIN set to the
// run's Worker origin, checks that the origin was inlined by the build, serves the
// page on loopback and captures each state with headless Chrome (CHROME, default the
// macOS Google Chrome). Statuses are the hub's answers recorded during the run; the
// view's local state (the step, the confirmation, the draft, the failure copy) is set
// to what the run saw. Everything temporary is under .run (gitignored).
import fs from 'node:fs';
import path from 'node:path';
import http from 'node:http';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(here, '../..');
const run = path.join(here, '.run');
const outArg = process.argv.indexOf('--out');
const out = path.resolve(root, outArg > 0 ? process.argv[outArg + 1] : 'docs/evidence/c6.2-cloud-bridge');
const chrome = process.env.CHROME || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome';
const recorded = JSON.parse(fs.readFileSync(path.join(run, 'ceremony-states.json'), 'utf8'));

const byName = Object.fromEntries(recorded.states.map((s) => [s.name, s]));
const statusOf = (name) => byName[name]?.status;
const off = statusOf('off');
// name -> [file, view props]. Steps, failures and statuses are the run's own.
const shots = [
  ['01-off-enable', { status: off }],
  ['02-enrolling-ticket', { status: off, ceremony: { step: 'ticket', progress: '' } }],
  ['03-enrolling-starting', { status: off, ceremony: { step: 'starting', progress: '' } }],
  ['04-enrolling-waiting-for-approval', { status: off, ceremony: { step: 'approving', progress: '' } }],
  ['05-on-sleeping', { status: statusOf('sleeping'), notice: 'Your cloud bridge is on.' }],
  ['06-credential-form-empty', { status: statusOf('credential-empty') }],
  ['07-credential-saved', { status: statusOf('credential-saved') }],
  ['08-disable-confirm', { status: statusOf('disable-confirm'), confirmDisable: true }],
  ['09-off-after-disable', { status: statusOf('off-after-disable'), notice: 'Your cloud bridge is off. Its container, access and Claude sign-in are deleted.' }],
  ['10-failure-busy-409', { status: off, failure: 'busy' }],
  ['11-failure-expired-401', { status: off, failure: 'expired' }],
  ['12-failure-bad-request-400', { status: off, failure: 'bad_request' }],
  ['13-failure-service-500', { status: off, failure: 'service_failed' }],
  ['14-failure-unreachable-cors', { status: off, failure: 'unreachable' }],
];
for (const [name, p] of shots) if (!p.status) throw new Error(`${name}: no recorded status (run local-run.sh ceremony first)`);
for (const k of ['busy', 'expired', 'bad_request', 'service_failed', 'unreachable']) {
  if (!byName[`failure-${k}`]) throw new Error(`the run did not reach failure ${k}`);
}

const page = path.join(run, 'shots');
fs.mkdirSync(page, { recursive: true });
fs.writeFileSync(path.join(page, 'index.html'), `<!doctype html><html lang="en"><head><meta charset="UTF-8" /><meta name="robots" content="noindex" /><link rel="icon" href="data:," /><title>Cloud bridge panel</title></head><body><div id="root"></div><script type="module" src="./entry.tsx"></script></body></html>\n`);
fs.writeFileSync(path.join(page, 'entry.tsx'), `
import { createRoot } from 'react-dom/client';
import { RemoteBridgePanelView } from '../../../../src/ui/components/settings/RemoteBridgePanel';
import { REMOTE_WORKER_ORIGIN } from '../../../../src/ui/utils/remoteWorkerOrigin';
import { CEREMONY_FAILURE_COPY } from '../../../../src/ui/utils/remoteBridgeCeremony';
import { applyThemeToDocument } from '../../../../src/ui/store/themeSlice';
import '../../../../src/ui/styles.css';
declare const __SHOTS__: Record<string, any>;
applyThemeToDocument('default-dark');
const p = __SHOTS__[location.hash.slice(1)] ?? Object.values(__SHOTS__)[0];
const noop = () => {};
const failure = p.failure ? { tone: p.failure === 'busy' ? 'warning' : 'danger', ...(CEREMONY_FAILURE_COPY as any)[p.failure] } : null;
createRoot(document.getElementById('root')!).render(
  <main className="min-h-screen bg-surface p-8 text-primary"><div className="mx-auto max-w-2xl">
    <RemoteBridgePanelView workerOrigin={REMOTE_WORKER_ORIGIN} status={p.status} loadError="" ceremony={p.ceremony ?? null}
      failure={failure} confirmDisable={Boolean(p.confirmDisable)} busy="" notice={p.notice ?? ''}
      draft={{ kind: 'api_key', value: '', error: '', replacing: false }}
      onEnable={noop} onCancel={noop} onAskDisable={noop} onDisable={noop} onDismissFailure={noop} onDraft={noop} onSaveCredential={noop} onRemoveCredential={noop} />
  </div></main>);
`);

// The build: VITE_REMOTE_WORKER_ORIGIN is a build-time value, as in a release build.
process.env.VITE_REMOTE_WORKER_ORIGIN = recorded.workerOrigin;
const { build } = await import('vite');
const react = (await import('@vitejs/plugin-react')).default;
const dist = path.join(run, 'shots-dist');
await build({
  root, base: './', configFile: false, logLevel: 'warn', publicDir: false,
  plugins: [react()],
  define: { __SHOTS__: JSON.stringify(Object.fromEntries(shots)) },
  resolve: { alias: [{ find: '@ui', replacement: path.join(root, 'src/ui/components/ui') }] },
  build: { outDir: dist, emptyOutDir: true, rollupOptions: { input: path.join(page, 'index.html') } },
});
const bundle = fs.readdirSync(path.join(dist, 'assets')).filter((f) => f.endsWith('.js')).map((f) => fs.readFileSync(path.join(dist, 'assets', f), 'utf8')).join('\n');
if (!bundle.includes(recorded.workerOrigin)) throw new Error('the Worker origin was not inlined by the build');
console.log(`built: VITE_REMOTE_WORKER_ORIGIN=${recorded.workerOrigin} inlined in the bundle`);

const html = fs.readdirSync(dist, { recursive: true }).find((f) => String(f).endsWith('index.html'));
const types = { '.html': 'text/html', '.js': 'text/javascript', '.css': 'text/css', '.woff2': 'font/woff2', '.svg': 'image/svg+xml', '.png': 'image/png' };
const server = http.createServer((req, res) => {
  const file = path.join(dist, decodeURIComponent(new URL(req.url, 'http://x').pathname));
  if (!file.startsWith(dist) || !fs.existsSync(file) || fs.statSync(file).isDirectory()) { res.writeHead(404); res.end(); return; }
  res.writeHead(200, { 'content-type': types[path.extname(file)] || 'application/octet-stream' });
  fs.createReadStream(file).pipe(res);
});
await new Promise((r) => server.listen(0, '127.0.0.1', r));
const base = `http://127.0.0.1:${server.address().port}/${String(html).replace(/\\/g, '/')}`;
fs.mkdirSync(out, { recursive: true });
const exec = promisify(execFile);
try {
  for (const [name] of shots) {
    const file = path.join(out, `${name}.png`);
    await exec(chrome, ['--headless=new', '--disable-gpu', '--hide-scrollbars', '--force-device-scale-factor=1', '--window-size=900,1250',
      '--virtual-time-budget=4000', `--screenshot=${file}`, `${base}#${name}`], { timeout: 60_000 });
    console.log(path.relative(root, file));
  }
} finally {
  server.close();
}
