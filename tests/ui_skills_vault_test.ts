// Skills and the vault (docs/plans/skills-catalog-and-usage.md §1.4, §3.2, ticket T8):
// writes seal title, description, body and files in the browser before they reach the
// wire; a locked vault refuses the save before any request; reads decrypt with the
// keyring and stay masked without it. Exercises the REAL injected endpoints and asserts
// on the captured wire payload (see tests/helpers/vaultEndpointHarness.ts).
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_skills_vault_test.ts

import { REPO_ROOT, installFetchCapture, lockVaultFully, makeVaultStore, unlockVault } from './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';

const KEY_HEX = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

const { skillsApi } = await import(`${REPO_ROOT}/src/ui/api/endpoints/skills.ts`);
const { decryptVaultText, isVaultArmored, encryptVaultText } = await import(`${REPO_ROOT}/src/ui/utils/vaultCrypto.ts`);
const vaultSkills = await import(`${REPO_ROOT}/src/ui/utils/vaultSkills.ts`);

const PLAIN = {
  slug: 'pdf-tools',
  source: 'user' as const,
  title: 'PDF tools',
  description: 'Use when a task involves PDFs',
  body: '# PDF tools\n\nRun the script.\n',
  files: [{ path: 'scripts/extract.sh', content: '#!/bin/sh\npdftotext "$1"\n' }],
};

test('create seals every text field on the wire; the slug and install stay plaintext', async () => {
  const store = await makeVaultStore();
  const capture = installFetchCapture();
  const key = await unlockVault(store, KEY_HEX);
  capture.setNextResponse({ data: { slug: 'pdf-tools', source: 'user', status: 'active', revision: 1, current_revision: 1, installs: [] } });

  const result = await store.dispatch(skillsApi.endpoints.createSkill.initiate({
    ...PLAIN,
    install: { slug: 'pdf-tools', scope_kind: 'global', scope_id: '', enabled: true, pinned_revision: 0 },
  }));
  assert.equal(result.error, undefined, JSON.stringify(result.error));

  const req = capture.find((r) => r.method === 'POST' && r.url.endsWith('/api/v1/skills'));
  assert.equal(req.body.slug, 'pdf-tools');
  assert.equal(req.body.source, 'user');
  assert.deepEqual(req.body.install, { slug: 'pdf-tools', scope_kind: 'global', scope_id: '', enabled: true, pinned_revision: 0 });
  for (const field of ['title', 'description', 'body', 'files']) {
    assert.ok(isVaultArmored(req.body[field]), `${field} must be sealed on the wire`);
  }
  const wire = JSON.stringify(req.body);
  for (const secret of ['PDF tools', 'pdftotext', 'scripts/extract.sh', 'Use when a task']) {
    assert.ok(!wire.includes(secret), `plaintext "${secret}" leaked onto the wire`);
  }
  assert.equal(await decryptVaultText(req.body.title, key), 'PDF tools');
  assert.equal(await decryptVaultText(req.body.body, key), PLAIN.body);
  assert.deepEqual(JSON.parse(await decryptVaultText(req.body.files, key)), PLAIN.files);
  await lockVaultFully(store);
});

test('edit seals, names the base revision, and a skill without files sends an empty files field', async () => {
  const store = await makeVaultStore();
  const capture = installFetchCapture();
  await unlockVault(store, KEY_HEX);
  capture.setNextResponse({ data: { slug: 'pdf-tools', revision: 4, current_revision: 4 } });
  const result = await store.dispatch(skillsApi.endpoints.updateSkill.initiate({
    slug: 'pdf-tools', expectedRevision: 3, title: '', description: 'd', body: 'b', files: [],
  }));
  assert.equal(result.error, undefined, JSON.stringify(result.error));
  const req = capture.find((r) => r.method === 'PATCH' && r.url.endsWith('/api/v1/skills/pdf-tools'));
  assert.equal(req.body.expected_revision, 3);
  assert.equal(req.body.title, '');
  assert.equal(req.body.files, '');
  assert.ok(isVaultArmored(req.body.description));
  assert.ok(isVaultArmored(req.body.body));
  assert.equal('slug' in req.body, false, 'PATCH must not send the slug');
  await lockVaultFully(store);
});

test('a locked vault refuses the save with a clear message and sends nothing', async () => {
  const store = await makeVaultStore();
  const capture = installFetchCapture();
  await lockVaultFully(store);
  const result = await store.dispatch(skillsApi.endpoints.createSkill.initiate(PLAIN));
  assert.ok(result.error, 'expected a refusal');
  assert.equal(result.error.error, vaultSkills.SKILL_VAULT_LOCKED_MESSAGE);
  assert.match(vaultSkills.SKILL_VAULT_LOCKED_MESSAGE, /Unlock the vault/);
  assert.equal(capture.requests.length, 0, 'no request may leave the browser while locked');
});

test('already-sealed text passes through; malformed ciphertext is refused', async () => {
  const store = await makeVaultStore();
  const key = await unlockVault(store, KEY_HEX);
  const sealed = await encryptVaultText('kept', key);
  const out = await vaultSkills.sealSkillText({ title: sealed, description: '', body: '', files: '' }, false);
  assert.equal(out.title, sealed, 'a canonical envelope needs no key');
  await assert.rejects(vaultSkills.sealSkillText({ title: `${sealed} `, body: '' }, true), /malformed/);
  await assert.rejects(vaultSkills.sealSkillText({ body: 'vault:v2:not-a-real-envelope' }, true), /malformed/);
  await lockVaultFully(store);
});

test('read: decrypts with the keyring, stays sealed without it; files parse only once decrypted', async () => {
  const store = await makeVaultStore();
  const key = await unlockVault(store, KEY_HEX);
  const record = {
    slug: 'pdf-tools',
    title: await encryptVaultText('PDF tools', key),
    description: await encryptVaultText('desc', key),
    body: await encryptVaultText('# Body', key),
    files: await encryptVaultText(JSON.stringify(PLAIN.files), key),
  };
  const plain = await vaultSkills.decryptSkillRecord(record, key);
  assert.equal(plain.title, 'PDF tools');
  assert.equal(plain.body, '# Body');
  assert.deepEqual(vaultSkills.parseSkillFiles(plain.files), PLAIN.files);

  await lockVaultFully(store);
  const still = await vaultSkills.decryptSkillRecord(record, null);
  assert.equal(still.title, record.title, 'no key: the record is returned sealed');
  assert.equal(vaultSkills.parseSkillFiles(record.files), null, 'sealed files read as locked, not as "no files"');
  assert.deepEqual(vaultSkills.parseSkillFiles(''), []);
  assert.deepEqual(vaultSkills.parseSkillFiles('not json'), []);
  assert.equal(vaultSkills.serializeSkillFiles([]), '');
});
