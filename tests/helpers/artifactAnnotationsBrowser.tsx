// Fixture page for tests/e2e/artifact_annotations_screenshots.mjs: the Artifact Viewer
// with anchored comments, in a scene chosen by ?kind=markdown|html&scene=drawer|pending|
// picker&embedded=0|1. Everything the Hub would answer is stubbed here; the html-bundle
// ZIP comes from the driver script at /__bundle.zip. After the scene settles the page
// marks <body data-scene-ready> and data-fits (no horizontal scroll) for the driver.
import { configureStore } from '@reduxjs/toolkit';
import { createRoot } from 'react-dom/client';
import { Provider } from 'react-redux';
import '../../src/ui/styles.css';
import { heimdallApi } from '../../src/ui/api/heimdallApi';
import ArtifactViewer from '../../src/ui/components/ArtifactViewer';
import vault, { keyringInstalled } from '../../src/ui/store/vaultSlice';
import workspaceLayout from '../../src/ui/store/workspaceLayoutSlice';
import auxPanes from '../../src/ui/store/auxPanesSlice';
import workspaceChrome from '../../src/ui/store/workspaceChromeSlice';
import { setActiveVaultKey } from '../../src/ui/utils/vaultCrypto';
import { importKeyring, serializeKeyringBytes } from '../../src/ui/utils/vaultKeyring';
import { writeCommentSession } from '../../src/ui/utils/artifactCommentDrafts';

const params = new URLSearchParams(location.search);
const kind = params.get('kind') === 'html' ? 'html' : 'markdown';
const scene = params.get('scene') || 'drawer';
const embedded = params.get('embedded') === '1';
const ARTIFACT = kind === 'html' ? 'art_html_fixture' : 'art_md_fixture';

const MARKDOWN = `# Rollout plan

The rollout starts with a pilot group of ten design partners, then widens to every workspace over two weeks.

## Risks

Risks are low: the migration is additive and every step can be rolled back.

## Timeline

1. Week 1: pilot group.
2. Week 2: everyone.`;

const comment = (id: string, version: number, body: string, author = 'usr_fixture', kind = 'user') => ({
  comment_id: `acmt_${id}`, thread_id: id, artifact_id: ARTIFACT, artifact_version: version, body,
  author_kind: kind, author_id: author, author_instance_id: kind === 'agent' ? 'inst_worker' : '', mentions: [], created_at: '2026-12-16T10:00:00Z',
});

const THREADS = kind === 'html' ? [
  { thread_id: 'ath_h1', artifact_version: 2, status: 'open', anchor_kind: 'html_node', anchor: { page_path: 'index.html', selector: '#cta', text_quote: 'Start free trial' },
    created_at: '2026-12-16T09:00:00Z', comments: [comment('ath_h1', 2, 'Make this the primary colour.')] },
] : [
  { thread_id: 'ath_1', artifact_version: 2, status: 'open', anchor_kind: 'text', anchor: { text_quote: 'pilot group of ten design partners', prefix: 'starts with a ', suffix: ', then widens', line_start: 3, line_end: 3 },
    created_at: '2026-12-16T09:00:00Z', comments: [comment('ath_1', 2, 'Who picks the ten partners? @inst_worker can you list them?'), comment('ath_1', 2, 'I will add the list in v3.', 'agt_worker', 'agent')] },
  { thread_id: 'ath_2', artifact_version: 2, status: 'open', anchor_kind: 'general', anchor: {},
    created_at: '2026-12-16T09:01:00Z', comments: [comment('ath_2', 2, 'Overall this reads well. Add an owner per step.')] },
  { thread_id: 'ath_3', artifact_version: 1, status: 'open', anchor_kind: 'text', anchor: { text_quote: 'a big-bang launch on day one', line_start: 3 },
    created_at: '2026-12-16T09:02:00Z', comments: [comment('ath_3', 1, 'A big-bang launch is risky.')] },
  { thread_id: 'ath_4', artifact_version: 2, status: 'resolved', resolved_in_version: 2, anchor_kind: 'text', anchor: { text_quote: 'Risks are low', line_start: 7 },
    created_at: '2026-12-16T09:03:00Z', comments: [comment('ath_4', 2, 'Say why the risk is low.')] },
];

const realFetch = window.fetch.bind(window);
window.fetch = async (input, init) => {
  const url = new URL(String(input instanceof Request ? input.url : input), location.href);
  if (url.pathname.endsWith('/agents/live')) {
    return Response.json({ projects: [{ project_id: 'p1', name: 'Heimdall', chains: [{ chain_id: 'chain_1', title: 'Artifact boards', live_agents: [
      { agent_instance_id: 'inst_worker', display_name: 'worker' }, { agent_instance_id: 'inst_reviewer', display_name: 'reviewer' }] }] }] });
  }
  if (!url.pathname.includes(ARTIFACT)) return realFetch(input, init);
  if (url.pathname.endsWith('/threads')) return Response.json({ data: { threads: THREADS } });
  if (url.pathname.endsWith('/versions')) return Response.json({ data: [], page: { has_more: false } });
  if (url.pathname.endsWith('/content')) {
    if (kind === 'html') return new Response(await (await realFetch('/__bundle.zip')).arrayBuffer(), { headers: { 'Content-Type': 'application/zip' } });
    return new Response(MARKDOWN, { headers: { 'Content-Type': 'text/markdown' } });
  }
  return Response.json({ artifact: {
    artifact_id: ARTIFACT, name: kind === 'html' ? 'Pricing page' : 'Rollout plan.md', kind: kind === 'html' ? 'html-bundle' : 'markdown',
    mime: kind === 'html' ? 'application/zip' : 'text/markdown', link: `artifact://${ARTIFACT}`, current_version: 2, chain_id: 'chain_1',
  } });
};

const store = configureStore({
  reducer: {
    vault, workspaceLayout, auxPanes, workspaceChrome,
    chat: (s: any = { session: { daemonUrl: '', clientToken: 'v1', userId: 'usr_fixture' } }) => s,
    [heimdallApi.reducerPath]: heimdallApi.reducer,
  },
  middleware: (getDefault) => getDefault({ serializableCheck: false, immutableCheck: false }).concat(heimdallApi.middleware),
});

const wait = (ms: number) => new Promise((r) => setTimeout(r, ms));
const $ = (id: string) => document.querySelector(`[data-debug-id="${id}"]`) as HTMLElement | null;
const prefix = embedded ? 'artifact-viewer-embedded' : 'artifact-viewer';

function type(el: HTMLTextAreaElement, value: string) {
  Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(el, value);
  el.dispatchEvent(new Event('input', { bubbles: true }));
}

function selectPhrase(phrase: string) {
  const root = $('artifact-viewer-markdown-preview')!;
  const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
  for (let n = walker.nextNode(); n; n = walker.nextNode()) {
    const at = (n as Text).data.indexOf(phrase);
    if (at < 0) continue;
    const range = document.createRange();
    range.setStart(n, at);
    range.setEnd(n, at + phrase.length);
    getSelection()!.removeAllRanges();
    getSelection()!.addRange(range);
    $('artifact-viewer-text-layer')!.dispatchEvent(new MouseEvent('mouseup', { bubbles: true }));
    return;
  }
}

async function play() {
  await wait(600);
  if (scene === 'drawer') {
    $(`${prefix}-comments-btn`)?.click();
    await wait(300);
    $('artifact-thread-select-ath_1')?.click();
  } else if (scene === 'pending') {
    $(`${prefix}-comment-mode-btn`)?.click();
    await wait(200);
    selectPhrase('every step can be rolled back');
    await wait(150);
    $('artifact-viewer-selection-comment-btn')?.click();
    await wait(150);
    const input = $('artifact-pending-comment-input') as HTMLTextAreaElement | null;
    if (input) type(input, 'Link the rollback runbook here. @');
    await wait(200);
  } else if (scene === 'selection') {
    $(`${prefix}-comment-mode-btn`)?.click();
    await wait(200);
    selectPhrase('every step can be rolled back');
  } else if (scene === 'picker') {
    $(`${prefix}-comments-btn`)?.click();
    $(`${prefix}-comment-mode-btn`)?.click();
    await wait(900);
    const overlay = $('artifact-viewer-html-bundle-annotate-overlay');
    const frame = $('artifact-viewer-html-bundle-frame') as HTMLIFrameElement | null;
    const target = frame?.contentDocument?.getElementById('plan-pro');
    if (overlay && frame && target) {
      const f = frame.getBoundingClientRect();
      const t = target.getBoundingClientRect();
      overlay.dispatchEvent(new PointerEvent('pointermove', { bubbles: true, clientX: f.left + t.left + t.width / 2, clientY: f.top + t.top + t.height / 2 }));
    }
  }
  await wait(400);
  // Nothing wider than the frame: no element of the viewer may stick out past its right edge
  // (the viewer clips overflow, so scrollWidth alone would miss it).
  const frameRight = (document.getElementById('frame') || document.documentElement).getBoundingClientRect().right;
  const overflowing = Array.from(document.querySelectorAll('[data-debug-id="artifact-viewer"] *'))
    .filter((el) => { const r = el.getBoundingClientRect(); return r.width > 0 && r.right > frameRight + 0.5; })
    .map((el) => el.getAttribute('data-debug-id') || el.tagName.toLowerCase());
  document.body.dataset.fits = String(document.documentElement.scrollWidth <= document.documentElement.clientWidth && overflowing.length === 0);
  document.body.dataset.overflowing = overflowing.slice(0, 8).join(' ');
  document.body.dataset.innerWidth = String(innerWidth);
  document.body.dataset.sceneReady = '1';
}

(async () => {
  setActiveVaultKey(await importKeyring(serializeKeyringBytes({ userId: 'usr_fixture', vaultId: '7e57000000000003', currentEpoch: 1, entries: [{ epoch: 1, key: new Uint8Array(32).fill(3) }] })));
  store.dispatch(keyringInstalled({ currentEpoch: 1 }));
  if (kind === 'markdown') {
    // One comment already staged for the batched review.
    writeCommentSession(ARTIFACT, { drafts: [{ kind: 'thread', draftId: 'draft_fixture', artifactVersion: 2, anchor: { kind: 'text', exact: 'Week 2: everyone.', prefix: '', suffix: '', lineStart: 12, lineEnd: 12 }, body: 'Split week 2 by region.', mentions: [] }], pending: null, general: '' });
  }
  // ?width=360 pins the frame to a phone width (headless Chrome windows have a minimum width).
  const width = Number(params.get('width')) || 0;
  const style = { width: width ? `${width}px` : '100%', height: '100vh', ...(embedded ? { borderLeft: '1px solid var(--color-border-subtle)' } : {}) };
  createRoot(document.getElementById('root')!).render(<Provider store={store}>
    <div id="frame" style={style}>
      <ArtifactViewer artifactId={ARTIFACT} daemonUrl="" clientToken="v1" embedded={embedded} onClose={() => {}} />
    </div>
  </Provider>);
  await play();
})();
