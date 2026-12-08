// Artifact links in rendered Markdown: they read as the artifact's (decrypted) name with
// a glyph for its kind, and a click opens the artifact page in this window.
import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import React, { act } from 'react';
import { JSDOM } from 'jsdom';
import { createRoot } from 'react-dom/client';
import { Provider } from 'react-redux';
import { configureStore } from '@reduxjs/toolkit';
import { heimdallApi } from '../src/ui/api/heimdallApi.ts';
import vault from '../src/ui/store/vaultSlice.ts';
import { unlockVault, clearActiveKey } from './helpers/vaultEndpointHarness.ts';
import { encryptVaultText } from '../src/ui/utils/vaultContent.ts';
import MarkdownBody from '../src/ui/components/MarkdownBody.tsx';

const CLIP = 'art_18ecc1223626f74d';
const PLAN = 'art_18ecc1223626f74e';

test('artifact links show names and kinds, keep written labels, and open in this window', async () => {
  const dom = new JSDOM('<div id="root"></div>', { url: 'http://localhost/#/conversations/c1' });
  const saved = new Map<string, PropertyDescriptor | undefined>();
  const install = (name: string, value: any) => { saved.set(name, Object.getOwnPropertyDescriptor(globalThis, name)); Object.defineProperty(globalThis, name, { value, configurable: true, writable: true }); };
  for (const [k, v] of Object.entries({ window: dom.window, document: dom.window.document, HTMLElement: dom.window.HTMLElement, Node: dom.window.Node,
    Element: dom.window.Element, navigator: dom.window.navigator, IS_REACT_ACT_ENVIRONMENT: true })) install(k, v);
  const session = { clientToken: 'tok', daemonUrl: 'http://hub.test' };
  const store = configureStore({ reducer: { chat: () => ({ session }), vault, [heimdallApi.reducerPath]: heimdallApi.reducer },
    middleware: (g: any) => g({ serializableCheck: false, immutableCheck: false }).concat(heimdallApi.middleware) });
  const key = await unlockVault(store, '63'.repeat(32));
  const sealed = await encryptVaultText('launch.mp4', key);
  const previousFetch = globalThis.fetch;
  globalThis.fetch = (async (url: string) => {
    const id = String(url).split('/').pop();
    const artifact = id === CLIP ? { artifact_id: CLIP, name: sealed, mime: 'video/mp4' } : { artifact_id: PLAN, name: 'plan.md' };
    return new Response(JSON.stringify({ artifact }), { status: 200, headers: { 'Content-Type': 'application/json' } });
  }) as any;
  const root = createRoot(dom.window.document.getElementById('root')!);
  const link = (id: string) => dom.window.document.querySelector(`[data-debug-id="artifact-link-${id}"]`) as HTMLAnchorElement;
  try {
    await act(async () => root.render(React.createElement(Provider, { store, children:
      React.createElement(MarkdownBody, { source: `Saved ${CLIP} and [the plan](artifact://${PLAN}), also \`${PLAN}\`.`, copyAll: false }) })));
    for (let i = 0; i < 100 && link(CLIP)?.textContent !== 'launch.mp4'; i++) await act(async () => { await new Promise((r) => setTimeout(r, 10)); });
    assert.equal(link(CLIP).textContent, 'launch.mp4', 'a sealed name is decrypted');
    assert.match(link(CLIP).querySelector('[data-artifact-glyph]')!.innerHTML, /M7 4v16/, 'a video reads as film');
    assert.equal(link(PLAN).textContent, 'the plan', 'a label the writer chose stays');
    assert.equal(link(PLAN + '-code').textContent, 'plan.md', 'the link beside a code ID reads as the name');
    assert.equal(dom.window.document.querySelector('code')!.textContent, PLAN, 'the code keeps the ID');
    assert.equal(link(CLIP).getAttribute('target'), null);

    const click = new dom.window.MouseEvent('click', { bubbles: true, cancelable: true, button: 0 });
    await act(async () => { link(CLIP).dispatchEvent(click); });
    assert.equal(click.defaultPrevented, true);
    assert.equal(dom.window.location.hash, `#/library/artifacts/${CLIP}`);
  } finally {
    await act(async () => { root.unmount(); store.dispatch(heimdallApi.util.resetApiState()); });
    globalThis.fetch = previousFetch; await clearActiveKey(); dom.window.close();
    for (const [name, descriptor] of saved) { if (descriptor) Object.defineProperty(globalThis, name, descriptor); else delete (globalThis as any)[name]; }
  }
});
