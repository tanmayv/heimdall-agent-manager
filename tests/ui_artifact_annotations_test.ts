// Anchored artifact annotations in the UI (REQ-ART-U3/U4): text-quote anchors with
// fuzzy re-anchoring, normalized boxes, semantic HTML-node anchors, @mention
// extraction, the vault-sealed thread API (single + batched review), the WS
// invalidation, the html-bundle sandbox invariant, and the ArtifactViewer controls,
// thread drawer and batched "Send N comments" flow.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_artifact_annotations_test.ts
import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import React, { act } from 'react';
import { JSDOM, VirtualConsole } from 'jsdom';
import type { MentionTarget } from '../src/ui/utils/artifactAnnotations.ts';
import type { ThreadView } from '../src/ui/components/artifacts/ArtifactThreadDrawer.tsx';

// React DOM decides at load time whether the browser has native `input` events; loaded
// without a document it falls back to an IE polyfill that breaks typing in JSDOM. So a
// base DOM is installed first and everything that may load react-dom is imported after.
// A silent console: transitive imports probe canvas, which JSDOM reports as "not implemented".
const baseDom = new JSDOM('<!doctype html><html><body></body></html>', { url: 'http://localhost/', virtualConsole: new VirtualConsole() });
Object.assign(globalThis, { window: baseDom.window, document: baseDom.window.document, HTMLElement: baseDom.window.HTMLElement, Node: baseDom.window.Node, Element: baseDom.window.Element });

const { createRoot } = await import('react-dom/client');
const { Provider } = await import('react-redux');
const { configureStore } = await import('@reduxjs/toolkit');
const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
const { default: vault } = await import('../src/ui/store/vaultSlice.ts');
const { unlockVault, clearActiveKey } = await import('./helpers/vaultEndpointHarness.ts');
const { encryptVaultText, decryptVaultText, isVaultArmored } = await import('../src/ui/utils/vaultContent.ts');
const {
  activeMentionQuery,
  anchorFromWire,
  anchorLabel,
  anchorToWire,
  bboxStyle,
  buildHtmlNodeAnchor,
  buildSemanticSelector,
  buildTextQuoteAnchor,
  extractMentions,
  frameElementAt,
  insertMention,
  isNormalizedBox,
  normalizeBbox,
  reanchorTextQuote,
  resolveHtmlNodeAnchor,
  videoPinVisible,
} = await import('../src/ui/utils/artifactAnnotations.ts');
const { artifactThreadsApi, ARTIFACT_COMMENTS_LOCKED_MESSAGE } = await import('../src/ui/api/endpoints/artifactThreads.ts');
const { artifactThreadChangedTags } = await import('../src/ui/api/wsInvalidation.ts');
const { filterThreads, mentionTargetsOf } = await import('../src/ui/components/artifacts/ArtifactThreadDrawer.tsx');
const { default: ArtifactViewer, artifactMentionEntities } = await import('../src/ui/components/ArtifactViewer.tsx');

const ART = 'art_18ecc1223626f74d';
const KEY_HEX = '6b'.repeat(32);
const HUB = 'http://hub.test';

// ---- Text quotes ------------------------------------------------------------------

test('a text quote keeps trimmed exact text, context and the covered lines', () => {
  const text = 'alpha\nbeta gamma\ndelta epsilon\nzeta';
  const start = text.indexOf('gamma') - 1; // includes a leading space, trimmed away
  const end = text.indexOf('epsilon') + 'epsilon'.length;
  const a = buildTextQuoteAnchor(text, start, end, 6)!;
  assert.equal(a.exact, 'gamma\ndelta epsilon');
  assert.equal(a.prefix, '\nbeta ');
  assert.equal(a.suffix, '\nzeta');
  assert.deepEqual([a.lineStart, a.lineEnd], [2, 3]);
  assert.equal(buildTextQuoteAnchor(text, 5, 6), null, 'whitespace-only selections are not quotes');
});

test('re-anchoring picks the occurrence whose context matches, survives reflow and small edits, and fails when the text is gone', () => {
  const v1 = 'Intro. The cache is warm. Middle. The cache is warm. Outro.';
  const second = v1.lastIndexOf('The cache is warm');
  const anchor = buildTextQuoteAnchor(v1, second, second + 'The cache is warm'.length)!;
  const hit = reanchorTextQuote(v1, anchor)!;
  assert.equal(hit.start, second, 'the prefix "Middle." disambiguates the second occurrence');
  assert.equal(hit.exact, true);

  // v2 moves text around: the quote is found at its new place.
  const v2 = 'New heading.\n\nIntro. Middle. The cache is warm. Outro.';
  assert.equal(v2.slice(reanchorTextQuote(v2, anchor)!.start).startsWith('The cache is warm'), true);

  // Reflowed whitespace still matches exactly the same words.
  const reflow = 'Middle. The   cache\nis warm. Outro.';
  const ws = reanchorTextQuote(reflow, anchor)!;
  assert.equal(reflow.slice(ws.start, ws.end), 'The   cache\nis warm');

  // A small edit (typo fix) is a fuzzy match above the similarity floor.
  const edited = 'Intro. Middle. The cache iz warm. Outro.';
  const fuzzy = reanchorTextQuote(edited, anchor)!;
  assert.equal(fuzzy.exact, false);
  assert.ok(fuzzy.similarity >= 0.75 && fuzzy.similarity < 1);
  assert.equal(edited.slice(fuzzy.start, fuzzy.end), 'The cache iz warm', 'the edited span is what gets highlighted');

  // Rewritten: Unanchored.
  assert.equal(reanchorTextQuote('Completely different words here.', anchor), null);
});

test('fuzzy re-anchoring never jumps a short quote, or a quote whose context is gone, to an unrelated spot', () => {
  // Short quote: exact or nothing.
  assert.equal(reanchorTextQuote('The lead is nul here.', { exact: 'null', prefix: 'is ', suffix: ' here', lineStart: 1 }), null);
  // Long enough and close, but nothing around it matches the kept context.
  const quote = { exact: 'retry the request twice', prefix: 'On a timeout, ', suffix: ' before failing.', lineStart: 1 };
  assert.equal(reanchorTextQuote('Unrelated paragraph. Retry the requests twice, maybe. End.', quote), null);
  // Same edit with the context intact still re-anchors.
  const ok = reanchorTextQuote('On a timeout, retry the requests twice before failing.', quote)!;
  assert.ok(ok && !ok.exact && ok.similarity >= 0.75);
});

test('re-anchoring is linear: a one-character quote in 1 MB of text resolves well under 200 ms', () => {
  const line = 'the quick brown fox jumps over the lazy dog e e e e\n';
  const text = line.repeat(Math.ceil(1_000_000 / line.length));
  for (const exact of ['e', 'the', 'fox jumps']) {
    const started = performance.now();
    const hit = reanchorTextQuote(text, { exact, prefix: '', suffix: '', lineStart: 5000 });
    const elapsed = performance.now() - started;
    assert.ok(hit, exact);
    assert.ok(elapsed < 200, `${exact}: ${elapsed.toFixed(1)} ms`);
  }
  // The line hint still picks the occurrence nearest the old line when context ties.
  const near = reanchorTextQuote(text, { exact: 'fox jumps', prefix: '', suffix: '', lineStart: 300 })!;
  assert.equal(text.slice(0, near.start).split('\n').length, 300);
});

// ---- Boxes ----------------------------------------------------------------------------

test('boxes are normalized to the media, clamped inside 0..1, and tiny drags are ignored', () => {
  const rect = { left: 100, top: 50, width: 400, height: 200 };
  assert.deepEqual(normalizeBbox({ x: 300, y: 150 }, { x: 200, y: 100 }, rect), { x: 0.25, y: 0.25, w: 0.25, h: 0.25 });
  const clamped = normalizeBbox({ x: 0, y: 0 }, { x: 9999, y: 9999 }, rect)!;
  assert.deepEqual(clamped, { x: 0, y: 0, w: 1, h: 1 });
  assert.equal(normalizeBbox({ x: 200, y: 100 }, { x: 201, y: 101 }, rect), null, 'a click is not a box');
  assert.equal(normalizeBbox({ x: 0, y: 0 }, { x: 10, y: 10 }, { left: 0, top: 0, width: 0, height: 0 }), null);
  const odd = normalizeBbox({ x: 0.33333, y: 0 }, { x: 3, y: 3 }, { left: 0, top: 0, width: 3, height: 3 })!;
  assert.ok(isNormalizedBox(odd) && odd.x + odd.w <= 1 && odd.y + odd.h <= 1, 'rounding never leaves 0..1');
  assert.deepEqual(bboxStyle({ x: 0.1, y: 0.2, w: 0.3, h: 0.4 }), { left: '10%', top: '20%', width: '30%', height: '40%' });
  assert.equal(isNormalizedBox({ x: 0.9, y: 0, w: 0.2, h: 0.1 }), false);
  assert.equal(videoPinVisible({ kind: 'video_bbox', bbox: { x: 0, y: 0, w: 1, h: 1 }, timestampMs: 10_000 }, 10_900), true);
  assert.equal(videoPinVisible({ kind: 'video_bbox', bbox: { x: 0, y: 0, w: 1, h: 1 }, timestampMs: 10_000 }, 20_000), false);
  assert.equal(anchorLabel({ kind: 'video_bbox', bbox: { x: 0, y: 0, w: 1, h: 1 }, timestampMs: 75_000 }), 'Video region at 1:15');
});

// ---- HTML nodes -----------------------------------------------------------------------

test('html anchors prefer #id and [data-*], fall back to a structural path, and re-anchor by text', () => {
  const doc = new JSDOM(`<!doctype html><body>
    <section id="pricing"><h2>Plans</h2><p>Free</p><p>Pro tier</p></section>
    <div data-section="faq"><p>Question one</p></div>
    <main><ul><li>a</li><li>b</li></ul></main>
  </body>`).window.document;
  const pricing = doc.getElementById('pricing')!;
  assert.equal(buildSemanticSelector(pricing), '#pricing');
  const pro = pricing.querySelectorAll('p')[1];
  assert.equal(buildSemanticSelector(pro), '#pricing > p:nth-of-type(2)');
  assert.equal(doc.querySelector(buildSemanticSelector(pro)), pro);
  assert.equal(buildSemanticSelector(doc.querySelector('[data-section]')!), 'div[data-section="faq"]');
  const li = doc.querySelectorAll('li')[1];
  assert.equal(doc.querySelector(buildSemanticSelector(li)), li, 'a structural path still resolves uniquely');

  const anchor = buildHtmlNodeAnchor(pro, 'index.html');
  assert.equal(anchor.kind, 'html_node');
  assert.equal(anchor.pagePath, 'index.html');
  assert.equal(anchor.textQuote, 'Pro tier');
  assert.deepEqual(resolveHtmlNodeAnchor(doc, anchor), { element: pro, via: 'selector' });

  // v2 inserts a paragraph: the path now points at another node, so the text wins.
  const free = pricing.querySelectorAll('p')[0];
  free.insertAdjacentHTML('afterend', '<p>Team</p>');
  const moved = resolveHtmlNodeAnchor(doc, anchor);
  assert.equal(moved.via, 'text');
  assert.equal(moved.element?.textContent, 'Pro tier');

  pricing.remove();
  assert.deepEqual(resolveHtmlNodeAnchor(doc, anchor), { element: null, via: null }, 'gone: Unanchored');
});

// ---- Mentions ---------------------------------------------------------------------

test('mentions: only known targets, de-duplicated, punctuation-tolerant; unknown @words stay prose', () => {
  const targets: MentionTarget[] = [
    { kind: 'instance', id: 'inst_abc', token: 'inst_abc' },
    { kind: 'user', id: 'tanmay', token: 'tanmay' },
  ];
  assert.deepEqual(extractMentions('@inst_abc, please fix. cc @tanmay: and @inst_abc again; @nobody and mail@inst_abc', targets), [
    { kind: 'instance', id: 'inst_abc' },
    { kind: 'user', id: 'tanmay' },
  ]);
  assert.deepEqual(extractMentions('no mentions here', targets), []);
  assert.equal(activeMentionQuery('hello @ins', 10), 'ins');
  assert.equal(activeMentionQuery('hello', 5), null);
  const inserted = insertMention('hey @in and more', 7, 'inst_abc');
  assert.equal(inserted.text, 'hey @inst_abc and more');
  assert.equal(inserted.caret, 'hey @inst_abc '.length);
  assert.deepEqual(mentionTargetsOf([
    { type: 'agent', id: 'inst_1', label: 'worker' },
    { type: 'user', id: 'u1', label: 'You' },
    { type: 'project', id: 'proj_1', label: 'p' },
  ]), [{ kind: 'instance', id: 'inst_1', token: 'inst_1' }, { kind: 'user', id: 'u1', token: 'u1' }]);
});

test('mention candidates are the artifact chain agents (else its project) plus you', () => {
  const projects = [
    { projectId: 'p1', name: 'P1', chains: [
      { chainId: 'c1', title: 'Chain one', liveAgents: [{ agentInstanceId: 'inst_a', displayName: 'worker' }] },
      { chainId: 'c2', title: 'Chain two', liveAgents: [{ agentInstanceId: 'inst_b', displayName: 'reviewer' }] },
    ] },
    { projectId: 'p2', name: 'P2', chains: [{ chainId: 'c3', title: 'Other', liveAgents: [{ agentInstanceId: 'inst_c', displayName: 'other' }] }] },
  ];
  assert.deepEqual(artifactMentionEntities(projects, { chain_id: 'c2' }, 'u1').map((e) => e.id), ['inst_b', 'u1']);
  assert.deepEqual(artifactMentionEntities(projects, { project_id: 'p1' }, 'u1').map((e) => e.id), ['inst_a', 'inst_b', 'u1']);
  assert.deepEqual(artifactMentionEntities(projects, null, '').map((e) => e.id), ['inst_a', 'inst_b', 'inst_c']);
});

// ---- Wire form + vault ------------------------------------------------------------

test('anchors on the wire: quotes sealed, structure plaintext; reading opens what it can', async () => {
  const seal = async (plain: string) => `SEALED(${plain})`;
  const wire = await anchorToWire({ kind: 'text', exact: 'secret quote', prefix: 'pre', suffix: 'suf', lineStart: 4, lineEnd: 5 }, seal);
  assert.deepEqual(wire, { kind: 'text', text_quote: 'SEALED(secret quote)', prefix: 'SEALED(pre)', suffix: 'SEALED(suf)', line_start: 4, line_end: 5 });
  assert.deepEqual(await anchorToWire({ kind: 'video_bbox', bbox: { x: 0.1, y: 0.1, w: 0.2, h: 0.2 }, timestampMs: 1234.6 }, seal),
    { kind: 'video_bbox', bbox: { x: 0.1, y: 0.1, w: 0.2, h: 0.2 }, timestamp_ms: 1235 });
  const html = await anchorToWire({ kind: 'html_node', pagePath: 'docs/a.html', selector: '#x', textQuote: 'Buy', bbox: { x: 0, y: 0, w: 0.5, h: 0.1 }, viewportWidth: 1280 }, seal);
  assert.deepEqual(html, { kind: 'html_node', page_path: 'docs/a.html', selector: '#x', text_quote: 'SEALED(Buy)', bbox: { x: 0, y: 0, w: 0.5, h: 0.1 }, viewport_width: 1280 });
  assert.equal(await anchorToWire({ kind: 'general' }, seal), null);

  const open = async (v: string) => (v.startsWith('SEALED(') ? v.slice(7, -1) : null);
  const back = await anchorFromWire('text', wire, open);
  assert.deepEqual(back, { anchor: { kind: 'text', exact: 'secret quote', prefix: 'pre', suffix: 'suf', lineStart: 4, lineEnd: 5 }, locked: false });
  const locked = await anchorFromWire('text', { text_quote: 'vault:v2:other', line_start: 2 }, async () => null);
  assert.equal(locked.locked, true);
  assert.equal((locked.anchor as any).lineStart, 2, 'the plaintext line range survives a locked quote');
  assert.deepEqual((await anchorFromWire('image_bbox', { bbox: { x: 2, y: 0, w: 1, h: 1 } }, open)).anchor, { kind: 'general' }, 'invalid boxes degrade to general');
});

type Route = (url: URL, init: any) => { status?: number; body: any; contentType?: string } | null;

function stubFetch(routes: Route[]) {
  const calls: Array<{ method: string; url: string; body: any; raw: string }> = [];
  const previous = globalThis.fetch;
  globalThis.fetch = (async (input: any, init: any = {}) => {
    const url = new URL(String(input?.url ?? input), 'http://localhost');
    const raw = typeof init?.body === 'string' ? init.body : '';
    let body: any = init?.body;
    if (typeof body === 'string') { try { body = JSON.parse(body); } catch { /* raw */ } }
    calls.push({ method: String(init?.method || 'GET').toUpperCase(), url: url.pathname + url.search, body, raw });
    for (const route of routes) {
      const hit = route(url, init);
      if (!hit) continue;
      const text = typeof hit.body === 'string' ? hit.body : JSON.stringify(hit.body);
      return new Response(text, { status: hit.status || 200, headers: { 'Content-Type': hit.contentType || 'application/json' } });
    }
    return new Response(JSON.stringify({ error: { code: 'not_found', message: `no stub for ${url.pathname}` } }), { status: 404, headers: { 'Content-Type': 'application/json' } });
  }) as any;
  return { calls, restore: () => { globalThis.fetch = previous; } };
}

function makeStore(userId = 'tanmay') {
  const session = { clientToken: 'tok', daemonUrl: HUB, userId };
  return configureStore({
    reducer: { chat: () => ({ session }), vault, [heimdallApi.reducerPath]: heimdallApi.reducer },
    middleware: (g: any) => g({ serializableCheck: false, immutableCheck: false }).concat(heimdallApi.middleware),
  });
}

function installRequestWindow() {
  const saved = (globalThis as any).window;
  (globalThis as any).window = { setTimeout, clearTimeout, location: { protocol: 'file:', href: 'file:///test' } };
  return () => { (globalThis as any).window = saved; };
}

async function threadRow(key: any, id: string, version: number, kind: string, anchor: any, body: string, extra: Record<string, unknown> = {}) {
  return {
    thread_id: id, artifact_id: ART, artifact_version: version, status: 'open', anchor_kind: kind, anchor,
    created_at: `2026-12-16T10:0${id.slice(-1)}:00Z`, updated_at: '', resolved_in_version: 0,
    comments: [{ comment_id: `acmt_${id}`, thread_id: id, artifact_id: ART, artifact_version: version, body: await encryptVaultText(body, key),
      author_kind: 'user', author_id: 'tanmay', author_instance_id: '', mentions: [], created_at: '2026-12-16T10:00:00Z' }],
    ...extra,
  };
}

test('listArtifactThreads decrypts bodies and quotes, sorts oldest first, and counts open threads', async () => {
  const restoreWindow = installRequestWindow();
  const store = makeStore();
  const key = await unlockVault(store, KEY_HEX);
  const rows = [
    await threadRow(key, 'ath_2', 2, 'text', { text_quote: await encryptVaultText('quoted words', key), line_start: 3 }, 'Second', { status: 'resolved' }),
    await threadRow(key, 'ath_1', 1, 'general', {}, 'First comment'),
  ];
  const stub = stubFetch([(url) => url.pathname === `/api/v1/artifacts/${ART}/threads` ? { body: { data: { threads: rows, count: 2, open_count: 1 } } } : null]);
  try {
    const out = await store.dispatch(artifactThreadsApi.endpoints.listArtifactThreads.initiate({ artifactId: ART })).unwrap();
    assert.deepEqual(out.threads.map((t) => t.threadId), ['ath_1', 'ath_2']);
    assert.equal(out.openCount, 1);
    assert.equal(out.threads[0].comments[0].body, 'First comment');
    assert.equal(out.threads[1].anchor.kind, 'text');
    assert.equal((out.threads[1].anchor as any).exact, 'quoted words');
    assert.equal(out.threads[1].status, 'resolved');
  } finally {
    stub.restore(); store.dispatch(heimdallApi.util.resetApiState()); await clearActiveKey(); restoreWindow();
  }
});

test('a batched review is ONE /review-batch request: prose and quotes sealed, mentions and structure plaintext', async () => {
  const restoreWindow = installRequestWindow();
  const store = makeStore();
  const key = await unlockVault(store, KEY_HEX);
  const stub = stubFetch([(url, init) => url.pathname === `/api/v1/artifacts/${ART}/review-batch` && init.method === 'POST'
    ? { status: 201, body: { data: { threads: [], batch_id: 'arb_1', comment_ids: ['acmt_1', 'acmt_2', 'acmt_3'], deliveries: [], wakes: 1 } } } : null]);
  const armorLookalike = await encryptVaultText('typed by the user', key);
  try {
    const result = await store.dispatch(artifactThreadsApi.endpoints.submitArtifactReview.initiate({ artifactId: ART, drafts: [
      { kind: 'thread', draftId: 'd1', artifactVersion: 3, anchor: { kind: 'text', exact: 'TOPSECRET quote', prefix: 'before', suffix: 'after', lineStart: 2, lineEnd: 2 }, body: 'Fix this, @inst_w', mentions: [{ kind: 'instance', id: 'inst_w' }] },
      { kind: 'thread', draftId: 'd2', artifactVersion: 3, anchor: { kind: 'image_bbox', bbox: { x: 0.1, y: 0.2, w: 0.3, h: 0.4 } }, body: 'PRIVATE box note', mentions: [] },
      { kind: 'reply', draftId: 'd3', artifactVersion: 3, threadId: 'ath_9', body: 'CONFIDENTIAL reply', mentions: [{ kind: 'user', id: 'tanmay' }] },
      // Typed text that merely looks like armor is still user plaintext: it is sealed too.
      { kind: 'reply', draftId: 'd4', artifactVersion: 3, threadId: 'ath_9', body: armorLookalike, mentions: [] },
    ] })).unwrap();
    assert.equal(result.wakes, 1);
    const posts = stub.calls.filter((c) => c.method === 'POST');
    assert.equal(posts.length, 1, 'one request for the whole review');
    const { threads, replies } = posts[0].body;
    for (const needle of ['TOPSECRET', 'PRIVATE', 'CONFIDENTIAL', 'Fix this', 'before', 'after']) assert.ok(!posts[0].raw.includes(needle), `${needle} never leaves the browser in plaintext`);
    assert.equal(threads.length, 2);
    assert.equal(replies.length, 2);
    assert.notEqual(replies[1].body, armorLookalike, 'armor-looking text is not passed through');
    assert.equal(await decryptVaultText(replies[1].body, key), armorLookalike, 'it is sealed like any other text');
    assert.ok(isVaultArmored(threads[0].body) && isVaultArmored(threads[0].anchor.text_quote) && isVaultArmored(threads[0].anchor.prefix));
    assert.equal(await decryptVaultText(threads[0].body, key), 'Fix this, @inst_w');
    assert.equal(await decryptVaultText(threads[0].anchor.text_quote, key), 'TOPSECRET quote');
    assert.deepEqual(threads[0].mentions, [{ kind: 'instance', id: 'inst_w' }]);
    assert.equal(threads[0].anchor_kind, 'text');
    assert.equal(threads[0].anchor.line_start, 2);
    assert.equal(threads[0].artifact_version, 3);
    assert.deepEqual(threads[1].anchor, { kind: 'image_bbox', bbox: { x: 0.1, y: 0.2, w: 0.3, h: 0.4 } });
    assert.deepEqual(replies[0], { thread_id: 'ath_9', artifact_version: 3, body: replies[0].body, mentions: [{ kind: 'user', id: 'tanmay' }] });
    assert.equal(await decryptVaultText(replies[0].body, key), 'CONFIDENTIAL reply');
  } finally {
    stub.restore(); store.dispatch(heimdallApi.util.resetApiState()); await clearActiveKey(); restoreWindow();
  }
});

test('with the vault locked nothing is sent: comments refuse before any request', async () => {
  const restoreWindow = installRequestWindow();
  const store = makeStore();
  const stub = stubFetch([]);
  try {
    await assert.rejects(
      store.dispatch(artifactThreadsApi.endpoints.postArtifactComment.initiate({ artifactId: ART, draft: { kind: 'thread', draftId: 'd', artifactVersion: 1, anchor: { kind: 'general' }, body: 'plaintext!', mentions: [] } })).unwrap(),
      (err: any) => err?.message === ARTIFACT_COMMENTS_LOCKED_MESSAGE && err?.code === 'vault_locked',
    );
    await assert.rejects(store.dispatch(artifactThreadsApi.endpoints.submitArtifactReview.initiate({ artifactId: ART, drafts: [{ kind: 'reply', draftId: 'd', artifactVersion: 1, threadId: 'ath_1', body: 'x', mentions: [] }] })).unwrap());
    assert.equal(stub.calls.length, 0);
  } finally {
    stub.restore(); store.dispatch(heimdallApi.util.resetApiState()); restoreWindow();
  }
});

test('single comments, replies and status changes use the thread routes', async () => {
  const restoreWindow = installRequestWindow();
  const store = makeStore();
  const key = await unlockVault(store, KEY_HEX);
  const stub = stubFetch([
    (url, init) => url.pathname === `/api/v1/artifacts/${ART}/threads` && init.method === 'POST' ? { status: 201, body: { data: { thread: {}, wakes: 0 } } } : null,
    (url) => url.pathname === `/api/v1/artifacts/${ART}/threads/ath_1/replies` ? { status: 201, body: { data: {} } } : null,
    (url, init) => url.pathname === `/api/v1/artifacts/${ART}/threads/ath_1` && init.method === 'PATCH' ? { body: { data: { thread: {} } } } : null,
  ]);
  try {
    await store.dispatch(artifactThreadsApi.endpoints.postArtifactComment.initiate({ artifactId: ART, draft: { kind: 'thread', draftId: 'd', artifactVersion: 2, anchor: { kind: 'general' }, body: 'Overall good', mentions: [] } })).unwrap();
    await store.dispatch(artifactThreadsApi.endpoints.postArtifactComment.initiate({ artifactId: ART, draft: { kind: 'reply', draftId: 'r', artifactVersion: 2, threadId: 'ath_1', body: 'Agreed', mentions: [] } })).unwrap();
    await store.dispatch(artifactThreadsApi.endpoints.setArtifactThreadStatus.initiate({ artifactId: ART, threadId: 'ath_1', status: 'resolved', resolvedInVersion: 4 })).unwrap();
    const [create, reply, patch] = stub.calls;
    assert.equal(create.body.anchor_kind, 'general');
    assert.equal('anchor' in create.body, false, 'a general comment has no anchor object');
    assert.equal(await decryptVaultText(create.body.body, key), 'Overall good');
    assert.equal(reply.url, `/api/v1/artifacts/${ART}/threads/ath_1/replies`);
    assert.equal(await decryptVaultText(reply.body.body, key), 'Agreed');
    assert.deepEqual([patch.method, patch.body], ['PATCH', { status: 'resolved', resolved_in_version: 4 }]);
  } finally {
    stub.restore(); store.dispatch(heimdallApi.util.resetApiState()); await clearActiveKey(); restoreWindow();
  }
});

test('an artifact_thread resource_changed frame refreshes only that artifact\'s threads', () => {
  assert.deepEqual(artifactThreadChangedTags(ART), [{ type: 'ArtifactAnnotations', id: ART }]);
  assert.deepEqual(artifactThreadChangedTags(''), []);
});

test('drawer filters: unanchored open threads live only under Unanchored; general never unanchored', () => {
  const base = { artifactId: ART, artifactVersion: 1, anchorLocked: false, resolvedInVersion: 0, resolvedBy: '', createdByKind: 'user', createdById: 'u', createdAt: '', updatedAt: '', comments: [] };
  const threads: ThreadView[] = [
    { ...base, threadId: 'a', n: 1, status: 'open', anchor: { kind: 'general' }, anchored: true },
    { ...base, threadId: 'b', n: 2, status: 'open', anchor: { kind: 'text', exact: 'x', prefix: '', suffix: '', lineStart: 1, lineEnd: 1 }, anchored: false },
    { ...base, threadId: 'c', n: 3, status: 'open', anchor: { kind: 'text', exact: 'y', prefix: '', suffix: '', lineStart: 1, lineEnd: 1 }, anchored: null },
    { ...base, threadId: 'd', n: 4, status: 'resolved', anchor: { kind: 'text', exact: 'z', prefix: '', suffix: '', lineStart: 1, lineEnd: 1 }, anchored: false },
  ];
  assert.deepEqual(filterThreads(threads, 'open').map((t) => t.threadId), ['a', 'c']);
  assert.deepEqual(filterThreads(threads, 'unanchored').map((t) => t.threadId), ['b']);
  assert.deepEqual(filterThreads(threads, 'resolved').map((t) => t.threadId), ['d']);
});

// ---- html-bundle sandbox invariant ------------------------------------------------

test('HtmlBundlePreview keeps sandbox="allow-same-origin" without allow-scripts and adds no in-frame listeners', () => {
  const source = fs.readFileSync(new URL('../src/ui/components/HtmlBundlePreview.tsx', import.meta.url), 'utf8');
  const code = source.replace(/\/\/.*$/gm, '').replace(/\/\*[\s\S]*?\*\//g, '');
  assert.match(code, /sandbox="allow-same-origin"/);
  assert.doesNotMatch(code, /allow-scripts/);
  assert.doesNotMatch(code, /(contentDocument|contentWindow|defaultView|doc)\??\.addEventListener/, 'no listener is registered inside the frame');
  assert.match(code, /frameElementAt\(currentDoc\(\), overlay\.getBoundingClientRect\(\)/, 'picking reads the frame synchronously from the host overlay');
  assert.match(code, /artifact-viewer-html-bundle-annotate-overlay/);
  assert.match(code, /defaultView\?\.scrollBy\?\.\(/, 'the overlay scrolls the frame from the host');
});

test('host-side picking: a client point over the overlay maps into the frame viewport; html/body are never picked', () => {
  const frame = new JSDOM('<!doctype html><body><header id="top"><h1>Title</h1></header></body>').window.document;
  const h1 = frame.querySelector('h1')!;
  const seen: Array<[number, number]> = [];
  (frame as any).elementFromPoint = (x: number, y: number) => { seen.push([x, y]); return x < 0 ? frame.body : h1; };
  assert.equal(frameElementAt(frame, { left: 200, top: 120 }, 230, 150), h1);
  assert.deepEqual(seen.at(-1), [30, 30], 'translated by the overlay origin');
  assert.equal(frameElementAt(frame, { left: 200, top: 120 }, 100, 150), null, 'body is not an anchor');
  assert.equal(frameElementAt(null, { left: 0, top: 0 }, 1, 1), null, 'no loaded document: nothing');
});

test('html-bundle annotate mode: the host overlay outlines and picks a node; pins resolve; the sandbox is untouched', async () => {
  const { zip } = await import('./helpers/zipFixture.ts');
  const dom = new JSDOM('<div id="root"></div>', { url: 'http://localhost/', virtualConsole: new VirtualConsole() });
  const saved = new Map<string, PropertyDescriptor | undefined>();
  const install = (name: string, value: any) => { saved.set(name, Object.getOwnPropertyDescriptor(globalThis, name)); Object.defineProperty(globalThis, name, { value, configurable: true, writable: true }); };
  for (const [k, v] of Object.entries({ window: dom.window, document: dom.window.document, HTMLElement: dom.window.HTMLElement, Node: dom.window.Node, Element: dom.window.Element, DOMParser: dom.window.DOMParser, IS_REACT_ACT_ENVIRONMENT: true })) install(k, v);
  // jsdom loads srcDoc frames as about:blank: give the frame a same-origin about:srcdoc
  // document, as a browser would (the same technique as tests/ui_aux_dock_test.ts).
  const frameDoc = dom.window.document.implementation.createHTMLDocument();
  Object.defineProperty(frameDoc, 'URL', { value: 'about:srcdoc' });
  frameDoc.body.innerHTML = '<section id="hero"><h1>Welcome</h1><a id="cta" href="#">Buy now</a></section>';
  const cta = frameDoc.getElementById('cta')!;
  const points: Array<[number, number]> = [];
  (frameDoc as any).elementFromPoint = (x: number, y: number) => { points.push([x, y]); return cta; };
  cta.getBoundingClientRect = () => ({ left: 10, top: 20, width: 80, height: 24, right: 90, bottom: 44, x: 10, y: 20, toJSON() {} }) as any;
  Object.defineProperty(dom.window.HTMLIFrameElement.prototype, 'contentDocument', { configurable: true, get: () => frameDoc });
  const { default: HtmlBundlePreview } = await import('../src/ui/components/HtmlBundlePreview.tsx');
  const blob = new Blob([zip([
    { name: 'heimdall-artifact.json', data: '{"format_version":1,"entrypoint":"index.html"}' },
    { name: 'index.html', data: '<section id="hero"><h1>Welcome</h1><a id="cta" href="#">Buy now</a></section>' },
  ])], { type: 'application/zip' });
  const picked: any[] = [];
  const pinClicks: string[] = [];
  const resolutions: any[] = [];
  const pins = [{ threadId: 'ath_1', n: 1, state: 'open' as const, anchor: { kind: 'html_node' as const, pagePath: 'index.html', selector: '#cta', textQuote: 'Buy now' } }];
  const root = createRoot(dom.window.document.getElementById('root')!);
  const render = (annotate: boolean) => root.render(React.createElement(HtmlBundlePreview, {
    blob, locked: false, annotate, showPins: true, pins, onPickNode: (a: any) => picked.push(a), onResolve: (r: any) => resolutions.push(r), onPinClick: (id: string) => pinClicks.push(id),
  }));
  const $ = (id: string) => dom.window.document.querySelector(`[data-debug-id="${id}"]`) as HTMLElement | null;
  try {
    await act(async () => render(true));
    for (let i = 0; i < 10 && !$('artifact-viewer-html-bundle-frame'); i++) await act(async () => { await new Promise((r) => setTimeout(r, 10)); });
    const frame = $('artifact-viewer-html-bundle-frame')!;
    assert.equal(frame.getAttribute('sandbox'), 'allow-same-origin', 'annotate mode never relaxes the sandbox');
    await act(async () => { frame.dispatchEvent(new dom.window.Event('load')); });
    await act(async () => { await new Promise((r) => setTimeout(r, 200)); });
    assert.deepEqual(resolutions.at(-1), { ath_1: true }, 'the pin\'s selector resolves in the loaded page');
    assert.ok($('artifact-viewer-html-bundle-pin-1'), 'a numbered pin is drawn over the element');

    const overlay = $('artifact-viewer-html-bundle-annotate-overlay')!;
    overlay.getBoundingClientRect = () => ({ left: 100, top: 50, width: 800, height: 600, right: 900, bottom: 650, x: 100, y: 50, toJSON() {} }) as any;
    await act(async () => { overlay.dispatchEvent(new dom.window.MouseEvent('pointermove', { bubbles: true, clientX: 130, clientY: 80 })); });
    assert.deepEqual(points.at(-1), [30, 30], 'host point -> frame viewport');
    const hover = $('artifact-viewer-html-bundle-hover-box')!;
    assert.equal(hover.style.left, '10px');
    assert.equal(hover.style.width, '80px');
    await act(async () => { overlay.click(); });
    assert.equal(picked.length, 1);
    assert.equal(picked[0].kind, 'html_node');
    assert.equal(picked[0].selector, '#cta');
    assert.equal(picked[0].pagePath, 'index.html');
    assert.equal(picked[0].textQuote, 'Buy now');

    // Existing pins sit above the overlay: in annotate mode a pin opens its thread, not a pick.
    const pinsLayer = $('artifact-viewer-html-bundle-pins')!;
    assert.match(pinsLayer.className, /z-\[2\]/);
    assert.match(overlay.className, /z-\[1\]/);
    await act(async () => { $('artifact-viewer-html-bundle-pin-1')!.click(); });
    assert.deepEqual(pinClicks, ['ath_1']);
    assert.equal(picked.length, 1, 'a pin click is not a pick');

    await act(async () => render(false));
    assert.equal($('artifact-viewer-html-bundle-annotate-overlay'), null, 'outside annotate mode the page is interactive again');
    assert.equal($('artifact-viewer-html-bundle-hover-box'), null, 'the outline goes with annotate mode');
  } finally {
    await act(async () => root.unmount());
    delete (dom.window.HTMLIFrameElement.prototype as any).contentDocument;
    dom.window.close();
    for (const [name, descriptor] of saved) { if (descriptor) Object.defineProperty(globalThis, name, descriptor); else delete (globalThis as any)[name]; }
  }
});

test('image/video: dragging on the annotate layer reports a normalized box; pins number the threads', async () => {
  const dom = new JSDOM('<div id="root"></div>', { url: 'http://localhost/' });
  const saved = { window: (globalThis as any).window, document: (globalThis as any).document };
  Object.assign(globalThis, { window: dom.window, document: dom.window.document, IS_REACT_ACT_ENVIRONMENT: true });
  const { BboxAnnotator } = await import('../src/ui/components/artifacts/ArtifactAnnotationOverlay.tsx');
  const root = createRoot(dom.window.document.getElementById('root')!);
  const boxes: any[] = [];
  const clicked: string[] = [];
  const pins = [
    { threadId: 'ath_1', n: 1, state: 'open' as const, anchor: { kind: 'video_bbox' as const, bbox: { x: 0.1, y: 0.1, w: 0.2, h: 0.2 }, timestampMs: 5000 } },
    { threadId: 'ath_2', n: 2, state: 'resolved' as const, anchor: { kind: 'video_bbox' as const, bbox: { x: 0.5, y: 0.5, w: 0.2, h: 0.2 }, timestampMs: 60_000 } },
  ];
  const render = (annotate: boolean) => root.render(React.createElement(BboxAnnotator, {
    kind: 'video', debugPrefix: 't', annotate, showPins: true, pins, activeThreadId: '', currentMs: 5200,
    onCreate: (b: any) => boxes.push(b), onPinClick: (id: string) => clicked.push(id), children: React.createElement('div', { style: { width: 400, height: 200 } }),
  }));
  try {
    await act(async () => render(true));
    const layer = dom.window.document.querySelector('[data-debug-id="t-annotate-layer"]') as HTMLElement;
    layer.getBoundingClientRect = () => ({ left: 0, top: 0, width: 400, height: 200, right: 400, bottom: 200, x: 0, y: 0, toJSON() {} }) as any;
    const fire = (type: string, x: number, y: number) => layer.dispatchEvent(new dom.window.MouseEvent(type, { bubbles: true, clientX: x, clientY: y, button: 0 }));
    await act(async () => { fire('pointerdown', 40, 20); fire('pointermove', 140, 120); });
    assert.ok(dom.window.document.querySelector('[data-debug-id="t-draft-box"]'), 'the box is drawn while dragging');
    await act(async () => { fire('pointerup', 240, 120); });
    assert.deepEqual(boxes, [{ x: 0.1, y: 0.1, w: 0.5, h: 0.5 }]);
    assert.ok(dom.window.document.querySelector('[data-debug-id="t-pin-1"]'), 'the pin near the current time shows');
    assert.equal(dom.window.document.querySelector('[data-debug-id="t-pin-2"]'), null, 'a pin at another time is hidden');
    await act(async () => { (dom.window.document.querySelector('[data-debug-id="t-pin-1"]') as HTMLElement).click(); });
    assert.deepEqual(clicked, ['ath_1']);
    await act(async () => render(false));
    assert.equal(layer.getAttribute('data-annotating'), 'false');
    assert.match(layer.className, /pointer-events-none/, 'outside annotate mode the media keeps its own controls');
  } finally {
    await act(async () => root.unmount());
    dom.window.close();
    Object.assign(globalThis, saved);
  }
});

// ---- The viewer -------------------------------------------------------------------

function setTextareaValue(dom: JSDOM, el: HTMLTextAreaElement, value: string) {
  const setter = Object.getOwnPropertyDescriptor(dom.window.HTMLTextAreaElement.prototype, 'value')!.set!;
  setter.call(el, value);
  el.setSelectionRange?.(value.length, value.length);
  el.dispatchEvent(new dom.window.Event('input', { bubbles: true }));
}

const MARKDOWN = '# Plan\n\nThe rollout starts with a pilot group.\n\nRisks are low.';

async function mountViewer(props: Record<string, unknown> = {}, threads: (key: any) => Promise<any[]> = async () => []) {
  const dom = new JSDOM('<div id="root"></div>', { url: 'http://localhost/#/library' });
  (dom.window as any).matchMedia = () => ({ matches: false, addEventListener() {}, removeEventListener() {}, addListener() {}, removeListener() {} });
  const saved = new Map<string, PropertyDescriptor | undefined>();
  const install = (name: string, value: any) => { saved.set(name, Object.getOwnPropertyDescriptor(globalThis, name)); Object.defineProperty(globalThis, name, { value, configurable: true, writable: true }); };
  for (const [k, v] of Object.entries({ window: dom.window, document: dom.window.document, HTMLElement: dom.window.HTMLElement, Node: dom.window.Node,
    Element: dom.window.Element, navigator: dom.window.navigator, IS_REACT_ACT_ENVIRONMENT: true })) install(k, v);
  const store = makeStore();
  const key = await unlockVault(store, KEY_HEX);
  const sealed = await encryptVaultText(MARKDOWN, key);
  const threadRows = await threads(key);
  const stub = stubFetch([
    (url) => url.pathname === `/api/v1/artifacts/${ART}` ? { body: { data: { artifact_id: ART, name: 'plan.md', kind: 'markdown', mime: 'text/markdown', current_version: 3, version_count: 3, chain_id: 'chain_1' } } } : null,
    (url) => url.pathname === `/api/v1/artifacts/${ART}/versions` ? { body: { data: [], page: { has_more: false } } } : null,
    (url) => url.pathname === `/api/v1/artifacts/${ART}/content` ? { body: sealed, contentType: 'text/markdown' } : null,
    (url) => url.pathname === `/api/v1/artifacts/${ART}/threads` ? { body: { data: { threads: threadRows } } } : null,
    (url, init) => url.pathname === `/api/v1/artifacts/${ART}/review-batch` && init.method === 'POST' ? { status: 201, body: { data: { wakes: 1, comment_ids: ['acmt_new'] } } } : null,
    (url) => url.pathname.endsWith('/agents/live') ? { body: { projects: [{ project_id: 'p1', name: 'P1', chains: [{ chain_id: 'chain_1', title: 'Chain', live_agents: [{ agent_instance_id: 'inst_worker', display_name: 'worker' }] }] }] } } : null,
  ]);
  const root = createRoot(dom.window.document.getElementById('root')!);
  const changes: Array<number | null> = [];
  await act(async () => root.render(React.createElement(Provider, { store, children:
    React.createElement(ArtifactViewer, { artifactId: ART, daemonUrl: HUB, clientToken: 'tok', embedded: true, onVersionChange: (v: number | null) => changes.push(v), ...props }) })));
  const settle = async (n = 6) => { for (let i = 0; i < n; i++) await act(async () => { await new Promise((r) => setTimeout(r, 10)); }); };
  await settle();
  const $ = (id: string) => dom.window.document.querySelector(`[data-debug-id="${id}"]`) as HTMLElement | null;
  const cleanup = async () => {
    await act(async () => { root.unmount(); store.dispatch(heimdallApi.util.resetApiState()); });
    stub.restore(); await clearActiveKey(); dom.window.close();
    for (const [name, descriptor] of saved) { if (descriptor) Object.defineProperty(globalThis, name, descriptor); else delete (globalThis as any)[name]; }
  };
  // Unmount the viewer and mount a fresh one (closing and reopening it).
  const remount = async (next: Record<string, unknown> = {}) => {
    await act(async () => root.render(React.createElement(Provider, { store, children: React.createElement('div', null) })));
    await act(async () => root.render(React.createElement(Provider, { store, children:
      React.createElement(ArtifactViewer, { artifactId: ART, daemonUrl: HUB, clientToken: 'tok', embedded: true, ...props, ...next }) })));
    await settle();
  };
  return { dom, $, calls: stub.calls, changes, key, settle, cleanup, remount };
}

test('viewer (embedded): IconButton toggles for commenting and the comments drawer, with an open-count badge', async () => {
  const v = await mountViewer({}, async (key) => [
    await threadRow(key, 'ath_1', 3, 'general', {}, 'Looks good overall'),
    await threadRow(key, 'ath_2', 1, 'text', { text_quote: await encryptVaultText('a sentence that was deleted in v2', key), line_start: 7 }, 'Old remark'),
  ]);
  try {
    const mode = v.$('artifact-viewer-embedded-comment-mode-btn')!;
    const drawerBtn = v.$('artifact-viewer-embedded-comments-btn')!;
    assert.equal(mode.tagName, 'BUTTON');
    assert.equal(mode.getAttribute('aria-pressed'), 'false');
    assert.equal(mode.getAttribute('aria-label'), 'Enable commenting');
    assert.match(mode.className, /h-11 w-11/, '44px touch target');
    assert.equal(drawerBtn.getAttribute('aria-label'), 'Comments, 2 open');
    assert.equal(v.$('artifact-viewer-embedded-comments-count')?.textContent, '2');

    await act(async () => { mode.click(); });
    assert.equal(mode.getAttribute('aria-pressed'), 'true');
    assert.match(mode.className, /text-accent/);
    assert.match(mode.className, /bg-accent-soft/);
    assert.match(v.$('artifact-viewer-comment-mode-hint')?.textContent || '', /select text to comment/);
    assert.equal(v.$('artifact-viewer-text-layer')?.getAttribute('data-annotating'), 'true');

    await act(async () => { drawerBtn.click(); });
    await v.settle(3);
    assert.equal(drawerBtn.getAttribute('aria-pressed'), 'true');
    const drawer = v.$('artifact-thread-drawer')!;
    assert.ok(drawer);
    assert.match(v.$('artifact-thread-filter-open')?.textContent || '', /Open\s*1/);
    assert.match(v.$('artifact-thread-filter-unanchored')?.textContent || '', /Unanchored\s*1/, 'the deleted quote no longer anchors on v3');
    assert.match(v.$('artifact-comment-acmt_ath_1')?.textContent || '', /Looks good overall/);

    await act(async () => { v.$('artifact-thread-filter-unanchored')!.click(); });
    assert.match(v.$('artifact-thread-unanchored-ath_2')?.textContent || '', /Unanchored \(from v1\)/);
    await act(async () => { v.$('artifact-thread-jump-ath_2')!.click(); });
    assert.equal(v.changes.at(-1), 1, 'one click shows the version the comment was made on');
  } finally {
    await v.cleanup();
  }
});

test('viewer: select text -> comment with an @mention -> staged -> "Send 1 comment" posts one sealed review batch', async () => {
  const v = await mountViewer({ embedded: false, onClose: () => {} });
  try {
    // Full page: the controls live in the DocumentViewerHeader.
    const header = v.$('artifact-viewer-header')!;
    assert.ok(header.querySelector('[data-debug-id="artifact-viewer-comment-mode-btn"]'));
    assert.ok(header.querySelector('[data-debug-id="artifact-viewer-comments-btn"]'));
    await act(async () => { v.$('artifact-viewer-comment-mode-btn')!.click(); });
    await v.settle(3);

    const preview = v.$('artifact-viewer-markdown-preview')!;
    const doc = v.dom.window.document;
    const walker = doc.createTreeWalker(preview, 4);
    let node: Text | null = null;
    for (let n = walker.nextNode(); n; n = walker.nextNode()) if ((n as Text).data.includes('pilot group')) { node = n as Text; break; }
    assert.ok(node, 'rendered text found');
    const range = doc.createRange();
    const at = node!.data.indexOf('pilot group');
    range.setStart(node!, at);
    range.setEnd(node!, at + 'pilot group'.length);
    const sel = v.dom.window.getSelection()!;
    sel.removeAllRanges();
    sel.addRange(range);
    await act(async () => { v.$('artifact-viewer-text-layer')!.dispatchEvent(new v.dom.window.MouseEvent('mouseup', { bubbles: true })); });
    await act(async () => { v.$('artifact-viewer-selection-comment-btn')!.click(); });

    const card = v.$('artifact-pending-comment')!;
    assert.match(card.textContent || '', /Line 3/);
    assert.match(card.textContent || '', /pilot group/);
    await v.settle(3); // agents for @mentions
    const input = v.$('artifact-pending-comment-input') as HTMLTextAreaElement;
    await act(async () => { setTextareaValue(v.dom, input, 'Widen this, @inst'); });
    assert.ok(v.$('artifact-pending-comment-input-mention-popup'), 'the shared AtMentionPopup opens');
    assert.ok(v.$('artifact-pending-comment-input-mention-item-inst_worker'));
    await act(async () => { input.dispatchEvent(new v.dom.window.KeyboardEvent('keydown', { key: 'Enter', bubbles: true })); });
    assert.equal(input.value, 'Widen this, @inst_worker ');
    await act(async () => { setTextareaValue(v.dom, input, 'Widen this, @inst_worker please'); });
    const submit = v.$('artifact-pending-comment-submit-btn')!;
    assert.equal(submit.textContent, 'Add to review', 'batched review is the default');
    await act(async () => { submit.click(); });
    await v.settle(2);
    assert.equal(v.$('artifact-pending-comment'), null);
    assert.equal(v.calls.filter((c) => c.method === 'POST').length, 0, 'staged, not sent');
    assert.ok(v.$('artifact-thread-drawer'), 'the drawer opens on the staged review');

    const send = v.$('artifact-review-send-btn')!;
    assert.equal(send.textContent, 'Send 1 comment');
    await act(async () => { send.click(); });
    await v.settle(4);
    const posts = v.calls.filter((c) => c.method === 'POST');
    assert.equal(posts.length, 1);
    assert.equal(posts[0].url, `/api/v1/artifacts/${ART}/review-batch`);
    assert.ok(!posts[0].raw.includes('Widen this') && !posts[0].raw.includes('pilot group'), 'no plaintext prose or quote reaches the Hub');
    const thread = posts[0].body.threads[0];
    assert.equal(thread.artifact_version, 3);
    assert.equal(thread.anchor_kind, 'text');
    assert.equal(thread.anchor.line_start, 3, 'lines refer to the Markdown source');
    assert.equal(await decryptVaultText(thread.anchor.text_quote, v.key), 'pilot group');
    assert.equal(await decryptVaultText(thread.body, v.key), 'Widen this, @inst_worker please');
    assert.deepEqual(thread.mentions, [{ kind: 'instance', id: 'inst_worker' }]);
    assert.match(v.$('artifact-review-notice')?.textContent || '', /Sent 1 comment; 1 agent notified/);
    assert.equal(v.$('artifact-review-send-btn'), null);
  } finally {
    await v.cleanup();
  }
});

async function selectAndComment(v: Awaited<ReturnType<typeof mountViewer>>, phrase: string) {
  const preview = v.$('artifact-viewer-markdown-preview')!;
  const doc = v.dom.window.document;
  const walker = doc.createTreeWalker(preview, 4);
  let node: Text | null = null;
  for (let n = walker.nextNode(); n; n = walker.nextNode()) if ((n as Text).data.includes(phrase)) { node = n as Text; break; }
  const range = doc.createRange();
  const at = node!.data.indexOf(phrase);
  range.setStart(node!, at);
  range.setEnd(node!, at + phrase.length);
  const sel = v.dom.window.getSelection()!;
  sel.removeAllRanges();
  sel.addRange(range);
  await act(async () => { v.$('artifact-viewer-text-layer')!.dispatchEvent(new v.dom.window.MouseEvent('mouseup', { bubbles: true })); });
  const button = v.$('artifact-viewer-selection-comment-btn')!;
  assert.match(button.className, /min-h-11/, 'the touch-only entry point is a 44px target');
  await act(async () => { button.click(); });
}

const escape = (v: Awaited<ReturnType<typeof mountViewer>>, el: HTMLElement) =>
  act(async () => { el.dispatchEvent(new v.dom.window.KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true })); });

test('viewer: written comments are never dropped silently: discard asks, Escape peels layers in the pane, staged work survives close', async () => {
  const v = await mountViewer({}, async (key) => [await threadRow(key, 'ath_1', 3, 'general', {}, 'Earlier note')]);
  try {
    const mode = v.$('artifact-viewer-embedded-comment-mode-btn')!;
    await act(async () => { mode.click(); });
    await selectAndComment(v, 'Risks are low');
    const input = () => v.$('artifact-pending-comment-input') as HTMLTextAreaElement;
    await act(async () => { setTextareaValue(v.dom, input(), 'Quantify the risks'); });

    // Escape (embedded: no window handler) asks before dropping written text.
    await escape(v, input());
    assert.ok(v.$('artifact-pending-comment-confirm'), 'discarding written text asks first');
    assert.equal(document.activeElement, v.$('artifact-pending-comment-keep-btn'), 'focus lands on the safe choice');
    await act(async () => { v.$('artifact-pending-comment-keep-btn')!.click(); });
    assert.equal(v.$('artifact-pending-comment-confirm'), null);
    assert.equal(input().value, 'Quantify the risks', 'keep editing keeps the text');
    await act(async () => { v.$('artifact-pending-comment-discard-btn')!.click(); });
    await act(async () => { v.$('artifact-pending-comment-confirm-discard-btn')!.click(); });
    assert.equal(v.$('artifact-pending-comment'), null, 'discarded only after confirming');

    // An empty comment is dropped at once; Escape then leaves commenting mode in the pane.
    await selectAndComment(v, 'Risks are low');
    await escape(v, input());
    assert.equal(v.$('artifact-pending-comment'), null);
    await escape(v, v.$('artifact-viewer-text-layer')!);
    assert.equal(mode.getAttribute('aria-pressed'), 'false', 'Escape leaves commenting mode in the embedded pane');

    // Stage one comment, start another, then close and reopen the viewer.
    await act(async () => { mode.click(); });
    await selectAndComment(v, 'pilot group');
    await act(async () => { setTextareaValue(v.dom, input(), 'Name the pilot group'); });
    await act(async () => { v.$('artifact-pending-comment-submit-btn')!.click(); });
    await v.settle(2);
    await selectAndComment(v, 'Risks are low');
    await act(async () => { setTextareaValue(v.dom, input(), 'Half-written thought'); });
    await v.remount();
    const drawerBtn = v.$('artifact-viewer-embedded-comments-btn')!;
    assert.equal(drawerBtn.getAttribute('aria-label'), 'Comments, 1 open, 1 staged, not sent', 'restored staged work is announced');
    assert.ok(v.$('artifact-viewer-embedded-comments-staged-dot'));
    assert.equal(input().value, 'Half-written thought', 'the comment being written survives close');
    await act(async () => { drawerBtn.click(); });
    await v.settle(2);
    assert.equal(v.$('artifact-review-send-btn')?.textContent, 'Send 1 comment');
    const remove = v.dom.window.document.querySelector('[data-debug-id^="artifact-review-draft-remove-"]') as HTMLElement;
    assert.match(remove.className, /h-11 w-11/, 'staged-comment remove is a 44px target');
    // Thread number badges are neutral; gold only marks the selected thread.
    const badge = v.$('artifact-thread-select-ath_1')!.querySelector('span[aria-hidden="true"]')!;
    assert.doesNotMatch(badge.className, /bg-accent/);
    await act(async () => { v.$('artifact-thread-select-ath_1')!.click(); });
    assert.match(v.$('artifact-thread-select-ath_1')!.querySelector('span[aria-hidden="true"]')!.className, /bg-accent/);
    assert.equal(v.calls.filter((c) => c.method === 'POST').length, 0, 'nothing was sent along the way');
  } finally {
    await v.cleanup();
  }
});

test('comment sessions: memory-only, per artifact, LRU-bounded, and empty ones are dropped', async () => {
  const { readCommentSession, writeCommentSession, clearCommentSessions, commentSessionCount, COMMENT_SESSIONS_MAX } = await import('../src/ui/utils/artifactCommentDrafts.ts');
  clearCommentSessions();
  writeCommentSession('art_a', { drafts: [], pending: null, general: 'hello' });
  assert.equal(readCommentSession('art_a').general, 'hello');
  writeCommentSession('art_a', { drafts: [], pending: null, general: '  ' });
  assert.equal(commentSessionCount(), 0, 'an empty session is not kept');
  for (let i = 0; i < COMMENT_SESSIONS_MAX + 5; i++) writeCommentSession(`art_${i}`, { drafts: [], pending: null, general: 'x' });
  assert.equal(commentSessionCount(), COMMENT_SESSIONS_MAX);
  assert.equal(readCommentSession('art_0').general, '', 'the oldest is evicted');
  clearCommentSessions();
  assert.equal(commentSessionCount(), 0);
  const src = fs.readFileSync(new URL('../src/ui/utils/artifactCommentDrafts.ts', import.meta.url), 'utf8').replace(/\/\/.*$/gm, '');
  assert.doesNotMatch(src, /localStorage|sessionStorage|indexedDB/, 'plaintext drafts never rest in browser storage');
});
