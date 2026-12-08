import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { previewFrameUrl } from '../src/ui/components/workbench/PreviewWorkbenchPane.tsx';

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const paneSource = fs.readFileSync(path.join(REPO_ROOT, 'src/ui/components/workbench/PreviewWorkbenchPane.tsx'), 'utf8');

test('preview pane loads the Hub-issued preview_url (isolated origin) with the chosen subpath', () => {
  const base = 'https://hub-preview.example/p/sh_1/';
  assert.equal(previewFrameUrl(base, '/'), base);
  assert.equal(previewFrameUrl(base, ''), base);
  assert.equal(previewFrameUrl(base, '/docs/a?x=1'), 'https://hub-preview.example/p/sh_1/docs/a?x=1');
  assert.equal(previewFrameUrl(base, 'docs'), 'https://hub-preview.example/p/sh_1/docs');
});

test('preview pane never falls back to a same-origin Hub URL', () => {
  // An empty preview_url means the Hub serves no previews: nothing is framed.
  assert.equal(previewFrameUrl('', '/'), '');
  assert.equal(previewFrameUrl(undefined, '/x'), '');
  assert.doesNotMatch(paneSource, /\/api\/v1\/preview\//);
  assert.doesNotMatch(paneSource, /buildPreviewUrl/);
});
