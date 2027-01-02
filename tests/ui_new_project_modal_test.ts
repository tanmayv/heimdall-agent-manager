// The New project form's plain rules: the description it writes, which folder is
// saved per machine, and how a dropped folder is read. The form itself and the
// coordinator it starts are covered in ui_new_conversation_page_test.ts.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_new_project_modal_test.ts

import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { DROPPED_FOLDER_MAX_FILES, folderPerMachine, projectBrief, readDrop } from '../src/ui/components/projects/newProject.ts';

const folder = (bridgeId: string, path: string) => ({ bridgeId, machine: bridgeId === 'a' ? 'studio' : 'mini', path });

test('the description names the work, then each folder with its machine', () => {
  assert.equal(projectBrief('', []), '');
  assert.equal(projectBrief(' Redo onboarding ', []), 'Redo onboarding');
  assert.equal(projectBrief('Redo onboarding', [folder('a', '/srv/app'), folder('b', '/notes')]),
    'Redo onboarding\n\nFolders:\n- /srv/app (on studio)\n- /notes (on mini)');
});

test('the first folder of each machine is the project folder there', () => {
  assert.deepEqual(folderPerMachine([folder('a', '/one'), folder('a', '/two'), folder('b', '/three')]).map(f => f.path), ['/one', '/three']);
});

const fileEntry = (name: string) => ({ name, isDirectory: false, file: (ok: (f: File) => void) => ok(new File(['x'], name)) });
const dirEntry = (name: string, children: any[], page = 2) => ({
  name, isDirectory: true,
  createReader() {
    const left = [...children];
    return { readEntries: (ok: (rows: any[]) => void) => ok(left.splice(0, page)) };
  },
});
const drop = (...entries: any[]) => ({
  files: [],
  items: entries.map(entry => ({ kind: 'file', webkitGetAsEntry: () => entry, getAsFile: () => (entry.isDirectory ? null : new File(['x'], entry.name)) })),
}) as any;

test('a dropped folder is read through, without hidden or vendored entries', async () => {
  const out = await readDrop(drop(fileEntry('brief.md'), dirEntry('docs', [
    fileEntry('a.md'), fileEntry('.env'), dirEntry('.git', [fileEntry('config')]), dirEntry('node_modules', [fileEntry('x.js')]), dirEntry('deep', [fileEntry('b.md')]),
  ])));
  assert.deepEqual(out.files.map(f => f.name), ['brief.md', 'docs/a.md', 'docs/deep/b.md']);
  assert.deepEqual(out.tooBig, []);
});

test('a folder with too many files is refused whole, and the other files stay', async () => {
  const many = Array.from({ length: DROPPED_FOLDER_MAX_FILES + 1 }, (_, i) => fileEntry(`f${i}`));
  const out = await readDrop(drop(dirEntry('repo', many, 100), fileEntry('note.txt')));
  assert.deepEqual(out.files.map(f => f.name), ['note.txt']);
  assert.deepEqual(out.tooBig, ['repo']);
});

test('the form asks for a name, the work and context only', () => {
  const source = fs.readFileSync(new URL('../src/ui/components/projects/NewProjectModal.tsx', import.meta.url), 'utf8');
  const labels = [...source.matchAll(/<FormField label="([^"]+)"/g)].map(m => m[1]);
  assert.deepEqual(labels.filter(label => label !== 'Machine'), ['Name', 'What do you want to work on? (optional)']);
});
