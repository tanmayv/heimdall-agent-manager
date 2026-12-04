import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import React from 'react';

const json = (body: any, status = 200) => ({
  ok: status < 400, status, headers: { get: () => 'application/json' },
  text: async () => JSON.stringify(body), json: async () => body,
});
const chain = (id: string, extra = {}) => ({
  chain_id: id, title: `Title ${id}`, status: 'active', project_id: '',
  updated_at: '2026-10-01T00:00:00Z', coordinator_agent_instance_id: 'coord', ...extra,
});
const group = (rows: any[], next: string | null = null, key = 'all', label = 'All chains', total = rows.length) =>
  ({ group_key: key, label, total, items: rows, next_cursor: next });
const page = (rows: any[], next: string | null = null) => json({ data: [group(rows, next)] });
const continuation = (rows: any[], next: string | null = null, key = 'all') => json({ data: group(rows, next, key, '', 0) });
const deferred = () => {
  let resolve!: (value: any) => void;
  const promise = new Promise<any>(r => { resolve = r; });
  return { resolve, promise };
};

async function fixture(run: (f: any) => Promise<void>, reply: (url: URL, init: any) => any) {
  const { JSDOM } = await import('jsdom');
  const dom = new JSDOM('<!doctype html><div id="root"></div>', { url: 'http://localhost/#/home' });
  dom.window.HTMLElement.prototype.scrollIntoView = () => {};
  const names = ['window', 'document', 'HTMLElement', 'localStorage', 'navigator', 'fetch', 'IntersectionObserver', 'requestAnimationFrame', 'cancelAnimationFrame'];
  const prior = new Map(names.map(name => [name, Object.getOwnPropertyDescriptor(globalThis, name)]));
  for (const name of ['window', 'document', 'HTMLElement', 'localStorage', 'navigator']) {
    Object.defineProperty(globalThis, name, { configurable: true, writable: true, value: name === 'window' ? dom.window : (dom.window as any)[name] });
  }
  (globalThis as any).IS_REACT_ACT_ENVIRONMENT = true;
  const observers: any[] = [];
  class IO {
    target: any; disconnected = false; callback: any; options: any;
    constructor(callback: any, options: any) { this.callback = callback; this.options = options; observers.push(this); }
    observe(target: any) { this.target = target; }
    disconnect() { this.disconnected = true; }
    unobserve() {}
    fire(ratio = 1) { this.callback([{ isIntersecting: ratio > 0, intersectionRatio: ratio, target: this.target }]); }
  }
  (globalThis as any).IntersectionObserver = IO;
  (globalThis as any).requestAnimationFrame = (cb: any) => setTimeout(cb, 0);
  (globalThis as any).cancelAnimationFrame = clearTimeout;
  const requests: URL[] = [];
  (globalThis as any).fetch = (input: any, init: any = {}) => {
    const url = new URL(String(input?.url ?? input), 'http://localhost');
    requests.push(url);
    return Promise.resolve(reply(url, init));
  };
  const { createRoot } = await import('react-dom/client');
  const { act } = await import('react');
  const { Provider } = await import('react-redux');
  const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
  const { SidebarTaskChains } = await import('../src/ui/components/shell/SidebarTaskChains.tsx');
  const { AuthUserProvider } = await import('../src/ui/components/auth/AuthUserContext.tsx');
  const { configureStore } = await import('@reduxjs/toolkit');
  const vault = (await import('../src/ui/store/vaultSlice.ts')).default;
  const searchTitle = (await import('../src/ui/store/searchTitleSlice.ts')).default;
  const store = configureStore({
    reducer: { vault, searchTitle, [heimdallApi.reducerPath]: heimdallApi.reducer },
    middleware: g => g({ serializableCheck: false }).concat(heimdallApi.middleware),
  });
  const root = createRoot(dom.window.document.getElementById('root')!);
  const scrollRoot = dom.window.document.createElement('div');
  dom.window.document.body.append(scrollRoot);
  let props = { scrollRoot, active: true, currentPath: '/home', onNavigate: () => {}, userId: 'sidebar-test-owner' };
  let palette: React.ReactNode;
  scrollRoot.append(dom.window.document.getElementById('root')!);
  const render = async (next = {}) => {
    props = { ...props, ...next };
    await act(async () => root.render(React.createElement(Provider, { store },
      React.createElement(AuthUserProvider, { value: { user_id: props.userId } },
        React.createElement(SidebarTaskChains, props), palette))));
  };
  const renderPalette = async (chainGroups: import('../src/ui/api/endpoints/tasks.ts').ChainProjectGroup[], onNavigate: (route: string) => void) => {
    const { CommandPalette } = await import('../src/ui/components/ui/patterns/CommandPalette.tsx');
    palette = React.createElement(CommandPalette, { open: true, onClose: () => {}, onNavigate, chainGroups, actions: [] });
    await render();
  };
  const wait = async (predicate: () => boolean) => {
    for (let i = 0; i < 100; i++) {
      if (predicate()) return;
      await act(async () => { await new Promise<void>(resolve => setImmediate(resolve)); });
    }
    throw Error('condition timed out');
  };
  const doc = dom.window.document;
  const rows = () => Array.from(doc.querySelectorAll('[data-debug-id^="sidebar-chain-row-"]')).map((el: any) => el.getAttribute('data-debug-id').slice('sidebar-chain-row-'.length));
  const observer = (key?: string) => observers.filter(o => o.target && !o.disconnected &&
    (!key || o.target.closest('[data-chain-group]')?.getAttribute('data-chain-group') === key)).at(-1);
  const fire = async (key?: string) => { await act(async () => observer(key)?.fire()); };
  const choose = async (name: string) => await act(async () => {
    const label = Array.from(doc.querySelectorAll('label')).find(el => el.textContent.trim() === name);
    assert.ok(label, name);
    label.querySelector('input')!.click();
  });
  const button = (name: string) => Array.from(doc.querySelectorAll('button')).find(el =>
    (el.getAttribute('aria-label') || el.textContent.trim()).startsWith(name));
  const press = async (name: string) => await act(async () => {
    const target = button(name);
    assert.ok(target, name);
    target.click();
  });
  const click = async (id: string) => { await act(async () => (doc.querySelector(`[data-debug-id="${id}"]`) as any).click()); };
  try { await run({ dom, doc, store, act, render, wait, rows, observer, fire, click, requests, scrollRoot, button, press, choose, renderPalette }); }
  finally {
    await act(async () => { root.unmount(); store.dispatch(heimdallApi.util.resetApiState()); });
    dom.window.close();
    for (const name of names) { const descriptor = prior.get(name); if (descriptor) Object.defineProperty(globalThis, name, descriptor); else delete (globalThis as any)[name]; }
  }
}

test('sidebar pages share the nav root, fill through exhaustion, dedupe rows and in-flight requests', async () => {
  const pending = deferred();
  await fixture(async f => {
    await f.render();
    await f.wait(() => f.rows().length === 2);
    assert.equal(f.observer().options.root, f.scrollRoot);
    assert.equal(f.requests.length, 1);
    assert.equal(f.requests[0].searchParams.get('group_by'), 'none');
    assert.equal(f.requests[0].searchParams.get('per_group'), '5');
    await f.fire();
    await f.act(async () => { f.observer()?.fire(); f.observer()?.fire(); });
    assert.equal(f.requests.length, 2);
    await f.act(async () => pending.resolve(continuation([chain('b'), chain('c')], 'cursor-2')));
    await f.wait(() => f.rows().length === 3);
    assert.deepEqual(f.rows(), ['a', 'b', 'c']);
    await f.fire(); // reattached even while the foot stays visible: viewport fill
    await f.wait(() => f.rows().length === 4);
    assert.deepEqual(f.rows(), ['a', 'b', 'c', 'd']);
    assert.equal(f.observer(), undefined);
    await f.fire();
    assert.equal(f.requests.length, 3);
    assert.deepEqual(f.requests.map((u: URL) => u.searchParams.get('cursor')), [null, 'cursor-1', 'cursor-2']);
    await f.render({ active: false }); await f.render({ active: true });
    assert.equal(f.requests.length, 3, 'collapse/reopen does not reset the list');
  }, url => {
    const cursor = url.searchParams.get('cursor');
    if (!cursor) return page([chain('a'), chain('b')], 'cursor-1');
    if (cursor === 'cursor-1') return pending.promise;
    return continuation([chain('d')]);
  });
});

test('loading, initial error/explicit retry, paging error retention and exhaustion/empty are distinct', async () => {
  const pending = deferred(); let attempt = 0; let failPage = true;
  await fixture(async f => {
    await f.render();
    assert.match(f.doc.body.textContent, /Loading task chains/);
    await f.act(async () => pending.resolve(json({ error: { message: 'fail' } }, 503)));
    await f.wait(() => Boolean(f.doc.querySelector('[data-debug-id="sidebar-chain-retry"]')));
    assert.equal(f.doc.querySelector('[data-debug-id="sidebar-chain-empty"]'), null);
    assert.equal(f.observer(), undefined);
    await f.click('sidebar-chain-retry');
    await f.wait(() => f.rows().length === 1);
    await f.fire();
    await f.wait(() => /Could not load more/.test(f.doc.body.textContent));
    assert.deepEqual(f.rows(), ['a']);
    assert.equal(f.observer(), undefined, 'paging failure waits for explicit retry');
    failPage = false;
    await f.click('sidebar-chain-retry');
    await f.wait(() => f.rows().length === 2);
    assert.deepEqual(f.rows(), ['a', 'b']);
  }, url => {
    if (!url.searchParams.get('cursor')) return ++attempt === 1 ? pending.promise : page([chain('a')], 'next');
    return failPage ? json({ error: { message: 'fail page' } }, 503) : continuation([chain('b')]);
  });
  await fixture(async f => {
    await f.render();
    await f.wait(() => Boolean(f.doc.querySelector('[data-debug-id="sidebar-chain-empty"]')));
    assert.match(f.doc.body.textContent, /No task chains yet/);
    assert.equal(f.requests.length, 1);
    assert.equal(f.observer(), undefined);
  }, () => page([]));
});

test('creation refresh cancels paging, drops late old pages and dedupes local/WS echoes; unrelated events do not fetch', async () => {
  const pending = deferred(); let initial = 0;
  await fixture(async f => {
    const { announceTaskChainCreated } = await import('../src/ui/api/taskChainCreationEvents.ts');
    const { handleUserWsEvent, resetQueuedInvalidations } = await import('../src/ui/api/wsInvalidation.ts');
    const { tasksApi } = await import('../src/ui/api/endpoints/tasks.ts');
    await f.render();
    await f.wait(() => f.rows().length === 1);
    await f.fire();
    const signal = pendingSignal!;
    await f.act(async () => announceTaskChainCreated('chain-fresh-from-creation'));
    await f.wait(() => f.rows().includes('new'));
    assert.equal(signal.aborted, true);
    await f.act(async () => pending.resolve(continuation([chain('late-old')])));
    assert.deepEqual(f.rows(), ['new']);
    const n = f.requests.length;
    await f.act(async () => {
      handleUserWsEvent(f.store.dispatch, { type: 'resource_changed', resource: 'task_chain', resource_id: 'chain-fresh-from-creation', change: 'created' });
      handleUserWsEvent(f.store.dispatch, { type: 'resource_changed', resource: 'task_chain', resource_id: 'new', change: 'updated' });
      f.store.dispatch(tasksApi.util.invalidateTags(['ChainList', 'Chain']));
    });
    assert.equal(f.requests.length, n);
    assert.equal(f.requests.some((u: URL) => /\/tasks/.test(u.pathname)), false, 'no per-row tasks request');
    resetQueuedInvalidations();
  }, (url, init) => {
    if (url.searchParams.get('cursor')) { pendingSignal = init.signal; return pending.promise; }
    return ++initial === 1 ? page([chain('old')], 'next') : page([chain('new')]);
  });
});
let pendingSignal: AbortSignal | undefined;

test('malformed or cyclic cursor is a retryable error, never automatic looping', async () => {
  await fixture(async f => {
    await f.render(); await f.wait(() => f.rows().length === 1);
    await f.fire();
    await f.wait(() => Boolean(f.doc.querySelector('[data-debug-id="sidebar-chain-retry"]')));
    assert.deepEqual(f.rows(), ['a']);
    assert.equal(f.requests.length, 2);
    assert.equal(f.observer(), undefined);
  }, url => !url.searchParams.get('cursor') ? page([chain('a')], 'same') : continuation([chain('b')], 'same'));
});

test('rows retain chain-addressed links, coordinator detail fallback and locked-title shielding', async () => {
  let navigated = 0;
  await fixture(async f => {
    await f.render({ onNavigate: () => { navigated++; } });
    await f.wait(() => f.rows().length === 3);
    assert.doesNotMatch(f.doc.body.textContent, /vault:v2|ciphertext|Project subtitle/);
    assert.equal(f.doc.querySelector('[data-debug-id="sidebar-chain-row-a"]').getAttribute('href'), '#/conversations/chain:a');
    await f.click('sidebar-chain-row-a');
    assert.equal(f.dom.window.location.hash, '#/conversations/chain:a');
    await f.click('sidebar-chain-row-b');
    assert.equal(f.dom.window.location.hash, '#/conversations/chain:b');
    await f.click('sidebar-chain-row-c');
    assert.equal(f.dom.window.location.hash, '#/chains/c');
    assert.equal(navigated, 3, 'mobile drawer closes after selecting a chain');
    assert.deepEqual(f.requests.map((u: URL) => u.pathname), [
      '/api/v1/task-chains', '/api/v1/task-chains/b/conversation', '/api/v1/task-chains/c/conversation',
    ], 'selection resolves only the conversation, never full chain detail');
  }, url => {
    if (url.pathname.endsWith('/task-chains/b/conversation')) return json({ data: { chain_id: 'b', coordinator_agent_instance_id: 'coord-b' } });
    if (url.pathname.endsWith('/task-chains/c/conversation')) return json({ data: { chain_id: 'c' } });
    return page([chain('a', { title: 'vault:v2:7e57000000000001:e1:ciphertext', project_name: 'Project subtitle' }), chain('b', { coordinator_agent_instance_id: '' }), chain('c', { coordinator_agent_instance_id: '' })]);
  });
});

test('the real create mutation refreshes once on success, ignores failure and coalesces its WS echo', async () => {
  let initial = 0; let failCreate = false;
  await fixture(async f => {
    const { tasksApi } = await import('../src/ui/api/endpoints/tasks.ts');
    const { handleUserWsEvent, resetQueuedInvalidations } = await import('../src/ui/api/wsInvalidation.ts');
    await f.render(); await f.wait(() => f.rows().includes('before-create'));
    await f.act(async () => {
      await f.store.dispatch(tasksApi.endpoints.createTaskChain.initiate({ title: 'Created chain' })).unwrap();
    });
    await f.wait(() => f.rows().includes('after-create'));
    const listCount = () => f.requests.filter((u: URL) => u.searchParams.has('group_by')).length;
    assert.equal(listCount(), 2);
    await f.act(async () => handleUserWsEvent(f.store.dispatch, {
      type: 'resource_changed', resource: 'task_chain', resource_id: 'real-created-chain', change: 'created',
    }));
    assert.equal(listCount(), 2, 'success plus its WS echo cause one refresh');
    failCreate = true;
    await f.act(async () => { await f.store.dispatch(tasksApi.endpoints.createTaskChain.initiate({ title: 'Failed chain' })); });
    assert.equal(listCount(), 2, 'a failed creation cannot refresh');
    await f.act(async () => handleUserWsEvent(f.store.dispatch, {
      type: 'resource_changed', resource: 'task_chain', resource_id: 'remote-created-chain', change: 'created',
    }));
    await f.wait(() => listCount() === 3);
    resetQueuedInvalidations();
  }, (url, init) => {
    if (init.method === 'POST') return failCreate ? json({ error: { message: 'creation failed' } }, 503) : json({ data: { chain_id: 'real-created-chain' } });
    return ++initial === 1 ? page([chain('before-create')]) : page([chain('after-create')]);
  });
});

test('a grouped list uses one initial request and pages only the visible, expanded group', async () => {
  const pending = deferred();
  const a = 'project:ham';
  const b = 'project:client';
  const c = 'project:exhausted';
  const cursor = 'opaque:ham/+123=';
  await fixture(async f => {
    f.dom.window.localStorage.setItem('sidebar-chain-preferences:sidebar-test-owner',
      JSON.stringify({ mode: 'project', filters: ['open', 'pending'], projects: ['ham', 'client'] }));
    await f.render();
    await f.wait(() => f.rows().length === 3);
    assert.equal(f.requests.length, 1, 'rendering more than one group does not add requests');
    assert.equal(f.button('Heimdall Agent Manager').textContent, 'Heimdall Agent Manager· 16');
    assert.equal(f.button('Client Platform').textContent, 'Client Platform· 12');
    assert.equal(f.observer(a).options.root, f.scrollRoot);
    assert.equal(f.observer(a).options.rootMargin, undefined, 'waits until the end is actually visible');
    assert.ok(f.observer(b));
    assert.equal(f.observer(c), undefined, 'an exhausted first page has no observer');
    await f.press('Client Platform');
    assert.equal(f.button('Client Platform').getAttribute('aria-expanded'), 'false');
    assert.equal(f.observer(b), undefined);
    assert.deepEqual(f.rows(), ['a1', 'c1']);
    const observerA = f.observer(a);
    await f.act(async () => observerA.fire(0));
    assert.equal(f.requests.length, 1, 'out-of-view ends never request a page');
    await f.act(async () => { observerA.fire(); observerA.fire(); });
    assert.equal(f.requests.length, 2);
    const query = f.requests[1].searchParams;
    assert.equal(query.get('group'), a);
    assert.equal(query.get('cursor'), cursor);
    assert.equal(query.get('project'), 'client,ham');
    assert.equal(query.get('filter'), 'open,pending');
    assert.equal(query.get('group_by'), 'project');
    assert.match(f.doc.querySelector('[data-chain-group="project:ham"]').textContent, /Loading more chains/);
    await f.act(async () => pending.resolve(continuation([chain('a2')], null, a)));
    await f.wait(() => f.rows().includes('a2'));
    assert.equal(f.button('Heimdall Agent Manager').textContent, 'Heimdall Agent Manager· 16', 'page does not replace snapshot total');
    assert.equal(f.observer(a), undefined);
    await f.act(async () => observerA.fire());
    await f.press('Client Platform');
    assert.equal(f.requests.length, 2, 'opening a group does not fetch before intersection');
    await f.fire(b);
    await f.wait(() => f.rows().includes('b2'));
    assert.equal(f.requests[2].searchParams.get('group'), b);
    assert.equal(f.requests[2].searchParams.get('cursor'), 'cursor-client');
    assert.deepEqual(f.rows(), ['a1', 'a2', 'b1', 'b2', 'c1']);
    assert.equal(f.observer(), undefined);
    assert.ok(f.requests.every((url: URL) => url.pathname === '/api/v1/task-chains'), 'no per-chain or per-group first-page requests');
  }, url => {
    if (url.searchParams.get('group') === a) return pending.promise;
    if (url.searchParams.get('group') === b) return continuation([chain('b2')], null, b);
    return json({ data: [
      group([chain('a1')], cursor, a, 'Heimdall Agent Manager', 16),
      group([chain('b1')], 'cursor-client', b, 'Client Platform', 12),
      group([chain('c1')], null, c, 'Other'),
    ] });
  });
});

test('preferences survive an account round-trip, reset, and discard old-scope pages', async () => {
  const pending = deferred();
  let oldSignal: AbortSignal;
  await fixture(async f => {
    await f.render();
    await f.wait(() => f.rows().includes('default'));
    await f.fire();
    await f.press('Group and filter chains');
    await f.wait(() => Boolean(f.doc.querySelector('fieldset input[type=checkbox]')));
    await f.choose('Pending work');
    await f.wait(() => f.rows().includes('pending'));
    assert.equal(oldSignal.aborted, true);
    await f.act(async () => pending.resolve(continuation([chain('old-scope')])));
    assert.deepEqual(f.rows(), ['pending']);
    await f.choose('Has active agents');
    await f.choose('Client Platform');
    assert.equal(f.button('Group and filter chains').getAttribute('aria-label'), 'Group and filter chains (2 active filters)');
    await f.press('Done');
    await f.render({ userId: 'second-owner' });
    await f.wait(() => f.rows().includes('default'));
    assert.equal(f.button('Group and filter chains').getAttribute('aria-label'), 'Group and filter chains');
    await f.render({ userId: 'sidebar-test-owner' });
    await f.wait(() => f.rows().includes('pending'));
    assert.equal(f.button('Group and filter chains').getAttribute('aria-label'), 'Group and filter chains (2 active filters)');
    const restored = f.requests.filter((url: URL) => url.searchParams.get('group_by') === 'pending').at(-1).searchParams;
    assert.equal(restored.get('project'), 'proj_client');
    assert.equal(restored.get('filter'), 'active_agents');
    await f.press('Group and filter chains');
    await f.press('Reset');
    await f.wait(() => f.rows().includes('default'));
    assert.equal(f.button('Group and filter chains').getAttribute('aria-label'), 'Group and filter chains');
    assert.deepEqual(JSON.parse(f.dom.window.localStorage.getItem('sidebar-chain-preferences:sidebar-test-owner')),
      { mode: 'none', filters: [], projects: [] });
  }, (url, init) => {
    if (url.pathname.endsWith('/projects')) return json({
      data: [{ project_id: 'proj_client', name: 'Client Platform' }],
      page: { has_more: false, next_cursor: null },
    });
    if (url.searchParams.has('cursor')) { oldSignal = init.signal; return pending.promise; }
    if (url.searchParams.get('group_by') === 'pending') {
      return json({ data: [group([chain('pending')], null, 'pending', 'With pending work')] });
    }
    return page([chain('default')], 'old-cursor');
  });
});

test('project filters can select a project beyond the first page', async () => {
  const cursor = 'projects/page+2';
  const projects = Array.from({ length: 50 }, (_, i) => ({ project_id: 'project_' + i, name: 'Project ' + i }));
  const target = { project_id: 'project_50', name: 'Project 51 on page two' };
  const path = '/api/v1/projects';
  await fixture(async f => {
    await f.render();
    await f.press('Group and filter chains');
    await f.wait(() => Array.from(f.doc.querySelectorAll('label')).some((label: any) => label.textContent.includes(target.name)));
    const projectRequests = f.requests.filter((url: URL) => url.pathname === path);
    assert.deepEqual(projectRequests.map((url: URL) => url.searchParams.get('cursor')), [null, cursor]);
    await f.choose(target.name);
    await f.wait(() => f.rows().includes('second-page-project-chain'));
    const filteredRequest = f.requests.find((url: URL) => url.searchParams.get('project') === target.project_id);
    assert.equal(filteredRequest?.searchParams.get('group_by'), 'none');
  }, url => {
    if (url.pathname === path) {
      return url.searchParams.get('cursor') === cursor
        ? json({ data: [target], page: { has_more: false, next_cursor: null } })
        : json({ data: projects, page: { has_more: true, next_cursor: cursor } });
    }
    return url.searchParams.get('project') === target.project_id
      ? page([chain('second-page-project-chain')])
      : page([chain('unfiltered-chain')]);
  });
});

test('an overlapping sidebar row keeps the palette preview coordinator and opens directly', async () => {
  const preview = chain('overlap', {
    title: 'Preview title', project_id: 'proj_ham', project_name: 'Heimdall',
    coordinator_agent_instance_id: 'preview-coordinator',
  });
  await fixture(async f => {
    const { fetchSidebarTaskChainGroups } = await import('../src/ui/api/endpoints/tasks.ts');
    const { mergePaletteChainGroups } = await import('../src/ui/components/shell/paletteChainGroups.ts');
    const previews = await fetchSidebarTaskChainGroups(new AbortController().signal);
    let sidebar: import('../src/ui/api/endpoints/tasks.ts').ChainListItem[] = [];
    await f.render({ onChainsChange: (loaded: typeof sidebar) => { sidebar = loaded; } });
    await f.wait(() => sidebar.length === 1);
    assert.equal(sidebar[0].coordinatorAgentInstanceId, '', 'the grouped reply never supplied a coordinator');
    const groups = mergePaletteChainGroups(previews, sidebar);
    const routes: string[] = [];
    await f.renderPalette(groups, (route: string) => routes.push(route));
    const option = Array.from(f.doc.querySelectorAll('[role=option]')).find(
      (el: any) => el.textContent.includes('Current sidebar title'),
    ) as HTMLElement | undefined;
    assert.ok(option, 'the palette uses the grouped row title');
    const countBeforeActivation = f.requests.length;
    await f.act(async () => option.click());
    assert.deepEqual(routes, ['/conversations/chain:overlap']);
    assert.deepEqual(f.requests.slice(countBeforeActivation), [], 'no chain summary fetch on activation');
  }, url => {
    if (url.searchParams.has('group_by')) {
      const { coordinator_agent_instance_id: _absent, ...row } = preview;
      return page([{ ...row, title: 'Current sidebar title' }]);
    }
    if (url.pathname === '/api/v1/task-chains') {
      return json({ data: [{ project_id: 'proj_ham', project_name: 'Heimdall', chains: [preview] }] });
    }
    if (url.pathname === '/api/v1/task-chains/overlap') {
      return json({ data: { chain_id: 'overlap', coordinator_agent_instance_id: 'preview-coordinator' } });
    }
    return json({ data: {} });
  });
});
