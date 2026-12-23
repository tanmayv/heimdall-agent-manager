// Skill import in the browser (docs/plans/skills-catalog-and-usage.md §6.4, ticket T8):
// SKILL.md frontmatter parsing, folder and .zip imports, and the §2.5 limits.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_skills_import_test.ts

import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';

import { zip } from './helpers/zipFixture.ts';
import {
  SkillImportError,
  importSkillEntries,
  importSkillFromFiles,
  importSkillMarkdown,
  parseSkillFrontmatter,
  readSkillZip,
} from '../src/ui/components/skills/skillImport.ts';

const enc = (s: string) => new TextEncoder().encode(s);

const SKILL_MD = [
  '---',
  'name: pdf-tools',
  'description: "Use when a task involves reading: PDFs"',
  'license: MIT',
  '---',
  '',
  '# PDF tools',
  '',
  'Run `scripts/extract.sh <file>`.',
  '',
].join('\n');

test('frontmatter name and description fill the fields and are stripped from the body', () => {
  const skill = importSkillMarkdown(SKILL_MD);
  assert.equal(skill.slug, 'pdf-tools');
  assert.equal(skill.description, 'Use when a task involves reading: PDFs');
  assert.equal(skill.body, '# PDF tools\n\nRun `scripts/extract.sh <file>`.\n');
  assert.ok(!skill.body.includes('name:'));
  assert.deepEqual(skill.files, []);
  assert.deepEqual(skill.warnings, []);
});

test('frontmatter: CRLF, BOM, folded and literal blocks, single quotes, title', () => {
  const text = "﻿---\r\nname: Report Writer\r\ntitle: 'Writer''s aid'\r\ndescription: >\r\n  Use when drafting\r\n  long reports.\r\nnotes: |\r\n  line one\r\n  line two\r\n---\r\nBody\r\n";
  const parsed = parseSkillFrontmatter(text);
  assert.equal(parsed.hasFrontmatter, true);
  assert.equal(parsed.data.description, 'Use when drafting long reports.');
  assert.equal(parsed.data.notes, 'line one\nline two');
  assert.equal(parsed.data.title, "Writer's aid");
  assert.equal(parsed.body, 'Body\n');
  const skill = importSkillMarkdown(text);
  assert.equal(skill.slug, 'report-writer');
  assert.equal(skill.title, "Writer's aid");
  assert.match(skill.warnings.join(' '), /changed to “report-writer”/);
});

test('a file without frontmatter is all body, and asks for a name', () => {
  const skill = importSkillMarkdown('# Just a body\n');
  assert.equal(skill.slug, '');
  assert.equal(skill.body, '# Just a body\n');
  assert.equal(skill.warnings.length, 2);
  // An unclosed fence is not frontmatter.
  assert.equal(parseSkillFrontmatter('---\nname: x\nno close').hasFrontmatter, false);
  // A folder name is the fallback name.
  assert.equal(importSkillMarkdown('body', 'My Folder').slug, 'my-folder');
});

test('a folder import: shallowest SKILL.md is the root, other text files become extra files', () => {
  const skill = importSkillEntries([
    { path: 'pdf-tools/SKILL.md', bytes: enc(SKILL_MD) },
    { path: 'pdf-tools/scripts/extract.sh', bytes: enc('#!/bin/sh\npdftotext "$1"\n') },
    { path: 'pdf-tools/reference/README.md', bytes: enc('# Ref') },
    { path: 'pdf-tools/examples/SKILL.md', bytes: enc('nested skill file kept as a file') },
    { path: 'pdf-tools/.DS_Store', bytes: new Uint8Array([0, 1, 2]) },
    { path: '__MACOSX/pdf-tools/._SKILL.md', bytes: new Uint8Array([0, 1]) },
  ]);
  assert.equal(skill.slug, 'pdf-tools');
  assert.deepEqual(skill.files.map((f) => f.path), ['examples/SKILL.md', 'reference/README.md', 'scripts/extract.sh']);
  assert.equal(skill.files.find((f) => f.path === 'scripts/extract.sh')?.content, '#!/bin/sh\npdftotext "$1"\n');
});

test('a folder import refuses binary files, a missing SKILL.md and broken limits', () => {
  assert.throws(() => importSkillEntries([{ path: 'x/readme.md', bytes: enc('hi') }]), SkillImportError);
  assert.throws(
    () => importSkillEntries([{ path: 's/SKILL.md', bytes: enc(SKILL_MD) }, { path: 's/logo.png', bytes: new Uint8Array([0x89, 0x50, 0xff, 0xfe]) }]),
    /must be text.*logo\.png/,
  );
  const many = Array.from({ length: 17 }, (_, i) => ({ path: `s/f${i}.txt`, bytes: enc('x') }));
  assert.throws(() => importSkillEntries([{ path: 's/SKILL.md', bytes: enc(SKILL_MD) }, ...many]), /at most 16/);
  assert.throws(() => importSkillEntries([{ path: 's/SKILL.md', bytes: enc('x'.repeat(256 * 1024 + 1)) }]), /256 KiB/);
  // Files outside the skill root are skipped with a note, not imported.
  const skill = importSkillEntries([{ path: 'root/s/SKILL.md', bytes: enc(SKILL_MD) }, { path: 'root/other.txt', bytes: enc('x') }]);
  assert.deepEqual(skill.files, []);
  assert.match(skill.warnings.join(' '), /Skipped 1 file outside/);
});

test('a .zip import reads stored and deflated members and checks them', async () => {
  const archive = zip([
    { name: 'SKILL.md', data: SKILL_MD, method: 8 },
    { name: 'scripts/', data: '' },
    { name: 'scripts/extract.sh', data: '#!/bin/sh\n', method: 0 },
    { name: 'docs/notes.md', data: 'n'.repeat(4000), method: 8 },
  ]);
  const entries = await readSkillZip(archive);
  assert.deepEqual(entries.map((e) => e.path), ['SKILL.md', 'scripts/extract.sh', 'docs/notes.md']);
  const skill = importSkillEntries(entries, 'pdf-tools.zip');
  assert.equal(skill.slug, 'pdf-tools');
  assert.equal(skill.description, 'Use when a task involves reading: PDFs');
  assert.deepEqual(skill.files.map((f) => f.path), ['docs/notes.md', 'scripts/extract.sh']);
  assert.equal(skill.files[0].content.length, 4000);

  // Without a frontmatter name, the archive name is the fallback.
  const unnamed = importSkillEntries(await readSkillZip(zip([{ name: 'SKILL.md', data: '# body' }])), 'My Skill.zip');
  assert.equal(unnamed.slug, 'my-skill');
});

test('a hostile or broken .zip is refused', async () => {
  await assert.rejects(readSkillZip(enc('not a zip at all, just some bytes padding')), /not a ZIP/);
  await assert.rejects(readSkillZip(zip([{ name: 'SKILL.md', data: 'x', crc: 1 }])), /checksum/);
  await assert.rejects(readSkillZip(zip([{ name: 'SKILL.md', data: 'x', flags: 0x0801 }])), /encrypted/);
  await assert.rejects(readSkillZip(zip([{ name: 'SKILL.md', data: 'x', method: 12 }])), /compression method/);
  await assert.rejects(readSkillZip(zip([{ name: 'SKILL.md', data: 'x'.repeat(100), method: 8, declared: 10 }])), /expands beyond|checksum/);
  await assert.rejects(readSkillZip(zip([{ name: 'big.txt', data: 'x'.repeat(3 * 1024 * 1024), method: 8 }])), /size limits/);
  // A traversal path inside the archive fails the extra-file path rule.
  const entries = await readSkillZip(zip([{ name: 's/SKILL.md', data: SKILL_MD }, { name: 's/../../etc/x', data: 'x' }]));
  assert.throws(() => importSkillEntries(entries), /Paths cannot contain/);
});

test('browser File inputs: one SKILL.md, a .zip, or a folder', async () => {
  const single = await importSkillFromFiles([new File([SKILL_MD], 'SKILL.md')]);
  assert.equal(single.slug, 'pdf-tools');

  const fromZip = await importSkillFromFiles([new File([zip([{ name: 'SKILL.md', data: SKILL_MD, method: 8 }]) as BlobPart], 'pdf.zip')]);
  assert.equal(fromZip.body, '# PDF tools\n\nRun `scripts/extract.sh <file>`.\n');

  const folderFile = (path: string, text: string) => {
    const file = new File([text], path.split('/').pop()!);
    Object.defineProperty(file, 'webkitRelativePath', { value: path });
    return file;
  };
  const folder = await importSkillFromFiles([folderFile('pdf-tools/SKILL.md', SKILL_MD), folderFile('pdf-tools/scripts/a.sh', 'echo a')]);
  assert.deepEqual(folder.files, [{ path: 'scripts/a.sh', content: 'echo a' }]);

  // A cloned skill folder's .git directory is skipped before the count and size limits.
  const gitObjects = Array.from({ length: 300 }, (_, i) => folderFile(`pdf-tools/.git/objects/${i}`, 'x'.repeat(16 * 1024)));
  const cloned = await importSkillFromFiles([folderFile('pdf-tools/SKILL.md', SKILL_MD), ...gitObjects]);
  assert.deepEqual(cloned.files, []);

  await assert.rejects(importSkillFromFiles([]), /Choose a SKILL\.md/);
});
