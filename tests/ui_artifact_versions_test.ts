// Artifact versioning in the UI (REQ-ART-U1/U2, REQ-ART-V5): `artifact://<id>@vN`
// links and `?v=N` routes, the /api/v1 version endpoints with client-side vault
// sealing, WebSocket invalidation, the line diff, and the ArtifactViewer switcher,
// historical banner, confirmed restore and Compare view.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_artifact_versions_test.ts
import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import React, { act } from 'react';
import { JSDOM } from 'jsdom';
import { createRoot } from 'react-dom/client';
import { renderToStaticMarkup } from 'react-dom/server';
import { Provider } from 'react-redux';
import { configureStore } from '@reduxjs/toolkit';
import { heimdallApi } from '../src/ui/api/heimdallApi.ts';
import vault from '../src/ui/store/vaultSlice.ts';
import { unlockVault, clearActiveKey } from './helpers/vaultEndpointHarness.ts';
import { encryptVaultText, decryptVaultText, isVaultArmored, base64ToBytes } from '../src/ui/utils/vaultContent.ts';
import {
  artifactRefFromPageUrl,
  artifactRefFromText,
  artifactRefFromUri,
  artifactIdFromUri,
  renderMarkdown,
} from '../src/ui/components/markdownRender.ts';
import { artifactPageHash, artifactUri, artifactVersionFromSearch, parseArtifactVersion } from '../src/ui/utils/artifactRef.ts';
import { artifactRefFromRoute } from '../src/ui/utils/artifactPage.ts';
import { auxTabId, createAuxTab } from '../src/ui/store/auxTabId.ts';
import { artifactsApi, artifactContentTag, loadArtifactVersions } from '../src/ui/api/endpoints/artifacts.ts';
import { artifactChangedTags } from '../src/ui/api/wsInvalidation.ts';
import { diffTexts, normalizeJsonForDiff, DIFF_MAX_LINES } from '../src/ui/utils/textDiff.ts';
import { versionConflictOf, normalizeArtifactVersion } from '../src/ui/utils/artifactVersions.ts';
import { ArtifactDiffView } from '../src/ui/components/artifacts/ArtifactVersionControls.tsx';
import ArtifactViewer from '../src/ui/components/ArtifactViewer.tsx';

const ART = 'art_18ecc1223626f74d';
const KEY_HEX = '5a'.repeat(32);
const HUB = 'http://hub.test';

// ---- @vN references -------------------------------------------------------------

test('artifact://<id>@vN pins a version; bare links stay latest; malformed suffixes never pin or link', () => {
  assert.deepEqual(artifactRefFromUri(`artifact://${ART}`), { artifactId: ART, versionNo: null });
  assert.deepEqual(artifactRefFromUri(`artifact://${ART}@v3`), { artifactId: ART, versionNo: 3 });
  assert.deepEqual(artifactRefFromUri(` artifact://${ART}@V12 `), { artifactId: ART, versionNo: 12 });
  assert.equal(artifactIdFromUri(`artifact://${ART}@v3`), ART, 'id helpers keep working on pinned links');
  for (const bad of ['@v0', '@v01', '@v', '@vx', '@3', '@v1234567890', '@v-1', '@v1.5']) {
    assert.equal(artifactRefFromUri(`artifact://${ART}${bad}`), null, bad);
  }
  assert.deepEqual(artifactRefFromText(`${ART}@v2`), { artifactId: ART, versionNo: 2 }, 'ham-ctl id@vN form');
  assert.deepEqual(artifactRefFromText(ART), { artifactId: ART, versionNo: null });

  assert.deepEqual(artifactRefFromPageUrl(`#/library/artifacts/${ART}?v=4`), { artifactId: ART, versionNo: 4 });
  assert.deepEqual(artifactRefFromPageUrl(`https://hub.test/#/library/artifacts/${ART}?x=1&v=5`), { artifactId: ART, versionNo: 5 });
  assert.deepEqual(artifactRefFromPageUrl(`https://hub.test/library/artifacts/${ART}/`), { artifactId: ART, versionNo: null });
  assert.deepEqual(artifactRefFromPageUrl(`#/library/artifacts/${ART}?v=0`), { artifactId: ART, versionNo: null }, 'invalid ?v is latest');

  assert.equal(parseArtifactVersion('v7'), 7);
  assert.equal(parseArtifactVersion(7), 7);
  for (const bad of [0, -1, 1.5, '', '07', 'latest', null, undefined, Number.NaN, 1e12]) assert.equal(parseArtifactVersion(bad as any), null, String(bad));
  assert.equal(artifactVersionFromSearch('?v=9'), 9);
  assert.equal(artifactVersionFromSearch(''), null);
  assert.equal(artifactUri({ artifactId: ART, versionNo: 2 }), `artifact://${ART}@v2`);
  assert.equal(artifactUri({ artifactId: ART, versionNo: null }), `artifact://${ART}`);
  assert.equal(artifactPageHash({ artifactId: ART, versionNo: 2 }), `#/library/artifacts/${ART}?v=2`);
});

test('rendered Markdown links a pinned reference to that version with a visible vN badge', () => {
  const html = renderMarkdown(`Latest artifact://${ART}, pinned artifact://${ART}@v3, [spec](artifact://${ART}@v2), bare ${ART}@v4, page #/library/artifacts/${ART}?v=5 and code \`artifact://${ART}@v6\`.`);
  const doc = new JSDOM(`<div>${html}</div>`).window.document;
  const links = Array.from(doc.querySelectorAll('a[data-artifact-id]')) as HTMLAnchorElement[];
  const byVersion = (v: string | null) => links.filter((a) => a.getAttribute('data-artifact-version') === v);
  assert.equal(byVersion(null).length, 1, 'the bare link stays unpinned');
  assert.equal(byVersion(null)[0].getAttribute('href'), `#/library/artifacts/${ART}`);
  const v3 = byVersion('3')[0];
  assert.equal(v3.getAttribute('href'), `#/library/artifacts/${ART}?v=3`);
  assert.equal(v3.getAttribute('data-debug-id'), `artifact-link-${ART}-v3`);
  assert.equal(v3.querySelector('[data-artifact-version-badge]')?.textContent, 'v3');
  assert.match(byVersion('2')[0].textContent || '', /spec/);
  assert.equal(byVersion('4').length, 1, 'bare id@vN');
  assert.equal(byVersion('6')[0]?.getAttribute('data-debug-id'), `artifact-link-${ART}-v6-code`);

  const bad = renderMarkdown(`not a version artifact://${ART}@v0 here`);
  assert.equal(new JSDOM(`<div>${bad}</div>`).window.document.querySelectorAll('a[data-artifact-id]').length, 0, '@v0 never opens "latest" by accident');
});

test('the artifact page route and the aux tab carry the pinned version', () => {
  assert.deepEqual(artifactRefFromRoute(`/library/artifacts/${ART}`, '?v=3'), { artifactId: ART, versionNo: 3 });
  assert.deepEqual(artifactRefFromRoute(`/library/artifacts/${ART}`, ''), { artifactId: ART, versionNo: null });
  assert.equal(artifactRefFromRoute('/library', '?v=3'), null);

  const pinned = createAuxTab({ type: 'artifact', artifactId: ART, versionNo: 3 });
  const latest = createAuxTab({ type: 'artifact', artifactId: ART });
  assert.equal(pinned.id, latest.id, 'one tab per artifact; the version is not part of the id');
  assert.equal(auxTabId(pinned.content), `artifact__${ART}`);
  assert.equal((pinned.content as any).versionNo, 3);
  assert.equal((latest.content as any).versionNo, null, 'explicit null so a merge over a pinned tab unpins it');
  assert.equal((createAuxTab({ type: 'artifact', artifactId: ART, versionNo: 0 as any }).content as any).versionNo, null);
});

test('openArtifactPage / replaceArtifactPageVersion write ?v=N and keep the back marker', async () => {
  const dom = new JSDOM('', { url: 'http://localhost/#/conversations/c1' });
  const prev = { window: (globalThis as any).window };
  (globalThis as any).window = dom.window;
  try {
    const { openArtifactPage, replaceArtifactPageVersion, handleArtifactPageLink } = await import('../src/ui/utils/artifactPage.ts');
    openArtifactPage(ART, 2);
    assert.equal(dom.window.location.hash, `#/library/artifacts/${ART}?v=2`);
    assert.equal(dom.window.history.state?.artifactPageBack, true);
    const length = dom.window.history.length;
    replaceArtifactPageVersion(ART, null);
    assert.equal(dom.window.location.hash, `#/library/artifacts/${ART}`);
    assert.equal(dom.window.history.length, length, 'switching versions replaces, so Back leaves the page');
    assert.equal(dom.window.history.state?.artifactPageBack, true);

    const a = dom.window.document.createElement('a');
    a.setAttribute('href', `#/library/artifacts/${ART}?v=7`);
    dom.window.document.body.appendChild(a);
    const event = new dom.window.MouseEvent('click', { bubbles: true, cancelable: true, button: 0 });
    Object.defineProperty(event, 'target', { value: a });
    handleArtifactPageLink(event as any);
    assert.equal(event.defaultPrevented, true);
    assert.equal(dom.window.location.hash, `#/library/artifacts/${ART}?v=7`);
  } finally {
    (globalThis as any).window = prev.window;
    dom.window.close();
  }
});

// ---- API: /api/v1 version routes with vault sealing ----------------------------

type Route = (url: URL, init: any) => { status?: number; body: any; contentType?: string } | null;

function stubFetch(routes: Route[]) {
  const calls: Array<{ method: string; url: string; body: any }> = [];
  const previous = globalThis.fetch;
  globalThis.fetch = (async (input: any, init: any = {}) => {
    const url = new URL(String(input?.url ?? input));
    let body: any = init?.body;
    if (typeof body === 'string') { try { body = JSON.parse(body); } catch { /* raw */ } }
    calls.push({ method: String(init?.method || 'GET').toUpperCase(), url: url.pathname + url.search, body });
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

function makeStore() {
  const session = { clientToken: 'tok', daemonUrl: HUB };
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

async function versionRow(no: number, summary: string, key: any, extra: Record<string, unknown> = {}) {
  return {
    artifact_id: ART, version_no: no, link: `artifact://${ART}@v${no}`, size_bytes: 10, sha256: `h${no}`,
    mime: 'text/markdown', content_type: 'text/markdown', ext: '.md',
    change_summary: summary ? await encryptVaultText(summary, key) : '',
    author_kind: 'user', author_id: 'u1', author_instance_id: '', created_at: `2026-12-1${no}T10:00:00Z`, rollback_of: 0, ...extra,
  };
}

test('fetchArtifactVersions pages GET /api/v1/artifacts/:id/versions and decrypts each change_summary', async () => {
  const restoreWindow = installRequestWindow();
  const store = makeStore();
  const key = await unlockVault(store, KEY_HEX);
  const page1 = [await versionRow(3, 'Tighten the intro', key), await versionRow(2, 'Add risks', key)];
  const page2 = [await versionRow(1, '', key)];
  const { calls, restore } = stubFetch([
    (url) => url.pathname === `/api/v1/artifacts/${ART}/versions` && !url.searchParams.get('before')
      ? { body: { data: page1, page: { limit: 200, next_cursor: '2', has_more: true } } } : null,
    (url) => url.pathname === `/api/v1/artifacts/${ART}/versions` && url.searchParams.get('before') === '2'
      ? { body: { data: page2, page: { limit: 200, next_cursor: null, has_more: false } } } : null,
  ]);
  try {
    const result = await store.dispatch(artifactsApi.endpoints.fetchArtifactVersions.initiate({ artifactId: ART })).unwrap();
    assert.deepEqual(calls.map((c) => c.url), [
      `/api/v1/artifacts/${ART}/versions?limit=200`,
      `/api/v1/artifacts/${ART}/versions?before=2&limit=200`,
    ]);
    assert.deepEqual(result.versions.map((v: any) => v.versionNo), [3, 2, 1]);
    assert.equal(result.versions[0].changeSummary, 'Tighten the intro');
    assert.equal(result.versions[1].changeSummary, 'Add risks');
    assert.equal(result.versions[0].summaryLocked, false);
    assert.equal(result.versions[0].link, `artifact://${ART}@v3`);
    assert.equal(result.truncated, false);
  } finally {
    restore(); store.dispatch(heimdallApi.util.resetApiState()); await clearActiveKey(); restoreWindow();
  }
});

test('a sealed change_summary this device cannot open is reported locked, never shown as ciphertext', async () => {
  const store = makeStore();
  const key = await unlockVault(store, KEY_HEX);
  const sealed = await versionRow(2, 'secret plan', key);
  await clearActiveKey();
  const result = await loadArtifactVersions(async () => ({ data: [sealed], page: { has_more: false } }), ART, null);
  assert.equal(result.versions[0].summaryLocked, true);
  assert.equal(result.versions[0].changeSummary, '');
  const wrong = await loadArtifactVersions(async () => ({ data: [sealed], page: { has_more: false } }), ART, async () => { throw new Error('bad key'); });
  assert.equal(wrong.versions[0].summaryLocked, true);
  assert.ok(!JSON.stringify(wrong).includes('vault:v2:'), 'no armored text survives');
});

test('version listing stops at the fetch limit and never loops on a repeated cursor', async () => {
  let pages = 0;
  const rows = (from: number) => Array.from({ length: 200 }, (_, i) => ({ artifact_id: ART, version_no: from - i, created_at: '' }));
  const result = await loadArtifactVersions(async (before) => {
    pages++;
    const from = before ? Number(before) - 1 : 5000;
    return { data: rows(from), page: { has_more: true, next_cursor: String(from - 199) } };
  }, ART, null);
  assert.equal(pages, 5);
  assert.equal(result.versions.length, 1000);
  assert.equal(result.truncated, true);

  let calls = 0;
  await loadArtifactVersions(async () => { calls++; return { data: rows(10).slice(0, 2), page: { has_more: true, next_cursor: '9' } }; }, ART, null)
    .then(() => assert.ok(calls <= 2, 'a cursor that does not move ends the loop'));
});

test('rollbackArtifact POSTs /api/v1/artifacts/:id/rollback with base_version and a sealed summary', async () => {
  const restoreWindow = installRequestWindow();
  const store = makeStore();
  const key = await unlockVault(store, KEY_HEX);
  const { calls, restore } = stubFetch([
    (url, init) => url.pathname === `/api/v1/artifacts/${ART}/rollback` && init.method === 'POST'
      ? { status: 201, body: { data: { artifact: { artifact_id: ART, name: 'n', current_version: 4 }, version: { artifact_id: ART, version_no: 4, rollback_of: 2 } } } } : null,
  ]);
  try {
    const out = await store.dispatch(artifactsApi.endpoints.rollbackArtifact.initiate({ artifactId: ART, targetVersion: 2, baseVersion: 3, changeSummary: 'Restored from v2' })).unwrap();
    const call = calls.find((c) => c.url === `/api/v1/artifacts/${ART}/rollback`)!;
    assert.equal(call.method, 'POST');
    assert.equal(call.body.target_version, 2);
    assert.equal(call.body.base_version, 3);
    assert.ok(isVaultArmored(call.body.change_summary), 'the summary leaves the browser sealed');
    assert.equal(await decryptVaultText(call.body.change_summary, key), 'Restored from v2');
    assert.equal(out.version.versionNo, 4);
    assert.equal(out.version.rollbackOf, 2);
    assert.ok(!calls.some((c) => c.url.startsWith('/artifacts/')), 'no legacy unserved /artifacts/... route');

    // Locked vault: the restore still works (the Hub copies the sealed payload) but no plaintext summary is sent.
    await clearActiveKey();
    calls.length = 0;
    await store.dispatch(artifactsApi.endpoints.rollbackArtifact.initiate({ artifactId: ART, targetVersion: 1, baseVersion: 4, changeSummary: 'Restored from v1' })).unwrap();
    assert.equal(calls[0].body.change_summary, undefined);
  } finally {
    restore(); store.dispatch(heimdallApi.util.resetApiState()); await clearActiveKey(); restoreWindow();
  }
});

test('a 409 version_conflict surfaces the new head', async () => {
  const restoreWindow = installRequestWindow();
  const store = makeStore();
  await unlockVault(store, KEY_HEX);
  const { restore } = stubFetch([
    (url) => url.pathname.endsWith('/rollback')
      ? { status: 409, body: { error: { code: 'version_conflict', message: 'artifact changed: base_version is stale, current_version is 5', details: { current_version: 5 } } } } : null,
  ]);
  try {
    let caught: unknown = null;
    try {
      await store.dispatch(artifactsApi.endpoints.rollbackArtifact.initiate({ artifactId: ART, targetVersion: 1, baseVersion: 3 })).unwrap();
    } catch (error) { caught = error; }
    assert.deepEqual(versionConflictOf(caught), { current: 5 });
    assert.equal(versionConflictOf({ httpStatus: 404, code: 'not_found' }), null);
    assert.deepEqual(versionConflictOf({ code: 'version_conflict', details: '{"current_version":7}' }), { current: 7 });
  } finally {
    restore(); store.dispatch(heimdallApi.util.resetApiState()); await clearActiveKey(); restoreWindow();
  }
});

test('createArtifactVersion seals the payload and summary, and refuses (no request) while locked', async () => {
  const restoreWindow = installRequestWindow();
  const store = makeStore();
  const key = await unlockVault(store, KEY_HEX);
  const { calls, restore } = stubFetch([
    (url, init) => url.pathname === `/api/v1/artifacts/${ART}/versions` && init.method === 'POST'
      ? { status: 201, body: { data: { artifact: { artifact_id: ART, current_version: 3 }, version: { artifact_id: ART, version_no: 3 } } } } : null,
  ]);
  try {
    await store.dispatch(artifactsApi.endpoints.createArtifactVersion.initiate({ artifactId: ART, baseVersion: 2, content: '# Plan v3', changeSummary: 'Rewrite intro', mime: 'text/markdown' })).unwrap();
    const body = calls[0].body;
    assert.equal(body.base_version, 2);
    const payload = new TextDecoder().decode(base64ToBytes(body.content_base64));
    assert.ok(isVaultArmored(payload));
    assert.equal(await decryptVaultText(payload, key), '# Plan v3');
    assert.equal(await decryptVaultText(body.change_summary, key), 'Rewrite intro');
    assert.equal(body.content_type, 'text/markdown');

    await clearActiveKey();
    calls.length = 0;
    await assert.rejects(
      store.dispatch(artifactsApi.endpoints.createArtifactVersion.initiate({ artifactId: ART, baseVersion: 3, content: 'plaintext', changeSummary: 'x' })).unwrap(),
      (error: any) => /Unlock the vault/.test(error?.message) && error?.code === 'vault_locked',
    );
    assert.equal(calls.length, 0, 'nothing is sent in plaintext');
  } finally {
    restore(); store.dispatch(heimdallApi.util.resetApiState()); await clearActiveKey(); restoreWindow();
  }
});

test('fetchArtifactTextContent reads /content?version=N and decrypts it; a pinned version has its own cache tag', async () => {
  const restoreWindow = installRequestWindow();
  const store = makeStore();
  const key = await unlockVault(store, KEY_HEX);
  const sealed = await encryptVaultText('version two', key);
  const { calls, restore } = stubFetch([
    (url) => url.pathname === `/api/v1/artifacts/${ART}/content` ? { body: sealed, contentType: 'text/markdown' } : null,
  ]);
  try {
    const out = await store.dispatch(artifactsApi.endpoints.fetchArtifactTextContent.initiate({ artifactId: ART, versionNo: 2 })).unwrap();
    assert.equal(calls[0].url, `/api/v1/artifacts/${ART}/content?version=2`);
    assert.equal(out.text, 'version two');
    assert.equal(out.locked, false);
    assert.deepEqual(artifactContentTag(ART, 2), { type: 'ArtifactContent', id: `${ART}@v2` });
    assert.deepEqual(artifactContentTag(ART), { type: 'ArtifactContent', id: ART });
  } finally {
    restore(); store.dispatch(heimdallApi.util.resetApiState()); await clearActiveKey(); restoreWindow();
  }
});

test('an artifact resource_changed frame refreshes metadata, versions and head content only', () => {
  assert.deepEqual(artifactChangedTags(ART), [
    { type: 'Artifact', id: ART },
    { type: 'ArtifactVersions', id: ART },
    { type: 'ArtifactContent', id: ART },
  ]);
  assert.deepEqual(artifactChangedTags(''), []);
});

// ---- diff -------------------------------------------------------------------------

test('diffTexts finds line changes, collapses unchanged runs, and bounds the work', () => {
  const old = Array.from({ length: 20 }, (_, i) => `line ${i + 1}`).join('\n');
  const next = old.replace('line 10', 'line ten').concat('\nline 21');
  const diff = diffTexts(old, next);
  assert.equal(diff.added, 2);
  assert.equal(diff.removed, 1);
  assert.equal(diff.hunks.length, 2);
  assert.equal(diff.hunks[0].skippedBefore, 6);
  const changed = diff.hunks[0].lines.filter((l) => l.kind !== 'context');
  assert.deepEqual(changed.map((l) => [l.kind, l.text, l.oldNo ?? l.newNo]), [['remove', 'line 10', 10], ['add', 'line ten', 10]]);
  assert.equal(diffTexts('a\r\nb\n', 'a\nb').identical, true, 'line endings are not changes');
  assert.equal(diffTexts(normalizeJsonForDiff('{"b":1,"a":[1,2]}'), normalizeJsonForDiff('{ "a": [1, 2], "b": 1 }')).identical, true);
  assert.equal(diffTexts('x', Array.from({ length: DIFF_MAX_LINES + 1 }, () => 'y').join('\n')).tooLarge, true);
  const far = diffTexts(Array.from({ length: 400 }, (_, i) => `a${i}`).join('\n'), Array.from({ length: 400 }, (_, i) => `b${i}`).join('\n'), 3, 100);
  assert.equal(far.tooLarge, true);
});

test('the diff view pairs every colour with a sign and a word and wraps long lines', () => {
  const html = renderToStaticMarkup(React.createElement(ArtifactDiffView, { oldText: 'keep\nold line', newText: 'keep\nnew line', fromNo: 1, toNo: 2 }));
  const doc = new JSDOM(html).window.document;
  const add = doc.querySelector('[data-diff-kind="add"]')!;
  const remove = doc.querySelector('[data-diff-kind="remove"]')!;
  assert.match(add.textContent || '', /\+Added: new line/);
  assert.match(remove.textContent || '', /−Removed: old line/);
  assert.match(add.className, /bg-success-soft/);
  assert.ok(doc.querySelector('.whitespace-pre-wrap.break-words'), 'no horizontal scroll at 360px');
  assert.match(doc.querySelector('[data-debug-id="artifact-diff-stats"]')?.textContent || '', /\+1 added, −1 removed/);
  assert.equal(doc.querySelector('section')?.getAttribute('aria-label'), 'Changes from v1 to v2');
});

test('normalizeArtifactVersion rejects rows without an id or a valid version', () => {
  assert.equal(normalizeArtifactVersion({ version_no: 2 }), null);
  assert.equal(normalizeArtifactVersion({ artifact_id: ART, version_no: 0 }), null);
  assert.equal(normalizeArtifactVersion({ version_no: '3' }, ART)?.versionNo, 3);
});

// ---- ArtifactViewer -----------------------------------------------------------------

async function mountViewer(props: Record<string, unknown>, extraRoutes: Route[] = [], innerWidth = 1280) {
  const dom = new JSDOM('<div id="root"></div>', { url: 'http://localhost/#/library' });
  Object.defineProperty(dom.window, 'innerWidth', { value: innerWidth, configurable: true, writable: true });
  (dom.window as any).matchMedia = () => ({ matches: false, addEventListener() {}, removeEventListener() {}, addListener() {}, removeListener() {} });
  const saved = new Map<string, PropertyDescriptor | undefined>();
  const install = (name: string, value: any) => { saved.set(name, Object.getOwnPropertyDescriptor(globalThis, name)); Object.defineProperty(globalThis, name, { value, configurable: true, writable: true }); };
  for (const [k, v] of Object.entries({ window: dom.window, document: dom.window.document, HTMLElement: dom.window.HTMLElement, Node: dom.window.Node,
    Element: dom.window.Element, navigator: dom.window.navigator, IS_REACT_ACT_ENVIRONMENT: true })) install(k, v);
  const store = makeStore();
  const key = await unlockVault(store, KEY_HEX);
  const texts: Record<number, string> = { 1: '# Plan\n\nFirst draft', 2: '# Plan\n\nSecond draft', 3: '# Plan\n\nThird draft\n\nRisks' };
  const sealedTexts: Record<number, string> = {};
  for (const [no, text] of Object.entries(texts)) sealedTexts[Number(no)] = await encryptVaultText(text, key);
  const versions = [await versionRow(3, 'Add risks', key), await versionRow(2, 'Rework draft', key), await versionRow(1, '', key)];
  const stub = stubFetch([
    ...extraRoutes,
    (url) => url.pathname === `/api/v1/artifacts/${ART}` ? { body: { data: { artifact_id: ART, name: 'plan.md', kind: 'markdown', mime: 'text/markdown', current_version: 3, version_count: 3 } } } : null,
    (url) => url.pathname === `/api/v1/artifacts/${ART}/versions` ? { body: { data: versions, page: { has_more: false, next_cursor: null } } } : null,
    (url) => url.pathname === `/api/v1/artifacts/${ART}/content` ? { body: sealedTexts[Number(url.searchParams.get('version') || 3)], contentType: 'text/markdown' } : null,
  ]);
  const root = createRoot(dom.window.document.getElementById('root')!);
  const changes: Array<number | null> = [];
  await act(async () => root.render(React.createElement(Provider, { store, children:
    React.createElement(ArtifactViewer, { artifactId: ART, daemonUrl: HUB, clientToken: 'tok', embedded: true, onVersionChange: (v: number | null) => changes.push(v), ...props }) })));
  // let the queries (meta, versions, content) settle
  for (let i = 0; i < 6; i++) await act(async () => { await new Promise((r) => setTimeout(r, 10)); });
  const $ = (id: string) => dom.window.document.querySelector(`[data-debug-id="${id}"]`) as HTMLElement | null;
  const cleanup = async () => {
    await act(async () => { root.unmount(); store.dispatch(heimdallApi.util.resetApiState()); });
    stub.restore(); await clearActiveKey(); dom.window.close();
    for (const [name, descriptor] of saved) { if (descriptor) Object.defineProperty(globalThis, name, descriptor); else delete (globalThis as any)[name]; }
  };
  return { dom, $, calls: stub.calls, changes, key, cleanup };
}

test('viewer: a pinned historical version shows the banner and restores only after confirming', async () => {
  const rollback: Route = (url, init) => url.pathname === `/api/v1/artifacts/${ART}/rollback` && init.method === 'POST'
    ? { status: 201, body: { data: { artifact: { artifact_id: ART, current_version: 4 }, version: { artifact_id: ART, version_no: 4, rollback_of: 1 } } } } : null;
  const v = await mountViewer({ versionNo: 1 }, [rollback]);
  try {
    assert.equal(v.$('artifact-version-bar'), null, 'no full-width version bar below the header');
    const trigger = v.$('artifact-version-trigger')!;
    assert.ok(trigger, 'subtle version trigger in toolbar');
    assert.match(trigger.textContent || '', /v1\/3/);
    assert.ok(v.calls.some((c) => c.url === `/api/v1/artifacts/${ART}/content?version=1`), 'the pinned version is what is fetched');
    assert.match(v.$('artifact-viewer-markdown-preview')?.textContent || '', /First draft/);
    const banner = v.$('artifact-historical-banner')!;
    assert.match(banner.textContent || '', /You're viewing v1.*The latest is v3/);
    assert.equal(banner.getAttribute('role'), 'status');
    assert.match(v.$('artifact-version-summary')?.textContent || '', /First version/);

    await act(async () => { v.$('artifact-restore-btn')!.click(); });
    assert.equal(v.calls.filter((c) => c.url.endsWith('/rollback')).length, 0, 'Restore asks first');
    const confirm = v.$('artifact-restore-confirm-btn')!;
    assert.equal(confirm.textContent, 'Restore as v4');
    await act(async () => { confirm.click(); });
    for (let i = 0; i < 4; i++) await act(async () => { await new Promise((r) => setTimeout(r, 10)); });
    const call = v.calls.find((c) => c.url.endsWith('/rollback'))!;
    assert.equal(call.body.target_version, 1);
    assert.equal(call.body.base_version, 3, 'the head the user saw');
    assert.equal(await decryptVaultText(call.body.change_summary, v.key), 'Restored from v1');
    assert.deepEqual(v.changes.at(-1), null, 'after restoring the viewer follows the latest again');
  } finally {
    await v.cleanup();
  }
});

test('viewer: Jump to latest unpins; a 409 on restore explains the conflict and restores nothing', async () => {
  const conflict: Route = (url) => url.pathname.endsWith('/rollback')
    ? { status: 409, body: { error: { code: 'version_conflict', message: 'stale', details: { current_version: 5 } } } } : null;
  const v = await mountViewer({ versionNo: 2 }, [conflict]);
  try {
    await act(async () => { v.$('artifact-restore-btn')!.click(); });
    await act(async () => { v.$('artifact-restore-confirm-btn')!.click(); });
    for (let i = 0; i < 4; i++) await act(async () => { await new Promise((r) => setTimeout(r, 10)); });
    assert.match(v.$('artifact-restore-error')?.textContent || '', /changed while you were viewing it \(the latest is now v5\)/);
    await act(async () => { v.$('artifact-jump-latest-btn')!.click(); });
    assert.equal(v.changes.at(-1), null);
    assert.equal(v.$('artifact-historical-banner'), null);
  } finally {
    await v.cleanup();
  }
});

test('viewer: subtle version trigger opens desktop popover, compares versions, and closes diff cleanly', async () => {
  const v = await mountViewer({}, [], 1280);
  try {
    assert.equal(v.$('artifact-historical-banner'), null, 'latest: no banner');
    assert.equal(v.$('artifact-version-bar'), null, 'latest: no dead-space version bar');
    const trigger = v.$('artifact-version-trigger')!;
    assert.match(trigger.textContent || '', /v3/);
    assert.equal(v.$('artifact-version-popover'), null, 'closed until clicked');

    await act(async () => { trigger.click(); });
    const popover = v.$('artifact-version-popover')!;
    assert.ok(popover, 'desktop opens a popover');
    assert.match(v.$('artifact-version-option-3')?.textContent || '', /Add risks/);
    assert.match(v.$('artifact-version-option-2')?.textContent || '', /Rework draft/);

    const compare = v.$('artifact-version-compare-btn')!;
    assert.equal(compare.getAttribute('aria-pressed'), 'false');
    assert.equal(compare.getAttribute('aria-label'), 'Compare with v2');
    await act(async () => { compare.click(); });
    for (let i = 0; i < 4; i++) await act(async () => { await new Promise((r) => setTimeout(r, 10)); });
    assert.equal(v.$('artifact-version-popover'), null, 'selecting compare closes popover');
    assert.ok(v.calls.some((c) => c.url.endsWith('/content?version=2')));
    const view = v.$('artifact-diff-view')!;
    const kinds = Array.from(view.querySelectorAll('[data-diff-kind]')).map((el) => `${el.getAttribute('data-diff-kind')}:${(el.textContent || '').replace(/^\S*?(Added: |Removed: )/, '')}`);
    assert.ok(kinds.some((k) => k.startsWith('remove:') && k.includes('Second draft')), kinds.join(' | '));
    assert.ok(kinds.some((k) => k.startsWith('add:') && k.includes('Risks')), kinds.join(' | '));
    assert.ok(!(view.textContent || '').includes('vault:v2:'));

    await act(async () => { v.$('artifact-diff-close-btn')!.click(); });
    assert.equal(v.$('artifact-diff-view'), null, 'Done button exits compare');
  } finally {
    await v.cleanup();
  }
});

test('viewer: on mobile (<768px) the version trigger opens a bottom sheet and selects a version', async () => {
  const v = await mountViewer({ embedded: false }, [], 360);
  try {
    const trigger = v.$('artifact-version-trigger')!;
    assert.ok(trigger, 'version button in full-page header');
    assert.equal(v.$('artifact-version-sheet'), null);

    await act(async () => { trigger.click(); });
    const sheet = v.$('artifact-version-sheet')!;
    assert.ok(sheet, 'mobile opens a bottom sheet Drawer');
    assert.equal(v.$('artifact-version-popover'), null, 'no desktop popover on mobile');
    assert.match(sheet.textContent || '', /Versions/);
    assert.match(sheet.textContent || '', /Add risks/);

    await act(async () => { v.$('artifact-version-option-2')!.click(); });
    assert.deepEqual(v.changes.at(-1), 2);
  } finally {
    await v.cleanup();
  }
});
