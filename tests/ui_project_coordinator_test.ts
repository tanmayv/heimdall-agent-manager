// A project with its own coordinator: chain groups, the sidebar's projects, which
// chain a message belongs to, and the chat filtered to one chain.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_project_coordinator_test.ts

import './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import React from 'react';
import {
  CHAIN_START_MS, chainsByMessage, groupProjectChains, messagesForChain, projectChainGlyph, projectChainLine, projectChainMeta,
  projectStatus, sidebarProjects,
} from '../src/ui/components/projects/projectChains.ts';
import { coordinatorPeer } from '../src/ui/components/chat/types.ts';
import type { ChainListItem } from '../src/ui/api/endpoints/tasks.ts';
import type { ChainIndicators } from '../src/ui/api/endpoints/chainIndicators.ts';

const NOW = Date.parse('2026-12-31T12:00:00Z');
const facts = (id: string, tasks: Partial<ChainIndicators['tasks']> = {}, extra: Partial<ChainIndicators> = {}): ChainIndicators => ({
  chainId: id,
  tasks: { total: 0, done: 0, inReview: 0, inProgress: 0, ready: 0, backlog: 0, blocked: 0, cancelled: 0, ...tasks },
  // The project's coordinator runs every chain, so at least one agent is always up.
  needsYou: 0, agentsRunning: 1, agentsStopped: 0, unread: 0, unreadOther: 0, toLand: 0, artifacts: 0, prs: 0, lastActivityAt: '2026-12-31T11:56:00Z', ...extra,
});
const chain = (id: string, indicators: ChainIndicators, extra: Partial<ChainListItem> = {}): ChainListItem => ({
  chainId: id, title: `Title ${id}`, status: 'active', updatedAt: '2026-12-31T11:00:00Z', createdAt: '2026-12-31T10:00:00Z',
  coordinatorAgentInstanceId: 'inst_c', projectId: 'p1', projectName: 'P', taskCount: 0, completedTaskCount: 0,
  userValidationCount: 0, hasUserValidation: false, isPinned: false, pinnedAt: '', indicators, ...extra,
});
const ROWS = [
  chain('home', facts('home')),
  chain('ask', facts('ask', { total: 3 }, { needsYou: 1 })),
  chain('work', facts('work', { total: 5, done: 2, inProgress: 1, inReview: 1, cancelled: 1 })),
  chain('later', facts('later', { total: 4, backlog: 4 })),
  chain('stuck', facts('stuck', { total: 2, blocked: 1, backlog: 1 })),
  chain('done', facts('done', { total: 2, done: 2 }), { status: 'completed' }),
];

test('chains group by what they need; the coordinator running does not make one look busy', () => {
  const groups = groupProjectChains(ROWS, c => c.indicators, 'home');
  assert.deepEqual(groups.map(g => [g.id, g.rows.map(r => r.chain.chainId)]), [
    ['waiting', ['ask']], ['working', ['work']], ['idle', ['later', 'stuck']], ['resolved', ['done']],
  ]);
});

test('a chain row says its state in words, its progress without cancelled tickets, and its age', () => {
  const by = new Map(ROWS.map(c => [c.chainId, c]));
  const line = (id: string) => projectChainLine(by.get(id)!, by.get(id)!.indicators);
  assert.equal(line('ask'), '1 item needs you');
  assert.equal(line('work'), '1 in progress, 1 in review');
  assert.equal(line('later'), 'Not started');
  assert.equal(line('stuck'), '1 ticket blocked');
  assert.equal(line('done'), '');
  assert.notEqual(projectChainGlyph({ status: 'cancelled' }, undefined).icon, projectChainGlyph({ status: 'completed' }, undefined).icon, 'cancelled is not ticked off');
  assert.equal(projectChainMeta(by.get('work')!, by.get('work')!.indicators, NOW), '2/4 · 4m');
  assert.equal(projectChainMeta(by.get('done')!, by.get('done')!.indicators, NOW), '4m');
});

test('a project line leads with what needs you and never counts the home chain as work', () => {
  const rows = (ids: string[]) => ROWS.filter(c => ids.includes(c.chainId)).map(c => ({ chain: c, indicators: c.indicators }));
  const led = { coordinator_chain_id: 'home' };
  assert.equal(projectStatus(led, rows(['home', 'ask', 'work'])).text, '1 needs you · 1 chain working');
  assert.equal(projectStatus(led, rows(['home', 'work'])).text, '1 chain working');
  assert.equal(projectStatus(led, rows(['home', 'later'])).text, '1 open chain');
  assert.equal(projectStatus(led, rows(['home'])).text, 'Quiet');
  assert.equal(projectStatus({}, []).text, 'No coordinator yet');
});

test('a question in the home chain shows on the project line', () => {
  const home = ROWS.find(c => c.chainId === 'home')!;
  const asked = [{ chain: home, indicators: { ...home.indicators!, needsYou: 1 } }];
  assert.equal(projectStatus({ coordinator_chain_id: 'home' }, asked).text, '1 needs you');
});

test('the sidebar lists active projects, coordinated ones first, without the loose-chats project', () => {
  assert.deepEqual(sidebarProjects([
    { project_id: 'a', state: 'active' }, { project_id: 'conv', slug: 'conversation', state: 'active' },
    { project_id: 'old', state: 'archived', coordinator_chain_id: 'x' }, { project_id: 'b', state: 'active', coordinator_chain_id: 'home' },
  ]).map(p => p.project_id), ['b', 'a']);
});

const at = Date.parse('2026-12-31T10:00:00Z');
const message = (messageId: string, isUser: boolean, ids: string[] = [], minutes = 1) =>
  ({ messageId, isUser, createdUnixMs: at + minutes * 60_000, metadata: ids.length ? { chain_ids: ids } : {} });

test('the first reply after a chain is created started it; later ones are about it', () => {
  const messages = [message('u1', true, ['work']), message('a1', false, ['work', 'unknown'], 2), message('a2', false, ['work'], 9), message('a3', false)];
  const map = chainsByMessage(messages, ROWS);
  assert.deepEqual(map.get('a1'), { started: ['work'], about: [] });
  assert.deepEqual(map.get('a2'), { started: [], about: ['work'] });
  assert.equal(map.has('u1'), false);
  assert.equal(map.has('a3'), false, 'a message about the whole project names no chain');
});

test('a chain created long before the loaded messages was not started by them', () => {
  const map = chainsByMessage([message('a1', false, ['work'], CHAIN_START_MS / 60_000 + 1)], ROWS);
  assert.deepEqual(map.get('a1'), { started: [], about: ['work'] });
});

test('filtering to a chain keeps an untagged answer to a message about it', () => {
  const messages = [
    message('u1', true, ['work']), message('a1', false), message('a2', false, ['later']),
    message('u2', true), message('a3', false), message('a4', false, ['work']),
  ];
  assert.deepEqual(messagesForChain(messages, 'work').map(m => m.messageId), ['u1', 'a1', 'a4']);
});

const json = (body: any) => ({ ok: true, status: 200, headers: { get: () => 'application/json' }, text: async () => JSON.stringify(body), json: async () => body });
const wireChain = (id: string, extra: any = {}) => ({
  chain_id: id, title: `Title ${id}`, status: 'active', project_id: 'p1', created_at: '2026-12-31T10:00:00Z', updated_at: '2026-12-31T11:00:00Z',
  coordinator_agent_instance_id: 'inst_c', indicators: { chain_id: id, tasks: { total: 2, done: 1, in_progress: 1 }, needs_you: 0, agents_running: 2, unread: 0, last_activity_at: '2026-12-31T11:56:00Z' }, ...extra,
});
const PROJECTS = [
  { project_id: 'p1', name: 'Shop', slug: 'shop', state: 'active', coordinator_chain_id: 'home', coordinator_agent_instance_id: 'inst_c' },
  { project_id: 'p2', name: 'Trails', slug: 'trails', state: 'active', coordinator_chain_id: '' },
];

async function mount(element: (modules: any) => React.ReactNode | Promise<React.ReactNode>, run: (f: any) => Promise<void>) {
  const { JSDOM } = await import('jsdom');
  const dom = new JSDOM('<!doctype html><div id="root"></div>', { url: 'http://localhost/#/home' });
  dom.window.HTMLElement.prototype.scrollIntoView = () => {};
  const names = ['window', 'document', 'HTMLElement', 'localStorage', 'navigator', 'fetch', 'requestAnimationFrame', 'cancelAnimationFrame', 'CSS'];
  const prior = new Map(names.map(name => [name, Object.getOwnPropertyDescriptor(globalThis, name)]));
  const set = (name: string, value: any) => Object.defineProperty(globalThis, name, { configurable: true, writable: true, value });
  for (const name of ['document', 'HTMLElement', 'localStorage', 'navigator']) set(name, (dom.window as any)[name]);
  set('window', dom.window);
  set('requestAnimationFrame', (cb: any) => setTimeout(cb, 0));
  set('cancelAnimationFrame', clearTimeout);
  set('CSS', { escape: (value: string) => value });
  (globalThis as any).IS_REACT_ACT_ENVIRONMENT = true;
  const requests: URL[] = [];
  set('fetch', async (input: any) => {
    const url = new URL(String(input?.url ?? input), 'http://localhost');
    requests.push(url);
    const path = url.pathname;
    if (path.endsWith('/projects')) return json({ data: PROJECTS, page: { has_more: false } });
    if (path.endsWith('/task-chains')) {
      const mode = url.searchParams.get('group_by');
      const items = [wireChain('home', { indicators: { chain_id: 'home', tasks: {}, agents_running: 1, unread: 3, last_activity_at: '2026-12-31T11:56:00Z' } }), wireChain('work')];
      const loose = wireChain('loose', { project_id: '' });
      if (mode === 'none') return json({ data: [{ group_key: 'all', label: 'All chains', total: 3, items: [...items, loose], next_cursor: null }] });
      return json({ data: [{ group_key: 'project:p1', label: 'Shop', total: 2, items, next_cursor: null }] });
    }
    return json({ data: [] });
  });
  const { createRoot } = await import('react-dom/client');
  const { act } = React as any;
  const { Provider } = await import('react-redux');
  const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
  const { AuthUserProvider } = await import('../src/ui/components/auth/AuthUserContext.tsx');
  const { configureStore } = await import('@reduxjs/toolkit');
  const store = configureStore({
    reducer: {
      vault: (await import('../src/ui/store/vaultSlice.ts')).default,
      searchTitle: (await import('../src/ui/store/searchTitleSlice.ts')).default,
      [heimdallApi.reducerPath]: heimdallApi.reducer,
    },
    middleware: g => g({ serializableCheck: false }).concat(heimdallApi.middleware),
  });
  const root = createRoot(dom.window.document.getElementById('root')!);
  const doc = dom.window.document;
  const byId = (id: string) => doc.querySelector(`[data-debug-id="${id}"]`) as any;
  const wait = async (predicate: () => unknown, what: string) => {
    for (let i = 0; i < 400; i++) {
      if (predicate()) return;
      await act(async () => { await new Promise<void>(resolve => setImmediate(resolve)); });
    }
    throw Error(`timed out: ${what}`);
  };
  const click = async (id: string) => { await act(async () => { byId(id).click(); }); };
  try {
    const node = await element({});
    await act(async () => root.render(React.createElement(Provider, { store } as any, React.createElement(AuthUserProvider, { value: { user_id: 'u1' } } as any, node))));
    await run({ dom, doc, byId, wait, click, requests });
  } finally {
    await act(async () => { root.unmount(); store.dispatch(heimdallApi.util.resetApiState()); });
    dom.window.close();
    for (const name of names) { const d = prior.get(name); if (d) Object.defineProperty(globalThis, name, d); else delete (globalThis as any)[name]; }
  }
}

test('picking a project opens its coordinator; one without a coordinator opens the launcher for it', async () => {
  const { SidebarProjects } = await import('../src/ui/components/shell/SidebarProjects.tsx');
  await mount(() => React.createElement(SidebarProjects, { currentPath: '/conversations/chain:home' }), async f => {
    await f.wait(() => f.byId('sidebar-project-status-p1')?.textContent === '1 chain working', 'project status');
    assert.equal(f.byId('sidebar-project-unread-p1').textContent, '3');
    assert.equal(f.byId('sidebar-project-row-p1').getAttribute('aria-current'), 'page');
    assert.equal(f.byId('sidebar-project-row-p1').getAttribute('href'), '#/conversations/chain:home');
    const start = f.byId('sidebar-project-row-p2').getAttribute('href');
    assert.match(start, /^#\/new\?/);
    assert.match(start, /project_id=p2/);
    assert.match(start, /coordinator=1/);
  });
});

test('the chain list leaves out chains of coordinated projects until asked', async () => {
  const { SidebarTaskChains } = await import('../src/ui/components/shell/SidebarTaskChains.tsx');
  await mount(() => React.createElement(SidebarTaskChains, { scrollRoot: null, active: true, currentPath: '/home', coordinatedProjectIds: new Set(['p1']) }), async f => {
    await f.wait(() => f.byId('sidebar-chain-row-loose'), 'loose chain');
    assert.equal(f.byId('sidebar-chain-row-work'), null);
    assert.match(f.byId('sidebar-task-chains').textContent, /Other chains/);
    await f.click('sidebar-chain-all-toggle');
    assert.ok(f.byId('sidebar-chain-row-work'));
    assert.match(f.byId('sidebar-task-chains').textContent, /Task chains/);
  });
});

test('a message lists three chains, then a count, and opens the one tapped', async () => {
  const { ChainLines } = await import('../src/ui/components/projects/ChainLines.tsx');
  const opened: string[] = [];
  const lines = ['a', 'b', 'c', 'd', 'e'].map(id => ({ chainId: id, title: `Chain ${id}`, working: id === 'a' }));
  await mount(() => React.createElement(ChainLines, { messageId: 'm1', lines, place: 'below', onOpen: (id: string) => opened.push(id) }), async f => {
    assert.equal(f.doc.querySelectorAll('[data-debug-id^="conversation-chain-line-m1-"]').length, 3);
    assert.equal(f.byId('conversation-chain-lines-more-m1').textContent, 'and 2 more');
    await f.click('conversation-chain-line-m1-b');
    assert.deepEqual(opened, ['b']);
    await f.click('conversation-chain-lines-more-m1');
    assert.equal(f.doc.querySelectorAll('[data-debug-id^="conversation-chain-line-m1-"]').length, 5);
  });
});

test('the chains panel asks for no lists until a chain is opened, however many chains made something', async () => {
  const { ProjectChainsPanel } = await import('../src/ui/components/projects/ProjectChainsPanel.tsx');
  const chains = Array.from({ length: 30 }, (_, i) => chain(`c${i}`, facts(`c${i}`, { total: 1, inProgress: 1 }, { artifacts: 3, prs: 2 })));
  const data: any = { status: 'ready', groups: [], chainsById: new Map(chains.map(c => [c.chainId, c])), indicatorsOf: (c: any) => c.indicators, reload: () => {} };
  const props: any = { projectId: 'p1', homeChainId: 'home', data, open: true, onOpenChange: () => {}, onOpenTab: () => {}, filterChainId: '', onFilter: () => {}, focus: null };
  await mount(() => React.createElement(ProjectChainsPanel, props), async f => {
    await f.wait(() => f.byId('project-chain-artifacts-c0'), 'counts');
    assert.equal(f.byId('project-chain-artifacts-c0').textContent, '3 artifacts');
    assert.equal(f.byId('project-chain-prs-c0').textContent, '2 PRs');
    const lists = () => f.requests.filter((url: URL) => /\/artifacts$|\/prs$|\/tasks/.test(url.pathname));
    assert.deepEqual(lists().map((url: URL) => [url.searchParams.get('project_id'), url.searchParams.get('limit')]), [['p1', '12']]);
    await f.click('project-chain-artifacts-c0');
    await f.wait(() => lists().some((url: URL) => url.searchParams.get('chain_id') === 'c0'), 'the opened chain loads its own');
  });
});

test('picking a chain shows its part of the chat and its tickets; picking it again shows everything', async () => {
  const { ProjectChainsPanel } = await import('../src/ui/components/projects/ProjectChainsPanel.tsx');
  const chains = ['a', 'b'].map(id => chain(id, facts(id, { total: 1, inProgress: 1 })));
  const data: any = { status: 'ready', groups: [], chainsById: new Map(chains.map(c => [c.chainId, c])), indicatorsOf: (c: any) => c.indicators, reload: () => {} };
  const picked: string[] = [];
  const Host = () => {
    const [filterChainId, setFilter] = React.useState('');
    return React.createElement(ProjectChainsPanel, { projectId: 'p1', homeChainId: 'home', data, open: true, onOpenChange: () => {}, onOpenTab: () => {}, filterChainId, onFilter: (id: string) => { picked.push(id); setFilter(id); }, focus: null } as any);
  };
  await mount(() => React.createElement(Host), async f => {
    const state = (id: string) => [f.byId(`project-chain-toggle-${id}`).getAttribute('aria-pressed'), Boolean(f.byId(`project-chain-open-${id}`))];
    await f.click('project-chain-toggle-a');
    assert.deepEqual(state('a'), ['true', true]);
    await f.click('project-chain-toggle-b');
    assert.deepEqual([state('a'), state('b')], [['false', false], ['true', true]]);
    await f.click('project-chain-toggle-b');
    assert.deepEqual(state('b'), ['false', false]);
    assert.deepEqual(picked, ['a', 'b', '']);
  });
});

test('the panel steps aside when the chat gets too narrow and comes back with the room', async () => {
  const state = await import('../src/ui/components/chat/chainPanelState.ts');
  const { useChainPanelRoom, CHAIN_PANEL_ROOM } = await import('../src/ui/components/chat/useChainPanelRoom.ts');
  let width = CHAIN_PANEL_ROOM + 100;
  let resized = () => {};
  const prior = (globalThis as any).ResizeObserver;
  (globalThis as any).ResizeObserver = class { constructor(cb: () => void) { resized = cb; } observe() {} disconnect() {} };
  const Row = () => {
    const ref = useChainPanelRoom(false);
    const open = state.useChainPanelOpen(false);
    const [loaded, setLoaded] = React.useState(false);
    const row = React.useCallback((el: any) => { if (el) Object.defineProperty(el, 'clientWidth', { configurable: true, get: () => width }); ref(el); }, [ref]);
    // The chat's row is not there while the conversation loads.
    if (!loaded) return React.createElement('button', { 'data-debug-id': 'load', onClick: () => setLoaded(true) });
    return React.createElement('div', { ref: row, 'data-debug-id': 'row' }, open ? 'open' : 'closed');
  };
  const { act } = React as any;
  try {
    await mount(() => React.createElement(Row), async f => {
      const to = (px: number) => act(async () => { width = px; resized(); });
      await f.click('load');
      assert.equal(f.byId('row').textContent, 'open');
      await to(600);
      assert.equal(f.byId('row').textContent, 'closed');
      await act(async () => state.toggleChainPanel(false));
      assert.equal(f.byId('row').textContent, 'open', 'asking for it shows it anyway');
      await act(async () => state.toggleChainPanel(false));
      await to(1200);
      assert.equal(f.byId('row').textContent, 'closed', 'closed by the user stays closed');
      await act(async () => state.toggleChainPanel(false));
      await to(600);
      await to(1200);
      assert.equal(f.byId('row').textContent, 'open');
    });
  } finally { (globalThis as any).ResizeObserver = prior; }
});

test('a message between coordinators never joins a chain or an answer', () => {
  const peer = coordinatorPeer({ project_id: 'prj_b', project_name: 'Billing', agent_instance_id: 'inst_b', sent: false });
  assert.deepEqual(peer, { projectId: 'prj_b', projectName: 'Billing', agentInstanceId: 'inst_b', sent: false });
  assert.equal(coordinatorPeer(undefined), null);
  const messages = [message('u1', true, ['work']), { ...message('peer', false), peer }, message('a1', false)];
  assert.deepEqual(messagesForChain(messages, 'work').map(m => m.messageId), ['u1', 'a1']);
});
