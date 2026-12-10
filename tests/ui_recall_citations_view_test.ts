// Recall views (REQ-CITE-5): grouping, incremental fetch with cursor reuse, and states.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_recall_citations_view_test.ts

import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import React from 'react';

const model = await import('../src/ui/utils/recallCitationsModel.ts');
type Row = import('../src/ui/utils/recallCitationsModel.ts').RecallRow;

const TASK = 'task_0123456789abcdef';
const row = (seq: number, kind: 'shown' | 'cited', item: string, extra: Partial<Row> = {}): Row => ({
  seq, at_ms: 1000 + seq, kind, self_found: false, surface: 'message', subject_id: 'msg_1',
  conversation_id: 'chat_c1', task_id: '', item_id: item, title: `Title ${item}`, bridge_id: 'brg_a', ...extra,
});

test('groupRecall: shown order, cited by base id or part, self-found kept apart, label says cited', () => {
  const subjects = model.groupRecall([
    row(1, 'shown', `${TASK}:1:decision:2`),
    row(2, 'shown', 'mem_aaaaaaaaaaaaaaaa'),
    row(3, 'shown', 'ktop_bbbbbbbbbbbbbbbb'),
    row(4, 'cited', TASK),
    row(5, 'cited', 'mem_cccccccccccccccc', { self_found: true }),
    row(6, 'shown', 'mem_aaaaaaaaaaaaaaaa'),
    row(7, 'shown', 'mem_dddddddddddddddd', { subject_id: 'msg_2' }),
  ]);
  const one = subjects.get('msg_1')!;
  assert.deepEqual(one.shown.map((i) => i.itemId), [`${TASK}:1:decision:2`, 'mem_aaaaaaaaaaaaaaaa', 'ktop_bbbbbbbbbbbbbbbb'], 'deduped, in shown order');
  assert.deepEqual(one.shown.map((i) => i.cited), [true, false, false], 'a cited task id marks its decision part');
  assert.deepEqual(one.selfFound.map((i) => i.itemId), ['mem_cccccccccccccccc']);
  assert.equal(model.recallCitedLabel(one), '1 of 3 cited');
  assert.equal(subjects.get('msg_2')!.citedCount, 0);
  assert.equal(model.recallIdsMatch('mem_a', 'mem_ab'), false, 'prefix without separator is not a match');
});

test('mergeRecall: keyed by bridge+seq, cursors only move forward, unavailable clears on success', () => {
  let cache = model.mergeRecall(undefined, { rows: [row(1, 'shown', 'mem_x')], cursors: { brg_a: 1 }, unavailable: { brg_b: 'bridge_offline' }, titlesAvailable: true });
  cache = model.mergeRecall(cache, { rows: [row(1, 'shown', 'mem_x'), row(2, 'cited', 'mem_x')], cursors: { brg_a: 2, brg_b: 0 }, unavailable: {}, titlesAvailable: true });
  assert.equal(cache.rows.length, 2);
  assert.deepEqual(cache.cursors, { brg_a: 2, brg_b: 0 });
  assert.deepEqual(cache.unavailable, {});
  cache = model.mergeRecall(cache, { rows: [], cursors: { brg_a: 1 }, unavailable: {}, titlesAvailable: true });
  assert.equal(cache.cursors.brg_a, 2, 'a stale page never rewinds the cursor');

  // Untitled rows (locked bridge) stay flagged until a full re-read supplies titles.
  let locked = model.mergeRecall(undefined, { rows: [row(1, 'shown', 'mem_x', { title: '' })], cursors: { brg_a: 1 }, unavailable: {}, titlesAvailable: false });
  assert.equal(model.recallNeedsTitles(locked), true);
  locked = model.mergeRecall(locked, { rows: [], cursors: { brg_a: 1 }, unavailable: {}, titlesAvailable: true });
  assert.equal(model.recallNeedsTitles(locked), true, 'an empty incremental page does not clear the flag');
  locked = model.mergeRecall(locked, { rows: [row(1, 'shown', 'mem_x')], cursors: { brg_a: 1 }, unavailable: {}, titlesAvailable: true, fullRead: true });
  assert.equal(model.recallNeedsTitles(locked), false);
  assert.equal(locked.rows[0].title, 'Title mem_x');
});

test('readRecallPage: per-bridge cursor, paging, failures reported per bridge, full re-read for titles', async () => {
  const { readRecallPage } = await import('../src/ui/api/endpoints/recallCitations.ts');
  const calls: Array<[string, number]> = [];
  const fake = (async (bridge: string, _owner: string, _scope: unknown, after: number) => {
    calls.push([bridge, after]);
    if (bridge === 'brg_off') throw Object.assign(new Error('offline'), { code: 'bridge_offline' });
    const next = after + 1;
    return { op: 'recall_citations', request_id: 'r', bridge_id: bridge, titles_available: true, has_more: next < 3,
      next_after: next, rows: [{ ...row(next, 'shown', `mem_${next}`), bridge_id: undefined }] } as any;
  }) as any;
  const page = await readRecallPage({ ownerId: 'u', scope: { kind: 'task', id: TASK }, bridgeIds: ['brg_a', 'brg_off', 'brg_a'],
    known: { ...model.EMPTY_RECALL, cursors: { brg_a: 1 } }, refreshKey: 'k' }, fake);
  assert.deepEqual(calls.filter(([b]) => b === 'brg_a'), [['brg_a', 1], ['brg_a', 2]], 'starts at the cached cursor, pages until has_more is false');
  assert.deepEqual(page.cursors, { brg_a: 3 });
  assert.deepEqual(page.unavailable, { brg_off: 'bridge_offline' });
  assert.ok(page.rows.every((r) => r.bridge_id === 'brg_a'));

  calls.length = 0;
  await readRecallPage({ ownerId: 'u', scope: { kind: 'task', id: TASK }, bridgeIds: ['brg_a'],
    known: { rows: [row(1, 'shown', 'mem_1', { title: '' })], cursors: { brg_a: 3 }, unavailable: {}, titlesAvailable: false }, refreshKey: 'k' }, fake);
  assert.equal(calls[0][1], 0, 'untitled cache re-reads from the start');
});

test('endpoint: first read is full, refreshes are incremental from the cache, a new store starts over', async () => {
  const { makeVaultStore } = await import('./helpers/vaultEndpointHarness.ts');
  const { deriveTaskChainSearchKey, setActiveTaskChainSearchKey } = await import('../src/ui/utils/taskChainSearchKey.ts');
  const { openTaskChainSearch, sealTaskChainSearch, taskChainSearchAad } = await import('../src/ui/utils/taskChainSearch.ts');
  const { recallCitationsApi } = await import('../src/ui/api/endpoints/recallCitations.ts');
  const key = await deriveTaskChainSearchKey('73'.repeat(32), 1);
  setActiveTaskChainSearchKey(key);
  const owner = 'user-recall-view';
  const bridgeRows = [row(1, 'shown', 'mem_1', { surface: 'task', subject_id: TASK, task_id: TASK })];
  const afters: number[] = [];
  const originalFetch = globalThis.fetch;
  globalThis.fetch = (async (_url: string, init: any) => {
    const wire = JSON.parse(init.body);
    const aad = (d: 'request' | 'response') => taskChainSearchAad(owner, wire.bridge_id, wire.request_id, d, wire.expires_at_ms, 1);
    const plain = await openTaskChainSearch<any>(wire.envelope, key, aad('request'));
    afters.push(plain.after);
    const rows = bridgeRows.filter((r) => r.seq > plain.after).map(({ bridge_id: _b, ...r }) => r);
    const envelope = await sealTaskChainSearch({ op: 'recall_citations', request_id: wire.request_id, bridge_id: wire.bridge_id,
      titles_available: true, has_more: false, next_after: Math.max(plain.after, ...rows.map((r) => r.seq)), rows }, key, aad('response'));
    return new Response(JSON.stringify({ data: { ok: true, envelope } }), { status: 200, headers: { 'Content-Type': 'application/json' } });
  }) as typeof fetch;
  try {
    const store = await makeVaultStore();
    const base = { ownerId: owner, scope: { kind: 'task' as const, id: TASK }, bridgeIds: ['brg_a'] };
    const read = async (refreshKey: string) => {
      const known = recallCitationsApi.endpoints.fetchRecallCitations.select({ ...base, refreshKey: '' })(store.getState())?.data;
      const sub = store.dispatch(recallCitationsApi.endpoints.fetchRecallCitations.initiate({ ...base, known, refreshKey }));
      await sub; sub.unsubscribe();
      return recallCitationsApi.endpoints.fetchRecallCitations.select({ ...base, refreshKey: '' })(store.getState())?.data;
    };
    let data = await read('r1');
    assert.deepEqual(afters, [0]);
    assert.equal(data.rows.length, 1);

    bridgeRows.push(row(2, 'cited', 'mem_1', { surface: 'task', subject_id: TASK, task_id: TASK }));
    data = await read('r1');
    assert.deepEqual(afters, [0], 'same refresh key: served from cache, no request');
    data = await read('r2');
    assert.deepEqual(afters, [0, 1], 'new refresh key: reads only after the cached cursor');
    assert.equal(data.rows.length, 2, 'new rows merged into the cache');
    assert.equal(model.groupRecall(data.rows).get(TASK)!.citedCount, 1);

    const fresh = await makeVaultStore();
    const sub = fresh.dispatch(recallCitationsApi.endpoints.fetchRecallCitations.initiate({ ...base, refreshKey: 'r2' }));
    await sub; sub.unsubscribe();
    assert.deepEqual(afters, [0, 1, 0], 'empty cache (hard refresh) does a full read');
    // The hour-long keep-unused timers would hold the test process open.
    for (const s of [store, fresh]) s.dispatch(recallCitationsApi.util.resetApiState());
  } finally {
    globalThis.fetch = originalFetch;
    setActiveTaskChainSearchKey(null);
  }
});

test('views: list marks cited and self-found, marker hides without data, notices explain states', async () => {
  const { renderToStaticMarkup } = await import('react-dom/server');
  const { RecallSubjectList, RecallNotices } = await import('../src/ui/components/recall/RecallList.tsx');
  const { MessageRecallMarker, conversationRecallRefreshKey, messageHasRecall } = await import('../src/ui/components/recall/MessageRecallMarker.tsx');
  const { taskRecallBridges, taskRecallRefreshKey } = await import('../src/ui/components/tasks/TicketRecallCard.tsx');
  const subject = model.groupRecall([row(1, 'shown', 'mem_1'), row(2, 'shown', 'mem_2', { title: '' }), row(3, 'cited', 'mem_1'), row(4, 'cited', 'task_x', { self_found: true })]).get('msg_1')!;
  const html = renderToStaticMarkup(React.createElement(RecallSubjectList, { subject, debugPrefix: 'p' }));
  assert.match(html, /1 of 2 cited/);
  assert.match(html, /unnamed use is not counted/);
  assert.match(html, />Cited</);
  assert.match(html, /Found by agent/);
  assert.match(html, /Title mem_1/);
  assert.match(html, />Memory</, 'an untitled item falls back to its kind');
  assert.doesNotMatch(html, /[\u{1F300}-\u{1FAFF}]/u, 'no emoji');

  assert.equal(renderToStaticMarkup(React.createElement(MessageRecallMarker, { subject: undefined, data: model.EMPTY_RECALL, debugPrefix: 'p' })), '');
  const marker = renderToStaticMarkup(React.createElement(MessageRecallMarker, { subject, data: model.EMPTY_RECALL, debugPrefix: 'p' }));
  assert.match(marker, /aria-label="Recall · 1 of 2 cited"/, 'the reaction carries the count in its accessible name');
  assert.match(marker, /rounded-full/, 'rendered as a round reaction chip');
  assert.doesNotMatch(marker, />Recall · /, 'no visible text label: the chip is icon-only');
  assert.equal(messageHasRecall(undefined), false);
  assert.equal(messageHasRecall(subject), true);

  const offline = renderToStaticMarkup(React.createElement(RecallNotices, { debugPrefix: 'p',
    data: { rows: [row(1, 'shown', 'mem_1', { title: '' })], cursors: {}, unavailable: { brg_a: 'bridge_offline' }, titlesAvailable: false } }));
  assert.match(offline, /bridge that holds it is offline/);
  assert.match(offline, /titles and message previews are hidden until/);
  assert.equal(renderToStaticMarkup(React.createElement(RecallNotices, { debugPrefix: 'p', data: model.EMPTY_RECALL })), '');

  assert.deepEqual(taskRecallBridges({ bridge_id: 'brg_a', leases: [{ bridge_id: 'brg_b' }, { bridge_id: 'brg_a' }] as any }), ['brg_a', 'brg_b']);
  assert.notEqual(taskRecallRefreshKey({ updated_at: 't1', attempt_no: 1 }), taskRecallRefreshKey({ updated_at: 't1', attempt_no: 1, comment_summary: { count: 1 } as any }));
  assert.equal(conversationRecallRefreshKey([{ messageId: 'msg_a', isUser: false }, { messageId: 'msg_u', isUser: true }]), 'msg_a');
});

test('recalled messages: preview and conversation carried through, openable rows, locked fallback', async () => {
  const { renderToStaticMarkup } = await import('react-dom/server');
  const { Provider } = await import('react-redux');
  const { makeVaultStore } = await import('./helpers/vaultEndpointHarness.ts');
  const { RecallSubjectList } = await import('../src/ui/components/recall/RecallList.tsx');
  const { recalledMessageHash } = await import('../src/ui/components/recall/openRecalledMessage.ts');
  const MSG = 'msg_18eff642d37cb2f1';

  const rows = [
    row(1, 'shown', MSG, { title: 'Ship the vault unlock flow first.', item_conversation_id: 'chat_c0' }),
    row(2, 'shown', 'msg_gone', { title: '' }),
    row(3, 'cited', MSG),
  ];
  const subject = model.groupRecall(rows).get('msg_1')!;
  assert.equal(subject.shown[0].conversationId, 'chat_c0');
  assert.equal(subject.shown[0].cited, true);
  assert.equal(subject.shown[1].conversationId, '', 'older bridges omit the field');

  // A locked re-read keeps the preview and conversation an unlocked read supplied.
  const merged = model.mergeRecall(model.mergeRecall(undefined, { ...model.EMPTY_RECALL, rows }),
    { ...model.EMPTY_RECALL, rows: [row(1, 'shown', MSG, { title: '' })], titlesAvailable: false });
  assert.equal(merged.rows[0].title, 'Ship the vault unlock flow first.');
  assert.equal(merged.rows[0].item_conversation_id, 'chat_c0');

  const store = await makeVaultStore();
  const html = renderToStaticMarkup(React.createElement(Provider, { store } as any, React.createElement(RecallSubjectList, { subject, debugPrefix: 'p' })));
  assert.match(html, /data-debug-id="p-item-preview-msg_18eff642d37cb2f1"[^>]*>Ship the vault unlock flow first\.</, 'the message body is previewed');
  assert.match(html, /<button[^>]*data-debug-id="p-item-open-msg_18eff642d37cb2f1"/, 'a message with a known conversation opens');
  assert.match(html, /aria-label="Open message: Ship the vault unlock flow first\."/);
  assert.doesNotMatch(html, /p-item-open-msg_gone/, 'no conversation, no button');
  assert.match(html, />Message</, 'an unpreviewed message falls back to its kind');
  assert.match(html, /line-clamp-2/);

  const bare = renderToStaticMarkup(React.createElement(RecallSubjectList, { subject, debugPrefix: 'p' }));
  assert.doesNotMatch(bare, /<button/, 'outside a store the row is not openable');

  assert.equal(recalledMessageHash('inst_b', MSG, '/conversations/inst_a', ''), `#/conversations/inst_b?msg=${MSG}`);
  assert.equal(recalledMessageHash('inst_b', MSG, '/conversations/inst_a+inst_b', '?focused=inst_a'),
    `#/conversations/inst_a+inst_b?focused=inst_b&msg=${MSG}`, 'an open pane keeps the layout and takes focus');
  store.dispatch({ type: 'heimdallApi/resetApiState' });
});
