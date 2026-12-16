// Real-Chrome screenshots of the Artifact Viewer's anchored comments (REQ-ART-U3/U4)
// at desktop and 360px widths: the comments drawer (side column / bottom sheet), a new
// comment with the @mention popup, the text-selection popover, and the html-bundle
// picker (host overlay over a script-free iframe). Also asserts each scene settled
// and that nothing scrolls sideways. Uses headless Chrome directly (no Playwright).
//
// RUN: CHROME="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" \
//      ANNOTATION_SCREENSHOT_DIR=$HOME/.cache/heimdall-tests/annotation-shots \
//      node tests/e2e/artifact_annotations_screenshots.mjs
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { mkdir } from 'node:fs/promises';
import { join } from 'node:path';
import { promisify } from 'node:util';
import { createServer } from 'vite';
import { zip } from '../helpers/zipFixture.ts';

const run = promisify(execFile);
const { CHROME, ANNOTATION_SCREENSHOT_DIR: OUT } = process.env;
assert.ok(CHROME && OUT, 'Set CHROME and ANNOTATION_SCREENSHOT_DIR');
await mkdir(OUT, { recursive: true });

const bundle = zip([
  { name: 'heimdall-artifact.json', data: '{"format_version":1,"entrypoint":"index.html"}' },
  { name: 'index.html', data: `<!doctype html><html><head><style>
    body{font-family:system-ui;margin:0;color:#1d1d1f;background:#fafafa}
    header{padding:32px;text-align:center} h1{margin:0 0 8px;font-size:32px}
    .plans{display:flex;flex-wrap:wrap;gap:16px;padding:0 24px 32px;justify-content:center}
    .plan{background:#fff;border:1px solid #ddd;border-radius:12px;padding:20px;width:220px}
    .plan h2{margin:0 0 8px} #cta{display:inline-block;margin-top:12px;padding:10px 16px;background:#1d1d1f;color:#fff;border-radius:8px;text-decoration:none}
  </style></head><body>
    <header><h1>Simple pricing</h1><p>Pick the plan that fits your team.</p><a id="cta" href="#">Start free trial</a></header>
    <section class="plans">
      <div class="plan" id="plan-free"><h2>Free</h2><p>For individuals.</p><strong>$0</strong></div>
      <div class="plan" id="plan-pro" data-plan="pro"><h2>Pro</h2><p>For growing teams.</p><strong>$12 / seat</strong></div>
      <div class="plan" id="plan-team"><h2>Team</h2><p>For organisations.</p><strong>$24 / seat</strong></div>
    </section></body></html>` },
]);

const fixturePath = '/__artifact-annotations';
const server = await createServer({
  cacheDir: join(OUT, 'vite-cache'),
  server: { host: '127.0.0.1', port: 0, hmr: false, open: false },
  plugins: [{
    name: 'artifact-annotations-fixture',
    configureServer(vite) {
      vite.middlewares.use(async (req, res, next) => {
        const path = (req.url || '').split('?')[0];
        if (path === '/__bundle.zip') { res.setHeader('Content-Type', 'application/zip'); return res.end(Buffer.from(bundle)); }
        if (path !== fixturePath) return next();
        const html = await vite.transformIndexHtml(fixturePath,
          '<!doctype html><html lang="en" data-theme="default-dark"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Artifact annotations</title><body class="bg-canvas"><div id="root"></div><script type="module" src="/tests/helpers/artifactAnnotationsBrowser.tsx"></script></body></html>');
        res.setHeader('Content-Type', 'text/html');
        res.end(html);
      });
    },
  }],
});

const SCENES = [
  ['markdown', 'drawer', '0'],
  ['markdown', 'drawer', '1'],
  ['markdown', 'pending', '0'],
  ['markdown', 'selection', '0'],
  ['html', 'picker', '0'],
];
// [label, window size, frame width]: headless Chrome keeps a ~500px minimum window, so
// the phone layout is a 360px frame (the screenshot is cropped to it).
const SIZES = [['desktop', '1440,900', 0], ['phone360', '360,780', 360]];

const chromeArgs = (size, extra) => ['--headless=new', '--disable-gpu', '--hide-scrollbars', '--no-first-run', '--no-default-browser-check',
  `--user-data-dir=${join(OUT, 'chrome-profile')}`, `--window-size=${size}`, '--virtual-time-budget=6000', ...extra];

const results = [];
try {
  await server.listen();
  const address = server.httpServer.address();
  const base = `http://127.0.0.1:${address.port}${fixturePath}`;
  // Warm vite's dependency optimizer so the first measured page does not reload.
  await run(CHROME, chromeArgs('800,600', ['--dump-dom', `${base}?kind=markdown&scene=drawer`]), { maxBuffer: 1 << 26 }).catch(() => {});
  for (const [kind, scene, embedded] of SCENES) {
    for (const [label, size, width] of SIZES) {
      const url = `${base}?kind=${kind}&scene=${scene}&embedded=${embedded}${width ? `&width=${width}` : ''}`;
      const name = `${kind}-${scene}${embedded === '1' ? '-embedded' : ''}-${label}`;
      const { stdout } = await run(CHROME, chromeArgs(size, ['--dump-dom', url]), { maxBuffer: 1 << 26 });
      const ready = /data-scene-ready="1"/.test(stdout);
      const fits = /data-fits="true"/.test(stdout);
      const overflowing = (/data-overflowing="([^"]*)"/.exec(stdout) || [])[1] || '';
      const innerWidth = (/data-inner-width="([^"]*)"/.exec(stdout) || [])[1] || '';
      await run(CHROME, chromeArgs(size, [`--screenshot=${join(OUT, `${name}.png`)}`, url]), { maxBuffer: 1 << 26 });
      results.push({ name, ready, fits, overflowing, innerWidth });
    }
  }
} finally {
  await server.close();
  console.log(JSON.stringify(results, null, 2));
}
const bad = results.filter((r) => !r.ready || !r.fits);
assert.equal(bad.length, 0, `scenes that did not settle or stick out sideways: ${JSON.stringify(bad)}`);
console.log(`OK: ${results.length} scenes settled, none wider than the frame; screenshots in ${OUT}`);
