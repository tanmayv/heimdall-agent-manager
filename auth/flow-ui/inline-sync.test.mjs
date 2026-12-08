/*
 * index.html is the deployed artifact (nix-homelab-config copies only that file), so it
 * inlines the sources below. This fails when one was edited without the other.
 * Run: node --test inline-sync.test.mjs
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

const read = (f) => readFileSync(new URL(f, import.meta.url), 'utf8');
const html = read('./index.html');

// The inlined copy is the module with `export ` dropped (classic <script>, not a module).
for (const file of ['qr.js', 'flow-resume.js', 'flow-sources.js', 'app.js']) {
  test(`index.html inlines ${file} verbatim`, () => {
    const body = read(`./${file}`).replace(/^export /gm, '');
    assert.ok(html.includes(body), `${file} differs from its copy in index.html`);
  });
}

test('inlined modules come before app.js, which uses them', () => {
  const at = (needle) => html.indexOf(needle);
  const app = at("Drives Authentik's flow executor");
  for (const n of ['function qrMatrix(', 'function flowRedirectTarget(', 'function sourceButtons(']) {
    assert.ok(at(n) > 0 && at(n) < app, n);
  }
});
