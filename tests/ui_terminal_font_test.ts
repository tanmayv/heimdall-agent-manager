// Bundled JetBrainsMono Nerd Font Mono for the xterm panes: the shared family string, the
// font-ready refit helper, and the wiring in both terminal components.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  TERMINAL_FONT_FACE,
  TERMINAL_FONT_FAMILY,
  remeasureTerminalFont,
  whenTerminalFontsReady,
} from '../src/ui/components/shells/terminalFont.ts';

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const read = (rel: string) => fs.readFileSync(path.join(REPO_ROOT, rel), 'utf8');
const flush = () => new Promise((resolve) => setTimeout(resolve, 0));

function fakeFonts(opts: { failLoad?: boolean } = {}) {
  const loads: string[] = [];
  let resolveReady: () => void = () => {};
  const ready = new Promise<void>((resolve) => { resolveReady = resolve; });
  return {
    loads,
    resolveReady: () => resolveReady(),
    fonts: {
      load: (font: string) => {
        loads.push(font);
        return opts.failLoad ? Promise.reject(new Error('network')) : Promise.resolve([]);
      },
      ready,
    } as unknown as Pick<FontFaceSet, 'load' | 'ready'>,
  };
}

test('family puts the bundled Nerd Font first, then JetBrains Mono, ending in monospace', () => {
  assert.equal(TERMINAL_FONT_FACE, 'JetBrainsMono Nerd Font Mono');
  assert.ok(TERMINAL_FONT_FAMILY.startsWith('"JetBrainsMono Nerd Font Mono", "JetBrains Mono", '));
  assert.ok(TERMINAL_FONT_FAMILY.endsWith(', monospace'));
});

test('onReady runs once after the Regular and Bold faces load and document.fonts.ready resolves', async () => {
  const f = fakeFonts();
  let calls = 0;
  whenTerminalFontsReady(() => { calls += 1; }, f.fonts);
  await flush();
  assert.deepEqual(f.loads, ['12px "JetBrainsMono Nerd Font Mono"', 'bold 12px "JetBrainsMono Nerd Font Mono"']);
  assert.equal(calls, 0, 'waits for document.fonts.ready');
  f.resolveReady();
  await flush();
  assert.equal(calls, 1);
});

test('a failed font load still refits (fallback fonts have different metrics too)', async () => {
  const f = fakeFonts({ failLoad: true });
  let calls = 0;
  whenTerminalFontsReady(() => { calls += 1; }, f.fonts);
  f.resolveReady();
  await flush();
  assert.equal(calls, 1);
});

test('cancel before the fonts settle means onReady never touches a disposed terminal', async () => {
  const f = fakeFonts();
  let calls = 0;
  const cancel = whenTerminalFontsReady(() => { calls += 1; }, f.fonts);
  cancel();
  f.resolveReady();
  await flush();
  assert.equal(calls, 0);
});

test('without a FontFaceSet (SSR, old engines) it is a no-op', () => {
  let calls = 0;
  const cancel = whenTerminalFontsReady(() => { calls += 1; }, undefined);
  cancel();
  assert.equal(calls, 0);
});

test('remeasure changes fontFamily so xterm re-measures, and ends on the terminal family', () => {
  const seen: string[] = [];
  let value = TERMINAL_FONT_FAMILY;
  const term = { options: {} as { fontFamily?: string } };
  Object.defineProperty(term.options, 'fontFamily', {
    get: () => value,
    set: (v: string) => { seen.push(v); value = v; },
  });
  remeasureTerminalFont(term);
  assert.deepEqual(seen, ['monospace', TERMINAL_FONT_FAMILY]);
  assert.equal(term.options.fontFamily, TERMINAL_FONT_FAMILY);
});

test('both xterm panes use the shared family and refit on font ready, cancelled on unmount', () => {
  for (const rel of ['src/ui/components/shells/ShellTerminalPane.tsx', 'src/ui/components/chat/AgentPaneComposerPanel.tsx']) {
    const src = read(rel);
    assert.match(src, /fontFamily: TERMINAL_FONT_FAMILY,/, rel);
    assert.doesNotMatch(src, /fontFamily: 'ui-monospace/, rel);
    assert.match(src, /const cancelFontRefit = whenTerminalFontsReady\(\(\) => \{\s*remeasureTerminalFont\(term\);/, rel);
    const cleanup = src.indexOf('cancelFontRefit();');
    assert.ok(cleanup > 0 && cleanup < src.indexOf('term.dispose();', cleanup), `${rel}: cancel before dispose`);
  }
});

test('@font-face declares bundled WOFF2 files with font-display: swap, imported by styles.css', () => {
  assert.match(read('src/ui/styles.css'), /@import '\.\/terminalFonts\.css';/);
  const css = read('src/ui/terminalFonts.css');
  const faces = css.match(/@font-face \{[^}]*\}/g) ?? [];
  assert.equal(faces.length, 3);
  for (const face of faces) {
    assert.match(face, /font-family: 'JetBrainsMono Nerd Font Mono';/);
    assert.match(face, /font-display: swap;/);
    const url = face.match(/url\('\.\/(assets\/fonts\/[^']+\.woff2)'\) format\('woff2'\)/);
    assert.ok(url, face);
    const bytes = fs.readFileSync(path.join(REPO_ROOT, 'src/ui', url[1]));
    assert.equal(bytes.subarray(0, 4).toString('latin1'), 'wOF2', url[1]);
  }
  assert.match(read('src/ui/assets/fonts/OFL.txt'), /SIL Open Font License, Version 1\.1/);
});
