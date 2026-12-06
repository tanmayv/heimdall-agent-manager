// Optional real Chromium check and screenshots of the Artifact Viewer's inline video
// player (kind `video`, e.g. `ham-ctl browser record stop --artifact`), at phone and
// desktop widths: ready (paused, then playing), loading, vault locked, another vault,
// unavailable (a failed fetch). Needs ffmpeg on PATH to make the 1280x800 test MP4.
// PLAYWRIGHT_MODULE, CHROMIUM and VIDEO_SCREENSHOT_DIR are absolute local paths.
//
// RUN: PLAYWRIGHT_MODULE=.../playwright-core/index.mjs CHROMIUM=.../chrome VIDEO_SCREENSHOT_DIR=/tmp/shots node tests/e2e/video_artifact_browser_check.mjs
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdir, readFile } from 'node:fs/promises';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { createServer } from 'vite';

const { PLAYWRIGHT_MODULE, CHROMIUM, VIDEO_SCREENSHOT_DIR } = process.env;
assert.ok(PLAYWRIGHT_MODULE && CHROMIUM && VIDEO_SCREENSHOT_DIR, 'Set PLAYWRIGHT_MODULE, CHROMIUM and VIDEO_SCREENSHOT_DIR');
const { chromium } = await import(pathToFileURL(PLAYWRIGHT_MODULE).href);
await mkdir(VIDEO_SCREENSHOT_DIR, { recursive: true });
const mp4Path = join(VIDEO_SCREENSHOT_DIR, 'fixture.mp4');
execFileSync('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-y', '-f', 'lavfi', '-i', 'testsrc2=s=1280x800:r=25:d=4',
  '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-movflags', '+faststart', mp4Path]);
const mp4 = await readFile(mp4Path);
const fixturePath = '/__video-artifact';
const server = await createServer({
  cacheDir: join(VIDEO_SCREENSHOT_DIR, 'vite-cache'),
  server: { host: '127.0.0.1', port: 0, hmr: false, open: false },
  plugins: [{
    name: 'video-artifact-browser-fixture',
    configureServer(vite) {
      vite.middlewares.use(async (req, res, next) => {
        const path = (req.url || '').split('?')[0];
        if (path === '/__video-fixture.mp4') {
          res.setHeader('Content-Type', 'video/mp4');
          return res.end(mp4);
        }
        if (path !== fixturePath) return next();
        const html = await vite.transformIndexHtml(fixturePath,
          '<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Video artifact fixture</title><body><div id="root"></div><script type="module" src="/tests/helpers/videoArtifactBrowser.tsx"></script></body></html>');
        res.setHeader('Content-Type', 'text/html');
        res.end(html);
      });
    },
  }],
});
const STATUS_ID = {
  loading: 'artifact-viewer-content-loading',
  locked: 'artifact-viewer-video-status',
  other_vault: 'artifact-viewer-video-status',
  error: 'artifact-viewer-content-error',
};
const STATUS = {
  locked: 'Encrypted video. Unlock the vault to play it.',
  other_vault: 'Encrypted by a previous vault. This video cannot be opened.',
  error: '500',
};
let browser;
try {
  await server.listen();
  const address = server.httpServer.address();
  assert.ok(address && typeof address !== 'string');
  const base = 'http://127.0.0.1:' + address.port + fixturePath;
  browser = await chromium.launch({ executablePath: CHROMIUM, args: ['--autoplay-policy=no-user-gesture-required'] });
  for (const [label, viewport] of [['phone', { width: 390, height: 844 }], ['desktop', { width: 1440, height: 900 }]]) {
    const page = await browser.newPage({ viewport, deviceScaleFactor: label === 'phone' ? 2 : 1 });
    const errors = [];
    page.on('pageerror', (err) => errors.push(String(err)));
    const byId = (id) => page.locator('[data-debug-id="' + id + '"]');
    const fits = () => page.evaluate(() => document.documentElement.scrollWidth <= document.documentElement.clientWidth);
    for (const state of ['ready', 'loading', 'locked', 'other_vault', 'error']) {
      await page.goto(base + '?state=' + state);
      if (state === 'ready') {
        const video = byId('artifact-viewer-video-player');
        await video.waitFor();
        await page.waitForFunction(() => document.querySelector('video')?.readyState >= 2);
        const box = await video.boundingBox();
        const shape = await video.evaluate((v) => ({ w: v.videoWidth, h: v.videoHeight, duration: v.duration, controls: v.controls }));
        assert.equal(shape.w, 1280);
        assert.equal(shape.h, 800);
        assert.ok(Math.abs(shape.duration - 4) < 0.1, 'duration ' + shape.duration);
        assert.ok(shape.controls);
        assert.ok(box && box.x >= 0 && box.x + box.width <= viewport.width + 1 && box.y + box.height <= viewport.height + 1, label + ' video inside the viewport: ' + JSON.stringify(box));
        assert.ok(await fits(), label + ': no horizontal scroll');
        await page.screenshot({ path: join(VIDEO_SCREENSHOT_DIR, label + '-paused.png') });
        await video.evaluate((v) => { v.muted = true; return v.play(); });
        await page.waitForFunction(() => { const v = document.querySelector('video'); return v && !v.paused && v.currentTime > 1.2; });
        await page.screenshot({ path: join(VIDEO_SCREENSHOT_DIR, label + '-playing.png') });
        await video.evaluate((v) => v.pause());
        console.log(label, 'ready', JSON.stringify({ box, ...shape }));
        continue;
      }
      // Loading and a failed fetch use the viewer's shared spinner and error box.
      const id = STATUS_ID[state];
      await byId(id).waitFor();
      if (STATUS[state]) await page.waitForFunction(([sel, want]) => document.querySelector(sel)?.textContent?.includes(want), ['[data-debug-id="' + id + '"]', STATUS[state]]);
      assert.equal(await byId('artifact-viewer-video-player').count(), 0);
      assert.ok(await fits(), label + ' ' + state + ': no horizontal scroll');
      await page.screenshot({ path: join(VIDEO_SCREENSHOT_DIR, label + '-' + state + '.png') });
      console.log(label, state, 'ok');
    }
    assert.deepEqual(errors, []);
    await page.close();
  }
  console.log('video artifact browser check passed');
} finally {
  await browser?.close();
  await server.close();
}
