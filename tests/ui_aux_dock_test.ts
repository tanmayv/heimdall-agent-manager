import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import React from 'react';
import { zip } from './helpers/zipFixture.ts';

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const auxDockSource = fs.readFileSync(path.join(REPO_ROOT, 'src/ui/components/auxiliary/AuxDock.tsx'), 'utf8');
const launcherSource = fs.readFileSync(path.join(REPO_ROOT, 'src/ui/components/auxiliary/AuxNewTabLauncher.tsx'), 'utf8');
const tabContentSource = fs.readFileSync(path.join(REPO_ROOT, 'src/ui/components/auxiliary/AuxTabContent.tsx'), 'utf8');

test('mobile aux sheet stays above fixed shell chrome while it transitions', () => {
  // REQ-VIEWPORT-ORIGIN-1: the sheet is the visible region (origin + height), not `inset-0`.
  assert.match(auxDockSource, /fixed inset-x-0 top-0 app-viewport-height z-\[70\].*translate-x-full/s);
  assert.doesNotMatch(auxDockSource, /fixed inset-0 z-\[70\]/);
});

test('new tab launcher searches safe titles and requires explicit bridge choice when needed', () => {
  assert.match(launcherSource, /placeholder="Search artifacts, shells, and agents"/);
  assert.match(launcherSource, /ResultGroup title="Artifacts"/);
  assert.match(launcherSource, /ResultGroup title="Live shells and servers"/);
  assert.match(launcherSource, /Agents in this task chain/);
  assert.match(launcherSource, /aliveBridges\.length === 1/);
  assert.match(launcherSource, /aliveBridges\.length > 1/);
  assert.match(launcherSource, /No alive bridge is available/);
  assert.match(launcherSource, /isVaultArmored\(raw\)/);
  assert.match(launcherSource, /decryptVaultText\(raw, key\)/);
});

test('artifact tabs use embedded viewer content without a nested fullscreen shell', () => {
  assert.match(tabContentSource, /case 'artifact':[\s\S]*<ArtifactViewer[\s\S]*embedded=\{true\}/);
});

async function withDom<T>(fn: (dom: any) => Promise<T>): Promise<T> {
  const { JSDOM } = await import('jsdom');
  const dom = new JSDOM('<!DOCTYPE html><html><body><div id="root"></div></body></html>', {
    url: 'http://localhost/#/conversations/agent-a',
  });
  (dom.window.HTMLElement.prototype as any).scrollTo = () => {};
  (dom.window.HTMLElement.prototype as any).scrollIntoView = () => {};
  const prev = {
    window: (globalThis as any).window,
    document: (globalThis as any).document,
    HTMLElement: (globalThis as any).HTMLElement,
    navigator: (globalThis as any).navigator,
    fetch: (globalThis as any).fetch,
    localStorage: (globalThis as any).localStorage,
  };
  (globalThis as any).window = dom.window;
  (globalThis as any).document = dom.window.document;
  (globalThis as any).HTMLElement = dom.window.HTMLElement;
  (globalThis as any).localStorage = dom.window.localStorage;
  Object.defineProperty(globalThis, 'navigator', { value: dom.window.navigator, configurable: true });
  (globalThis as any).IS_REACT_ACT_ENVIRONMENT = true;
  (globalThis as any).fetch = async (input: any) => {
    const url = String(input?.url ?? input);
    // The preview tab frames the Hub-issued preview_url (its isolated origin).
    const body = url.includes('/shells/srv')
      ? { data: { session: { session_id: 'srv', status: 'running', server_port: 3000, preview_url: 'https://preview.example/p/srv/' } } }
      : { data: {} };
    return {
      ok: true,
      status: 200,
      headers: { get: () => 'application/json' },
      text: async () => JSON.stringify(body),
      json: async () => body,
    } as any;
  };
  try {
    return await fn(dom);
  } finally {
    dom.window.close();
    (globalThis as any).window = prev.window;
    (globalThis as any).document = prev.document;
    (globalThis as any).HTMLElement = prev.HTMLElement;
    (globalThis as any).localStorage = prev.localStorage;
    Object.defineProperty(globalThis, 'navigator', { value: prev.navigator, configurable: true });
    (globalThis as any).fetch = prev.fetch;
  }
}

test('mobile swipe dots hide for one page and expose one active page accessibly', async () => {
  await withDom(async (dom) => {
    const { createRoot } = await import('react-dom/client');
    const { MobileSwipeDots } = await import('../src/ui/components/MobileSwipeDots.tsx');
    const root = createRoot(dom.window.document.getElementById('root')!);
    try {
      await React.act(async () => root.render(React.createElement(MobileSwipeDots, { total: 1, activeIndex: 0, debugId: 'test-dots' })));
      assert.equal(dom.window.document.querySelector('[data-debug-id="test-dots"]'), null);
      await React.act(async () => root.render(React.createElement(MobileSwipeDots, { total: 4, activeIndex: 2, debugId: 'test-dots' })));
      const dots = dom.window.document.querySelector('[data-debug-id="test-dots"]');
      assert.equal(dots?.getAttribute('aria-label'), 'Swipe page 3 of 4');
      assert.equal(dots?.querySelectorAll('span').length, 4);
      assert.equal(dots?.querySelectorAll('[data-active="true"]').length, 1);
      const activeDot = dots?.querySelector('[data-active="true"]');
      assert.ok(activeDot?.classList.contains('bg-accent'));
      assert.ok(activeDot?.classList.contains('h-1.5'));
      assert.ok(activeDot?.classList.contains('w-3'));
      const inactiveDots = Array.from(dots?.querySelectorAll('[data-active="false"]') || []);
      assert.equal(inactiveDots.length, 3);
      for (const dot of inactiveDots) {
        assert.ok(dot.classList.contains('bg-muted'), 'inactive dot uses an emitted semantic background');
        assert.ok(dot.classList.contains('h-1'));
        assert.ok(dot.classList.contains('w-1'));
      }
    } finally {
      await React.act(async () => root.unmount());
    }
  });
});

async function makeStore() {
  const { configureStore } = await import('@reduxjs/toolkit');
  const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
  const { default: vaultReducer } = await import('../src/ui/store/vaultSlice.ts');
  const { default: workspaceLayout } = await import('../src/ui/store/workspaceLayoutSlice.ts');
  const { default: auxPanes } = await import('../src/ui/store/auxPanesSlice.ts');
  const { default: workspaceChrome } = await import('../src/ui/store/workspaceChromeSlice.ts');
  return configureStore({
    reducer: {
      vault: vaultReducer,
      workspaceLayout,
      auxPanes,
      workspaceChrome,
      chat: (s: any = { session: { daemonUrl: 'http://127.0.0.1:7777', clientToken: 'tok_test' } }) => s,
      [heimdallApi.reducerPath]: heimdallApi.reducer,
    },
    middleware: (g: any) => g({ serializableCheck: false, immutableCheck: false }).concat(heimdallApi.middleware),
    enhancers: (getDefaultEnhancers) => getDefaultEnhancers({ autoBatch: false }),
  });
}

test('artifact viewer shows a page header with back and icon actions, and no header in aux mode', async (t) => {
  await withDom(async (dom) => {
    const { createRoot } = await import('react-dom/client');
    const { Provider } = await import('react-redux');
    const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
    const { default: ArtifactViewer } = await import('../src/ui/components/ArtifactViewer.tsx');
    const { artifactIdFromPath, closeArtifactPage, handleArtifactPageLink, openArtifactPage } = await import('../src/ui/utils/artifactPage.ts');
    const fixtures = [
      { id: 'art_markdown', name: 'Notes.md', kind: 'markdown', mime: 'text/markdown', body: '## Rendered notes', selector: '[data-debug-id="artifact-viewer-content"] h2' },
      { id: 'art_image', name: 'Diagram.png', kind: 'image', mime: 'image/png', body: Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMB/6XH2ioAAAAASUVORK5CYII=', 'base64'), selector: '[data-debug-id="artifact-viewer-image-preview"]' },
      { id: 'art_html', name: 'Site', kind: 'html-bundle', mime: 'application/zip', body: zip([
        { name: 'heimdall-artifact.json', data: '{"format_version":1,"entrypoint":"index.html"}' },
        { name: 'index.html', data: '<h2>Rendered site</h2>' },
      ]), selector: '[data-debug-id="artifact-viewer-html-bundle-frame"]' },
      // A shared-browser recording (`ham-ctl browser record stop --artifact`) plays inline.
      { id: 'art_video', name: 'Recording.mp4', kind: 'video', mime: 'video/mp4', body: Buffer.from('000000186674797069736f6d', 'hex'), selector: '[data-debug-id="artifact-viewer-video-player"]' },
    ];
    const oldParser = Object.getOwnPropertyDescriptor(globalThis, 'DOMParser');
    Object.defineProperty(globalThis, 'DOMParser', { value: dom.window.DOMParser, configurable: true });
    // jsdom loads srcDoc iframes as about:blank. Supply the browser's expected
    // about:srcdoc document identity so the navigation guard does not remount it forever.
    const frameDocument = dom.window.document.implementation.createHTMLDocument();
    Object.defineProperty(frameDocument, 'URL', { value: 'about:srcdoc' });
    Object.defineProperty(dom.window.HTMLIFrameElement.prototype, 'contentDocument', {
      configurable: true,
      get: () => frameDocument,
    });
    globalThis.fetch = async (input) => {
      const url = new URL(String(input), 'http://localhost');
      const fixture = fixtures.find(({ id }) => url.pathname.split('/').includes(id));
      assert.ok(fixture, `unexpected fetch: ${url.pathname}`);
      if (url.pathname.endsWith('/content')) {
        return new Response(fixture.body, { headers: { 'Content-Type': fixture.mime } });
      }
      assert.ok(url.pathname.endsWith(fixture.id), `unexpected artifact route: ${url.pathname}`);
      return Response.json({ artifact: {
        artifact_id: fixture.id, name: fixture.name, kind: fixture.kind, mime: fixture.mime,
        link: `artifact://${fixture.id}`, description: 'Metadata that must not appear', size_bytes: 400,
        current_version_no: 3,
      } });
    };
    const copies: string[] = [];
    Object.defineProperty(dom.window.navigator, 'clipboard', { value: { writeText: async (link: string) => { copies.push(link); } } });
    const downloads: Array<{ href: string; filename: string }> = [];
    const downloadSpy = t.mock.method(dom.window.HTMLAnchorElement.prototype, 'click', function (this: HTMLAnchorElement) {
      downloads.push({ href: this.href, filename: this.download });
    });
    const onClose = t.mock.fn();
    const store = await makeStore();
    const root = createRoot(dom.window.document.getElementById('root')!);
    const q = (selector: string) => dom.window.document.querySelector(selector);

    try {
      for (const fixture of fixtures) {
        for (const embedded of [false, true]) {
          const props = { key: fixture.id, artifactId: fixture.id, daemonUrl: '', clientToken: 'v1', embedded, onClose };
          await React.act(async () => root.render(React.createElement(Provider, { store }, React.createElement(ArtifactViewer, props))));
          const selector = fixture.selector;
          for (let attempt = 0; !q(selector) && attempt < 8; attempt += 1) {
            await React.act(async () => { await new Promise<void>((resolve) => setImmediate(resolve)); });
          }
          const preview = q(selector);
          assert.ok(preview, `${fixture.kind} preview must render (embedded=${embedded})`);
          if (fixture.kind === 'markdown') assert.equal(preview.textContent, 'Rendered notes');
          if (fixture.kind === 'image') {
            assert.equal(preview.getAttribute('alt'), fixture.name);
            assert.match(preview.getAttribute('src') ?? '', /^blob:/);
          }
          if (fixture.kind === 'video') {
            assert.equal(preview.tagName, 'VIDEO');
            assert.match(preview.getAttribute('src') ?? '', /^blob:/);
            assert.ok(preview.hasAttribute('controls') && preview.hasAttribute('playsinline'));
            assert.equal(preview.getAttribute('aria-label'), fixture.name);
          }
          if (fixture.kind === 'html-bundle') {
            assert.match(preview.getAttribute('srcdoc') || '', /Rendered site/);
            assert.equal(preview.getAttribute('sandbox'), 'allow-same-origin');
            assert.equal(q('[data-debug-id="artifact-viewer-html-bundle-page-select"]'), null);
          }
          const shell = q('[data-debug-id="artifact-viewer"]');
          const header = shell?.querySelector('header');
          assert.doesNotMatch(shell?.textContent ?? '', /Metadata that must not appear|Head v3/);
          if (embedded) {
            assert.equal(header, null);
            assert.equal(q('[role="dialog"]'), null);
            assert.equal(q('[data-debug-id="artifact-viewer-copy-link-btn"]'), null);
            assert.equal(q('[data-debug-id="artifact-viewer-download-btn"]'), null);
            // REQ-ART-U3: the aux pane still gets the comment controls, in a slim toolbar.
            const toolbar = q('[data-debug-id="artifact-viewer-embedded-toolbar"]');
            assert.deepEqual(Array.from(toolbar?.querySelectorAll('button') ?? []).map((button) => button.getAttribute('aria-label')), ['Enable commenting', 'Comments']);
            continue;
          }
          assert.equal(header?.textContent, fixture.name);
          assert.equal(q('[role="dialog"]'), null);
          assert.ok(q('[data-debug-id="artifact-viewer-page-shell"]'));
          const buttons = Array.from(header?.querySelectorAll('button') ?? []);
          assert.deepEqual(buttons.map((button) => button.getAttribute('aria-label')), ['Back', 'Enable commenting', 'Comments', 'Copy artifact link', 'Download artifact']);
          assert.ok(buttons.every((button) => button.querySelector('svg')));
          assert.equal(buttons[1].getAttribute('aria-pressed'), 'false');
          await React.act(async () => {
            buttons[3].click();
            buttons[4].click();
          });
          assert.equal(copies.at(-1), `artifact://${fixture.id}`);
          assert.match(downloads.at(-1)?.href ?? '', /^blob:/);
          assert.equal(downloads.at(-1)?.filename, fixture.kind === 'html-bundle' ? 'Site.zip' : fixture.name);
        }
      }
      await React.act(async () => root.render(React.createElement(Provider, { store }, React.createElement(ArtifactViewer, {
        artifactId: 'art_image', daemonUrl: '', clientToken: 'v1', onClose,
      }))));
      await React.act(async () => { dom.window.dispatchEvent(new dom.window.KeyboardEvent('keydown', { key: 'Escape' })); });
      assert.equal(onClose.mock.callCount(), 1);
      const { history, location } = dom.window;
      const backButton = () => q('[data-debug-id="artifact-viewer-back-btn"]') as HTMLButtonElement;
      const previous = '#/conversations/agent_1?msg=msg_1';
      history.replaceState(null, '', previous);
      const lengthBeforeOpen = history.length;
      openArtifactPage('art_image');
      assert.equal(history.length, lengthBeforeOpen + 1);
      assert.equal(artifactIdFromPath(location.hash.slice(1)), 'art_image');
      const traverse = (action: () => void) => new Promise<void>((resolve) => {
        dom.window.addEventListener('popstate', () => resolve(), { once: true });
        action();
      });
      await traverse(() => history.back());
      assert.equal(location.hash, previous);
      await traverse(() => history.forward());
      assert.equal(location.hash, '#/library/artifacts/art_image');

      await React.act(async () => root.render(React.createElement(Provider, { store }, React.createElement(ArtifactViewer, {
        artifactId: 'art_image', daemonUrl: '', clientToken: 'v1', onClose: closeArtifactPage,
      }))));
      await traverse(() => backButton().click());
      assert.equal(location.hash, previous);

      const link = dom.window.document.createElement('a');
      link.href = '#/library/artifacts/art_image';
      dom.window.document.body.appendChild(link);
      dom.window.document.addEventListener('click', handleArtifactPageLink, { once: true });
      link.dispatchEvent(new dom.window.MouseEvent('click', { bubbles: true, cancelable: true }));
      assert.equal(location.hash, '#/library/artifacts/art_image');
      await traverse(() => backButton().click());
      assert.equal(location.hash, previous);
      link.remove();

      // A direct URL has no in-app back entry. Back falls back to the library
      // without creating another history entry or leaving the application.
      history.replaceState(null, '', '#/library/artifacts/art_image');
      const lengthBeforeClose = history.length;
      backButton().click();
      assert.equal(location.hash, '#/library');
      assert.equal(history.length, lengthBeforeClose);

      assert.equal(downloadSpy.mock.callCount(), fixtures.length);
    } finally {
      await React.act(async () => root.unmount());
      store.dispatch(heimdallApi.util.resetApiState());
      downloadSpy.mock.restore();
      if (oldParser) Object.defineProperty(globalThis, 'DOMParser', oldParser);
      else Reflect.deleteProperty(globalThis, 'DOMParser');
    }
  });
});

const CTX = {
  agentInstanceId: 'agent-a',
  conversationId: '',
  title: 'A',
  chainId: 'chain-a',
  projectId: 'project-a',
  projectName: 'Proj',
  bridgeId: 'bridge-a',
  defaultCwd: '',
  shellDefaultCwd: undefined,
  shellCwdReady: true,
  projectVcsEnabled: false,
  projectExplorerAccess: 'disabled' as const,
  directories: [],
  members: [],
  participantIds: null,
  isResolved: true,
};

test('aux dock: one strip, only the active tab is mounted, multiple shell tabs, clean tab content, ⋮ actions', async () => {
  await withDom(async (dom) => {
    const { createRoot } = await import('react-dom/client');
    const { act } = await import('react');
    const { Provider } = await import('react-redux');
    const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
    const { openAuxTab, setActiveAuxTab, selectAuxPane } = await import('../src/ui/store/auxPanesSlice.ts');
    const { AuxDock } = await import('../src/ui/components/auxiliary/AuxDock.tsx');

    const store = await makeStore();
    const treeId = { kind: 'agent' as const, agentInstanceId: 'agent-a' };
    store.dispatch(openAuxTab({ treeId, content: { type: 'shell', sessionId: 's-1' }, hasChain: true }));
    store.dispatch(openAuxTab({ treeId, content: { type: 'shell', sessionId: 's-2' } }));
    store.dispatch(openAuxTab({ treeId, content: { type: 'preview', sessionId: 'srv', port: 3000 } }));
    store.dispatch(setActiveAuxTab({ treeId, tabId: 'shell__s-1' }));

    const doc = dom.window.document;
    const root = createRoot(doc.getElementById('root')!);
    const q = (sel: string) => doc.querySelector(sel);
    const qa = (sel: string) => Array.from(doc.querySelectorAll(sel));
    const settle = () => new Promise((r) => setTimeout(r, 30));
    try {
      await act(async () => {
        root.render(
          React.createElement(Provider, { store }, React.createElement(AuxDock, { treeId, ctx: CTX as any })),
        );
        await settle();
      });

      // ONE strip with every tab (seeded Tickets materialized + 2 shells + preview).
      assert.equal(qa('[data-debug-id^="aux-tab-strip-"]').length, 1);
      for (const id of ['tasks', 'shell__s-1', 'shell__s-2', 'preview__srv:3000']) {
        assert.ok(q(`[data-debug-id="aux-tab-${id}"]`), `strip shows ${id}`);
      }
      // No split controls inside the aux.
      assert.equal(qa('[data-debug-id*="split"]').length, 0);

      // Only the active tab is mounted (Jetski keep-alive parity).
      assert.deepEqual(
        qa('[data-debug-id^="aux-tab-panel-"]').map((el: any) => el.getAttribute('data-debug-id')),
        ['aux-tab-panel-shell__s-1'],
      );
      // Clean tab content: no shell toolbar / session switcher.
      assert.equal(q('[data-debug-id="workbench-shell-toolbar"]'), null);
      assert.equal(q('[data-debug-id="workbench-shell-session-select"]'), null);

      await act(async () => {
        (q('[data-debug-id="aux-tab-shell__s-2"]') as any).click();
        await settle();
      });
      assert.deepEqual(
        qa('[data-debug-id^="aux-tab-panel-"]').map((el: any) => el.getAttribute('data-debug-id')),
        ['aux-tab-panel-shell__s-2'],
        'switching tabs unmounts the previous one',
      );

      // ⋮ menu: "New shell" opens ANOTHER shell tab (each tab = one interactive shell).
      await act(async () => {
        (q('[data-debug-id="aux-overflow-menu-btn-agent:agent-a"]') as any).click();
        await settle();
      });
      const newShell = q('[data-debug-id="aux-menu-action-shell-new"]') as any;
      assert.ok(newShell, 'shell tab registers a New shell action');
      assert.ok(q('[data-debug-id="aux-menu-action-close-tab"]'));
      await act(async () => {
        newShell.click();
        await settle();
      });
      const shells = selectAuxPane(store.getState(), treeId)!.tabs.filter((t: any) => t.content.type === 'shell');
      assert.equal(shells.length, 3, 'a third, separate shell tab was opened');

      // Preview tab: iframe only, actions move to ⋮.
      await act(async () => {
        (q('[data-debug-id="aux-tab-preview__srv:3000"]') as any).click();
        await settle();
      });
      const frame = q('[data-debug-id="workbench-preview-iframe"]') as any;
      assert.ok(frame);
      assert.equal(frame.getAttribute('src'), 'https://preview.example/p/srv/');
      assert.equal(q('[data-debug-id="workbench-preview-toolbar"]'), null);
      await act(async () => {
        (q('[data-debug-id="aux-overflow-menu-btn-agent:agent-a"]') as any).click();
        await settle();
      });
      for (const id of ['preview-reload', 'preview-copy-url', 'preview-open-external', 'preview-go-to-path']) {
        assert.ok(q(`[data-debug-id="aux-menu-action-${id}"]`), `⋮ has ${id}`);
      }
    } finally {
      await act(async () => root.unmount());
      store.dispatch(heimdallApi.util.resetApiState());
    }
  });
});

test('clean aux tabs: surfaces no longer render their own header chrome', () => {
  const read = (p: string) => fs.readFileSync(path.join(REPO_ROOT, p), 'utf8');
  assert.doesNotMatch(read('src/ui/components/workbench/AgentPtyWorkbenchPane.tsx'), /workbench-agent-pty-header|workbench-agent-pty-selector|workbench-agent-pty-open-chat/);
  assert.doesNotMatch(read('src/ui/components/workbench/ShellWorkbenchPane.tsx'), /workbench-shell-toolbar|workbench-shell-session-select|NewShellDialog/);
  assert.doesNotMatch(read('src/ui/components/workbench/PreviewWorkbenchPane.tsx'), /workbench-preview-toolbar/);
  const chat = read('src/ui/components/workbench/AgentChatPane.tsx');
  assert.match(chat, /\{!isAuxSubagent \? \(\s*<header/, 'sub-agent chat renders no header');
  assert.match(chat, /projectId && !isAuxSubagent/, 'sub-agent chat renders no project chip');
  assert.doesNotMatch(chat, /workbench-chain-overview-popup/, 'floating overview popup is gone');
  assert.match(read('src/ui/components/auxiliary/AuxTabContent.tsx'), /hideTitleBar=\{true\}/);
});

test('workspace: URL <-> layout sync (pane set in the URL, replace pushes, no loops), split groups, mobile sheet', async () => {
  await withDom(async (dom) => {
    const { createRoot } = await import('react-dom/client');
    const { act } = await import('react');
    const { Provider } = await import('react-redux');
    const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
    const layout = await import('../src/ui/store/workspaceLayoutSlice.ts');
    const { setAuxPaneOpen } = await import('../src/ui/store/auxPanesSlice.ts');
    const { readGroupIndex } = await import('../src/ui/store/splitGroups.ts');
    const { Workspace } = await import('../src/ui/components/mainWorkspace/Workspace.tsx');
    const { ShortcutProvider } = await import('../src/ui/services/shortcuts/ShortcutContext.tsx');

    const store = await makeStore();
    const doc = dom.window.document;
    const root = createRoot(doc.getElementById('root')!);
    const settle = () => new Promise((r) => setTimeout(r, 40));
    const go = async (hash: string) => {
      await act(async () => {
        dom.window.location.hash = hash;
        dom.window.dispatchEvent(new dom.window.Event('hashchange'));
        await settle();
      });
    };
    let replaces = 0;
    const origReplace = dom.window.history.replaceState.bind(dom.window.history);
    dom.window.history.replaceState = (...args: any[]) => {
      replaces += 1;
      return origReplace(...(args as [any, string, string]));
    };
    const render = (isMobile = false) =>
      root.render(React.createElement(
        Provider,
        { store },
        React.createElement(ShortcutProvider, {}, React.createElement(Workspace, { isMobile })),
      ));
    try {
      await act(async () => {
        render();
        await settle();
      });
      // Legacy single-id URL = the 1-pane case.
      assert.deepEqual(layout.selectMainAgentIds(store.getState()), ['agent-a']);
      assert.equal(replaces, 0, 'a URL-driven layout is never echoed back');

      // In-app split -> URL replaced with the pane set + focused.
      await act(async () => {
        store.dispatch(layout.splitMainPane({ targetPaneId: 'pane-1', direction: 'right', agentInstanceId: 'agent-b' }));
        await settle();
      });
      assert.equal(dom.window.location.hash, '#/conversations/agent-a+agent-b?focused=agent-b');
      const afterSplit = replaces;
      await act(async () => {
        await settle();
      });
      assert.equal(replaces, afterSplit, 'no ping-pong after the replace');
      assert.deepEqual(readGroupIndex(), [['agent-a', 'agent-b']], 'the split is saved as a group');

      // Focus change -> only ?focused= changes.
      await act(async () => {
        store.dispatch(layout.setFocusedMainPane('pane-1'));
        await settle();
      });
      assert.equal(dom.window.location.hash, '#/conversations/agent-a+agent-b?focused=agent-a');

      // Opening an agent outside the group -> its single view; the group stays saved.
      await go('#/conversations/agent-c');
      assert.deepEqual(layout.selectMainAgentIds(store.getState()), ['agent-c']);
      assert.deepEqual(readGroupIndex(), [['agent-a', 'agent-b']]);

      // Opening an agent that is in a saved group -> the whole group, focused on it.
      await go('#/conversations/agent-b');
      assert.match(dom.window.location.hash, /^#\/conversations\/agent-a\+agent-b\?focused=agent-b$/);
      assert.deepEqual(layout.selectMainAgentIds(store.getState()), ['agent-a', 'agent-b']);
      assert.equal(layout.selectFocusedMainAgentId(store.getState()), 'agent-b');

      // Mobile: Main panes page sideways; the aux opens as a full-screen sheet
      // showing the FOCUSED agent's strip.
      await act(async () => {
        store.dispatch(setAuxPaneOpen({ treeId: { kind: 'agent', agentInstanceId: 'agent-b' }, open: true, hasChain: false }));
        render(true);
        await settle();
      });
      assert.ok(doc.querySelector('[data-debug-id="workspace-mobile-pager"]'));
      assert.equal(doc.querySelectorAll('[data-debug-id^="workspace-mobile-page-"]').length, 2);
      const dock = doc.querySelector('[data-debug-id="aux-dock"]');
      assert.ok(dock, 'aux dock rendered');
      assert.equal(dock!.getAttribute('data-aux-tree'), 'agent:agent-b', 'split view shows the focused agent strip');
      assert.equal(dock!.getAttribute('data-aux-mobile-sheet'), 'true');
      assert.match(dock!.className, /translate-x-0/, 'mobile aux enters from the right edge');
      assert.doesNotMatch(dock!.className, /translate-y-/, 'mobile aux is not a bottom sheet');
      const mainDots = doc.querySelector('[data-debug-id="workspace-mobile-swipe-indicators"]');
      const auxDots = doc.querySelector('[data-debug-id="aux-mobile-swipe-indicators"]');
      assert.equal(mainDots?.getAttribute('aria-label'), 'Swipe page 2 of 4');
      assert.equal(auxDots?.getAttribute('aria-label'), 'Swipe page 3 of 4');
      assert.equal(mainDots?.querySelectorAll('[data-active="true"]').length, 1);
      assert.equal(auxDots?.querySelectorAll('[data-active="true"]').length, 1);
      assert.match(mainDots?.className || '', /h-4/, 'indicator reserves layout space instead of floating over content');
      assert.match(auxDots?.className || '', /h-4/, 'aux indicator reserves layout space instead of floating over content');
      assert.equal(dom.window.localStorage.getItem('heimdall:workspace-layout:v1'), null, 'no global layout key');
    } finally {
      await act(async () => root.unmount());
      store.dispatch(heimdallApi.util.resetApiState());
    }
  });
});

test('the aux tab strip shares the top chrome height and button size, so its icons line up with the side-panel toggle', async () => {
  const { renderToStaticMarkup } = await import('react-dom/server');
  const { AuxTabStrip } = await import('../src/ui/components/auxiliary/AuxTabStrip.tsx');
  const { TOP_CHROME_HEIGHT, chromeIconButtonSizeClass } = await import('../src/ui/components/shell/shellChrome.ts');
  const html = renderToStaticMarkup(React.createElement(AuxTabStrip, {
    treeKey: 't1', tabs: [], activeTabId: undefined, onSelectTab: () => {}, onCloseTab: () => {}, onOpenNewTab: () => {},
    onToggleMaximize: () => {}, onCloseDock: () => {},
  }));
  assert.equal(TOP_CHROME_HEIGHT, 48);
  const strip = /<div data-debug-id="aux-tab-strip-t1" class="([^"]+)"/.exec(html)?.[1] || '';
  assert.match(strip, /(^|\s)h-12(\s|$)/, 'the strip is as tall as the top chrome row (48px)');
  for (const id of ['aux-overflow-menu-btn-t1', 'aux-maximize-btn-t1']) {
    const button = new RegExp(`<button[^>]*data-debug-id="${id}"[^>]*class="([^"]+)"`).exec(html)?.[1]
      || new RegExp(`<button[^>]*class="([^"]+)"[^>]*data-debug-id="${id}"`).exec(html)?.[1] || '';
    for (const cls of chromeIconButtonSizeClass(false).split(' ')) assert.ok(button.split(/\s+/).includes(cls), `${id} has ${cls}`);
  }
});
