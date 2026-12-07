import { test } from 'node:test';
import assert from 'node:assert/strict';
import { keyringFromHex } from './helpers/vaultTestKeyring.ts';
import { installFetchCapture, installWindowShim } from './helpers/vaultEndpointHarness.ts';
import { encryptVaultText } from '../src/ui/utils/vaultCrypto.ts';
import { topicHealth } from '../src/ui/components/projects/knowledgeModel.ts';
import { knowledgeKeyTag, listKnowledgeTopics, openKnowledgeTopic, setKnowledgeTopicArchived, writeKnowledgeTopic, type KnowledgeTopic } from '../src/ui/api/endpoints/knowledgeTopics.ts';

const key = await keyringFromHex('0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef');
const topic: KnowledgeTopic = {
  topic_id: '', project_id: 'proj_example', template_id: 'tmpl_worker', revision: 0,
  header: { key: 'private-deployment', title: 'Private deployment?', pinned: true, last_updated: '2026-12-03T00:00:00Z', last_verified: '' },
  sections: [{
    title: 'Rollout', last_updated: '2026-12-04T00:00:00Z',
    claims: [{ text: 'Promote the canary', sources: [{ kind: 'commit', id: 'abcd1234' }] }],
  }],
};

test('Knowledge writes keep routing visible and seal every header and claim field before fetch', async () => {
  installWindowShim();
  const originalFetch = globalThis.fetch;
  const captured = installFetchCapture();
  try {
    await writeKnowledgeTopic({ action: 'create', topic }, key);
    assert.equal(captured.requests.length, 1);
    const req = captured.requests[0];
    const body = typeof req.body === 'string' ? JSON.parse(req.body) : req.body;
    const write = body.write;
    assert.equal(write.project_id, 'proj_example');
    assert.equal(write.template_id, 'tmpl_worker');
    assert.match(write.key_tag, /^[a-f0-9]{64}$/);
    for (const phrase of ['Private deployment', 'private-deployment', 'Promote the canary', 'abcd1234', 'last_verified', 'pinned']) {
      assert.ok(!JSON.stringify(body).includes(phrase));
    }
    const opened = await openKnowledgeTopic({ ...topic, header: write.header, sealed_key: write.sealed_key, sections: write.sections }, key);
    assert.equal(opened.header.title, topic.header.title);
    assert.equal(opened.header.pinned, true);
    assert.equal(opened.header.last_updated, topic.header.last_updated);
    assert.deepEqual(opened.sections, topic.sections);
    const damaged = await openKnowledgeTopic({ ...topic, header: write.header, sealed_key: write.sealed_key, sections: [...write.sections, write.header] }, key);
    assert.equal(damaged.unreadableSections, 1);
    assert.deepEqual(damaged.sections, topic.sections);
  } finally {
    globalThis.fetch = originalFetch;
  }
});

test('Topic key tags match the native vector and stay private', async () => {
  const fixture = await keyringFromHex('39' + '00'.repeat(31), 'fixture');
  assert.equal(await knowledgeKeyTag('same', 'proj_fixture', 'tmpl_worker', fixture), 'a8abf5f5942b974474798ccf80c451d92c6915c35c4ab0381ae12971ec3bca2b');
});

test('An unreadable header does not hide healthy topics or stop pagination', async () => {
  installWindowShim();
  const oldFetch = globalThis.fetch;
  const capture = installFetchCapture();
  try {
    await writeKnowledgeTopic({ action: 'create', topic }, key);
    const { header, sealed_key } = capture.requests[0].body.write;
    let calls = 0;
    globalThis.fetch = (async () => {
      calls++;
      return new Response(JSON.stringify({ data: { next_id: calls === 1 ? 'ktop_first' : '', topics: [{
        topic_id: calls === 1 ? 'ktop_first' : 'ktop_second', revision: 1, project_id: 'proj_example',
        template_id: '', header: calls === 1 ? 'vault:v2:unreadable' : header, sealed_key,
      }] } }), { status: 200 });
    }) as typeof fetch;
    const result = await listKnowledgeTopics('proj_example', key);
    assert.equal(calls, 2);
    assert.deepEqual(result.map((r) => [r.topic_id, r.locked ?? false]), [['ktop_first', true], ['ktop_second', false]]);
    assert.equal(result[1].header.title, topic.header.title);
  } finally {
    globalThis.fetch = oldFetch;
  }
});

test('Decryptable but ill-typed headers stay locked alongside a valid topic', async () => {
  installWindowShim();
  const savedFetch = globalThis.fetch;
  try {
    const { key: slug, ...header } = topic.header;
    const sealed_key = await encryptVaultText(slug, key);
    const bodies = [
      { ...header, title: { untrusted: true } }, { ...header, title: ' ' },
      { ...header, last_updated: 42 }, { ...header, pinned: 'yes' },
      { ...header, last_verified: null }, header,
    ];
    const rows = await Promise.all(bodies.map(async (value, i) => ({
      topic_id: `ktop_${i}`, project_id: topic.project_id, template_id: topic.template_id, revision: 1,
      header: await encryptVaultText(JSON.stringify(value), key), sealed_key,
    })));
    globalThis.fetch = (async () => new Response(JSON.stringify({ data: { topics: rows, next_id: '' } }))) as typeof fetch;
    const opened = await listKnowledgeTopics(topic.project_id, key);
    assert.deepEqual(opened.map((row) => row.locked ?? false), [true, true, true, true, true, false]);
    assert.ok(opened.slice(0, -1).every((row) => row.header.title === 'Encrypted topic'));
    assert.equal(opened.at(-1)?.header.title, topic.header.title);
  } finally {
    globalThis.fetch = savedFetch;
  }
});

test('Malformed decrypted sources are unreadable and cannot be saved as a partial replacement', async () => {
  installWindowShim();
  const savedFetch = globalThis.fetch;
  const capture = installFetchCapture();
  try {
    const { key: slug, ...header } = topic.header;
    const valid = topic.sections[0];
    const claim = valid.claims[0];
    const withSources = (sources: unknown) => ({ ...valid, claims: [{ ...claim, sources }] });
    const sectionBodies = [
      valid, withSources([null]), withSources([{ kind: 'unrecognized', id: 'abc123' }]),
      withSources([{ kind: 'task', id: {} }]), withSources([{ kind: 'task', id: ' ' }]),
      { ...valid, title: 15 }, { ...valid, claims: [{ ...claim, text: ' ' }] },
      withSources(null),
    ];
    const opened = await openKnowledgeTopic({
      topic_id: 'ktop_example', project_id: topic.project_id, template_id: topic.template_id, revision: 1,
      header: await encryptVaultText(JSON.stringify(header), key), sealed_key: await encryptVaultText(slug, key),
      sections: await Promise.all(sectionBodies.map((section) => encryptVaultText(JSON.stringify(section), key))),
    }, key);
    assert.equal(opened.unreadableSections, 6);
    assert.deepEqual(opened.sections, [valid, { ...valid, claims: [{ ...claim, sources: [] }] }]);
    await assert.rejects(writeKnowledgeTopic({ action: 'replace', topic: opened }, key), /Unlock all sections/);
    assert.equal(capture.requests.length, 0);
    await writeKnowledgeTopic({ action: 'metadata', topic: opened }, key);
    assert.deepEqual(capture.requests[0].body.write.sections, []);
  } finally {
    globalThis.fetch = savedFetch;
  }
});

test('Automatic diagnostics and file provenance open without treating malformed health as truth', async () => {
  const { key: slug, ...header } = topic.header;
  const row = {
    topic_id: 'ktop_auto', project_id: 'proj_example', template_id: '', revision: 2,
    header: await encryptVaultText(JSON.stringify(header), key),
    sealed_key: await encryptVaultText(slug, key),
    sections: [await encryptVaultText(JSON.stringify({
      title: 'Project source', last_updated: '2026-12-04T00:00:00Z',
      claims: [{ text: 'Check the smoke-test report', sources: [{ kind: 'file', id: 'README.md' }] }],
    }), key)],
  };
  const health = await encryptVaultText(JSON.stringify({ possibly_stale: true, retrieved_never_cited: true, malformed: true }), key);
  const opened = await openKnowledgeTopic({ ...row, sealed_health: health }, key);
  assert.deepEqual(opened.health, { possibly_stale: true, retrieved_never_cited: true, malformed: true });
  assert.deepEqual(opened.sections[0].claims[0].sources, [{ kind: 'file', id: 'README.md' }]);
  const malformed = await encryptVaultText(JSON.stringify({ possibly_stale: 'true', retrieved_never_cited: 1, malformed: 'yes' }), key);
  const validAnswer = await openKnowledgeTopic({ ...row, sealed_health: malformed }, key);
  assert.deepEqual(validAnswer.health, { possibly_stale: false, retrieved_never_cited: false, malformed: false });
  assert.equal(validAnswer.sections.length, 1);
});

test('Knowledge hides archived topics by default and restores them with a revision-bound write', async () => {
  installWindowShim();
  const savedFetch = globalThis.fetch;
  try {
    const { key: slug, ...header } = topic.header;
    const archived = {
      topic_id: 'ktop_archived', project_id: 'proj_example', template_id: '', revision: 3, archived: true,
      header: await encryptVaultText(JSON.stringify(header), key), sealed_key: await encryptVaultText(slug, key),
    };
    const queries: string[] = [];
    globalThis.fetch = (async (url: string) => {
      queries.push(url);
      return new Response(JSON.stringify({ data: { topics: [archived, {
        ...archived, topic_id: 'ktop_active', archived: false,
      }], next_id: '' } }));
    }) as typeof fetch;
    const active = await listKnowledgeTopics('proj_example', key);
    assert.deepEqual(active.map((row) => row.topic_id), ['ktop_active']);
    const both = await listKnowledgeTopics('proj_example', key, undefined, true);
    assert.deepEqual(both.map((row) => [row.topic_id, row.archived]), [['ktop_archived', true], ['ktop_active', false]]);
    assert.doesNotMatch(queries[0], /include_archived/);
    assert.match(queries[1], /include_archived=true/);

    const capture = installFetchCapture();
    await setKnowledgeTopicArchived(both[0], false);
    await setKnowledgeTopicArchived(both[1], true);
    assert.deepEqual(capture.requests.map((req) => req.body.write), [
      { action: 'unarchive', topic_id: 'ktop_archived', expected_revision: 3 },
      { action: 'archive', topic_id: 'ktop_active', expected_revision: 3 },
    ]);
  } finally {
    globalThis.fetch = savedFetch;
  }
});

test('archived topic detail opts into the archive without changing the default read', async () => {
  const { getKnowledgeTopic } = await import('../src/ui/api/endpoints/knowledgeTopics.ts');
  installWindowShim();
  const originalFetch = globalThis.fetch;
  const readUrls: URL[] = [];
  const archived = {
    topic_id: 'ktop_archived', project_id: '', template_id: '', revision: 4, archived: true,
    header: await encryptVaultText(JSON.stringify(topic.header), key),
    sealed_key: await encryptVaultText(topic.header.key, key),
    sections: await Promise.all(topic.sections.map((s) => encryptVaultText(JSON.stringify(s), key))),
  };
  try {
    globalThis.fetch = async (input) => {
      const url = new URL(String(input), 'https://fixture.invalid');
      readUrls.push(url);
      return new Response(JSON.stringify({ data: archived }), { headers: { 'Content-Type': 'application/json' } });
    };
    const opened = await getKnowledgeTopic(archived.topic_id, key, undefined, true);
    await getKnowledgeTopic(archived.topic_id, key);
    assert.equal(opened.archived, true);
    assert.deepEqual(opened.sections, topic.sections);
    assert.equal(readUrls[0].searchParams.get('include_archived'), 'true');
    assert.equal(readUrls[1].searchParams.has('include_archived'), false);
  } finally {
    globalThis.fetch = originalFetch;
  }
});

test('section editor keeps citations on the right bullet across edits and reordering', async () => {
  const { formatClaims, reconcileClaims } = await import('../src/ui/components/projects/knowledgeModel.ts');
  const first = { text: 'First bullet\n- This line stays inside the bullet.\n\nSecond paragraph.', sources: [{ kind: 'task', id: 'task_a' }] } as const;
  const second = { text: 'Another bullet', sources: [{ kind: 'file', id: 'runbook.md' }] } as const;
  const earlier = [{ ...first, sources: [...first.sources] }, { ...second, sources: [...second.sources] }];
  const text = formatClaims(earlier);
  assert.deepEqual(reconcileClaims(text, earlier), { claims: earlier, unresolved: [] });
  const reordered = formatClaims([...earlier].reverse()).replace('Another bullet', 'Edited bullet');
  assert.deepEqual(reconcileClaims(reordered, earlier), {
    claims: [{ ...earlier[1], text: 'Edited bullet' }, earlier[0]], unresolved: [],
  });
  const pasted = reconcileClaims('- Unrelated one\n- Unrelated two', earlier);
  assert.deepEqual(pasted.claims.flatMap(({ sources }) => sources), []);
  assert.deepEqual(pasted.unresolved, earlier);
});

test('multiple recognizable edits keep their own citations, while ambiguous duplicates stay unresolved', async () => {
  const { reconcileClaims } = await import('../src/ui/components/projects/knowledgeModel.ts');
  const task = { kind: 'task', id: 'task_canary' } as const;
  const file = { kind: 'file', id: 'runbooks/deploy.md' } as const;
  const original = [
    { text: 'Hold the canary for 30 minutes.', sources: [task] },
    { text: 'Compare the error rate with the regional baseline.', sources: [file] },
  ];
  const edited = reconcileClaims('- Hold the canary for 45 minutes.\n- Compare the latency with the regional baseline.', original);
  assert.deepEqual(edited.claims.map(({ sources }) => sources), [[task], [file]]);
  assert.deepEqual(edited.unresolved, []);
  const repeated = original.map((claim) => ({ ...claim, text: 'Check telemetry.' }));
  assert.deepEqual(reconcileClaims('- Check telemetry.', repeated), {
    claims: [{ text: 'Check telemetry.', sources: [] }], unresolved: repeated,
  });
});

test('Repeated claims show a Broken badge in the warning tone', () => {
  const base = { ...topic, topic_id: 'ktop_arch' };
  const health = (h: Partial<NonNullable<KnowledgeTopic['health']>>) =>
    topicHealth({ ...base, health: { possibly_stale: false, retrieved_never_cited: false, malformed: false, ...h } });
  assert.deepEqual(health({ malformed: true }), { label: 'Broken', warning: true });
  assert.deepEqual(health({ malformed: true, retrieved_never_cited: true }), { label: 'Broken · Never cited', warning: true });
  assert.deepEqual(health({ possibly_stale: true }), { label: 'Stale', warning: true });
  assert.deepEqual(health({ retrieved_never_cited: true }), { label: 'Never cited', warning: false });
  assert.deepEqual(topicHealth({ ...base, archived: true }), { label: 'Archived', warning: false });
  assert.deepEqual(topicHealth(base), { label: '', warning: false });
});
