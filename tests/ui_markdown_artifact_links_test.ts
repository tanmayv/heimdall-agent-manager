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

test('markdown links resolve to the side panel, an in-app route or a web page', async () => {
  const { resolveMarkdownLink, externalLinkAuxContent } = await import('../src/ui/components/markdownLinks.ts');
  const origin = 'https://hub.test';
  assert.deepEqual(resolveMarkdownLink(`artifact://${CLIP}`, origin),
    { kind: 'aux', content: { type: 'artifact', artifactId: CLIP, versionNo: null }, fallbackHash: `#/library/artifacts/${CLIP}` });
  // REQ-ART-V5: a pinned link opens exactly that version, in the panel and on the page.
  assert.deepEqual(resolveMarkdownLink(`artifact://${CLIP}@v3`, origin),
    { kind: 'aux', content: { type: 'artifact', artifactId: CLIP, versionNo: 3 }, fallbackHash: `#/library/artifacts/${CLIP}?v=3` });
  assert.deepEqual(resolveMarkdownLink(`https://hub.test/#/library/artifacts/${CLIP}?v=2`, origin),
    { kind: 'aux', content: { type: 'artifact', artifactId: CLIP, versionNo: 2 }, fallbackHash: `#/library/artifacts/${CLIP}?v=2` });
  assert.equal(resolveMarkdownLink(`artifact://${CLIP}@v0`, origin), null, 'v0 is not a version');
  assert.deepEqual(resolveMarkdownLink(`https://hub.test/#/library/artifacts/${CLIP}`, origin)?.kind, 'aux');
  assert.deepEqual(resolveMarkdownLink('#/streams/0123456789abcdef0123456789abcdef', origin),
    { kind: 'aux', content: { type: 'browser', sessionId: '0123456789abcdef0123456789abcdef' }, title: 'Browser',
      fallbackHash: '#/streams/0123456789abcdef0123456789abcdef' });
  assert.deepEqual(resolveMarkdownLink('#/chains/chain_1', origin), { kind: 'route', hash: '#/chains/chain_1' });
  assert.deepEqual(resolveMarkdownLink('/agents/agt_1', origin), { kind: 'route', hash: '#/agents/agt_1' });
  assert.deepEqual(resolveMarkdownLink('https://hub.test/#/issues/iss_1', origin), { kind: 'route', hash: '#/issues/iss_1' });
  assert.deepEqual(resolveMarkdownLink('https://docs.example.com/a?b=1', origin), { kind: 'external', url: 'https://docs.example.com/a?b=1' });
  for (const href of ['mailto:a@b.test', '#section', 'javascript:alert(1)', '//evil.test/x', '']) {
    assert.equal(resolveMarkdownLink(href, origin), null, href);
  }
  const { content, title } = externalLinkAuxContent('https://docs.example.com/a');
  assert.equal(content.type, 'browser');
  assert.equal((content as any).url, 'https://docs.example.com/a');
  assert.equal(title, 'docs.example.com');
});

test('inside a conversation, links open in its side panel; modified clicks keep the browser behaviour', async () => {
  const { MarkdownAuxContext } = await import('../src/ui/components/markdownLinkContext.tsx');
  const dom = new JSDOM('<div id="root"></div>', { url: 'http://localhost/#/conversations/c1' });
  const saved = new Map<string, PropertyDescriptor | undefined>();
  const install = (name: string, value: any) => { saved.set(name, Object.getOwnPropertyDescriptor(globalThis, name)); Object.defineProperty(globalThis, name, { value, configurable: true, writable: true }); };
  for (const [k, v] of Object.entries({ window: dom.window, document: dom.window.document, HTMLElement: dom.window.HTMLElement, Node: dom.window.Node,
    Element: dom.window.Element, navigator: dom.window.navigator, IS_REACT_ACT_ENVIRONMENT: true })) install(k, v);
  const session = { clientToken: 'tok', daemonUrl: 'http://hub.test' };
  const store = configureStore({ reducer: { chat: () => ({ session }), vault, [heimdallApi.reducerPath]: heimdallApi.reducer },
    middleware: (g: any) => g({ serializableCheck: false, immutableCheck: false }).concat(heimdallApi.middleware) });
  const previousFetch = globalThis.fetch;
  globalThis.fetch = (async () => new Response(JSON.stringify({ artifact: { artifact_id: CLIP, name: 'clip.mp4' } }),
    { status: 200, headers: { 'Content-Type': 'application/json' } })) as any;
  const opened: unknown[][] = [];
  const root = createRoot(dom.window.document.getElementById('root')!);
  const click = (el: Element, init: Record<string, unknown> = {}) => {
    const event = new dom.window.MouseEvent('click', { bubbles: true, cancelable: true, button: 0, ...init });
    el.dispatchEvent(event);
    return event;
  };
  try {
    await act(async () => root.render(React.createElement(Provider, { store, children:
      React.createElement(MarkdownAuxContext.Provider, { value: (...args: unknown[]) => { opened.push(args); } },
        React.createElement(MarkdownBody, {
          source: `See ${CLIP}, [docs](https://docs.example.com/a), [the chain](#/chains/chain_1) and https://site.example.org/x.`,
          copyAll: false,
        })) })));
    const anchors = Array.from(dom.window.document.querySelectorAll('a')) as HTMLAnchorElement[];
    const byHref = (href: string) => anchors.find((a) => a.getAttribute('href') === href)!;

    let event: MouseEvent;
    await act(async () => { event = click(dom.window.document.querySelector(`[data-debug-id="artifact-link-${CLIP}"]`)!); });
    assert.equal(event!.defaultPrevented, true);
    assert.deepEqual(opened.at(-1), [{ type: 'artifact', artifactId: CLIP, versionNo: null }]);
    assert.equal(dom.window.location.hash, '#/conversations/c1', 'the artifact page does not replace the conversation');

    await act(async () => { event = click(byHref('https://docs.example.com/a')); });
    assert.equal(event!.defaultPrevented, true, 'no new browser tab');
    const [content, title] = opened.at(-1) as [any, string];
    assert.equal(content.type, 'browser');
    assert.equal(content.url, 'https://docs.example.com/a');
    assert.equal(title, 'docs.example.com');

    await act(async () => { event = click(byHref('https://site.example.org/x')); });
    assert.equal(event!.defaultPrevented, true, 'a bare URL opens in the panel too');
    assert.equal((opened.at(-1)![0] as any).url, 'https://site.example.org/x');

    const count = opened.length;
    await act(async () => { event = click(byHref('#/chains/chain_1')); });
    assert.equal(event!.defaultPrevented, true);
    assert.equal(dom.window.location.hash, '#/chains/chain_1', 'an in-app route follows in this tab');
    assert.equal(opened.length, count);

    await act(async () => { event = click(byHref('https://docs.example.com/a'), { metaKey: true }); });
    assert.equal(event!.defaultPrevented, false, 'Cmd+click keeps the new-tab behaviour');
    assert.equal(opened.length, count);
  } finally {
    await act(async () => { root.unmount(); store.dispatch(heimdallApi.util.resetApiState()); });
    globalThis.fetch = previousFetch; dom.window.close();
    for (const [name, descriptor] of saved) { if (descriptor) Object.defineProperty(globalThis, name, descriptor); else delete (globalThis as any)[name]; }
  }
});
