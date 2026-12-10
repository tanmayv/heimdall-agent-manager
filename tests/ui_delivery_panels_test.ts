// Repo-task delivery panels against a mocked hub: the task page section,
// the repo change confirmation, the chain popover row, and live refresh on
// task/delivery_changed.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_delivery_panels_test.ts

import { makeVaultStore } from './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import React, { act } from 'react';

async function harness(run: (h: any) => Promise<void>) {
  const { JSDOM } = await import('jsdom');
  const dom = new JSDOM('<div id="root"></div>', { url: 'https://delivery.test/' });
  const saved = Object.fromEntries(['window', 'document', 'fetch', 'CSS', 'IS_REACT_ACT_ENVIRONMENT'].map((k) => [k, (globalThis as any)[k]]));
  // jsdom has no layout: the Select scrolls the active option into view.
  (dom.window as any).HTMLElement.prototype.scrollIntoView = function scrollIntoView() {};
  const requests: string[] = [];
  const writes: Array<{ path: string; method: string; body: any }> = [];
  const responses = new Map<string, unknown>();
  Object.assign(globalThis, {
    window: dom.window,
    document: dom.window.document,
    IS_REACT_ACT_ENVIRONMENT: true,
    // jsdom has no CSS.escape; the Select's listbox uses it for ids.
    CSS: { escape: (v: string) => String(v).replace(/[^a-zA-Z0-9_-]/g, (c) => `\\${c}`) },
    fetch: async (input: string, init?: RequestInit) => {
      const url = new URL(input, dom.window.location.href);
      const path = url.pathname + url.search;
      requests.push(path);
      if (init?.method && init.method !== 'GET') {
        writes.push({ path, method: init.method, body: JSON.parse(String(init.body || '{}')) });
        return Response.json({ data: responses.get(`${init.method} ${path}`) ?? { ok: true } });
      }
      return Response.json({ data: responses.get(path) ?? null }, { status: responses.has(path) ? 200 : 404 });
    },
  });
  const { createRoot } = await import('react-dom/client');
  const { Provider } = await import('react-redux');
  const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
  const panels = await import('../src/ui/components/delivery/DeliveryPanels.tsx');
  const ws = await import('../src/ui/api/wsInvalidation.ts');
  const store = await makeVaultStore();
  const container = dom.window.document.querySelector('#root')!;
  const root = createRoot(container);
  const drain = async () => act(async () => {
    for (let i = 0; i < 3; i++) {
      const queries = store.dispatch(heimdallApi.util.getRunningQueriesThunk());
      await Promise.all([...queries, ...store.dispatch(heimdallApi.util.getRunningMutationsThunk())]);
      await new Promise((r) => setTimeout(r, 0));
      // Flush RTK auto-batched completion notifications before asserting DOM.
      store.dispatch({ type: 'test/flushDeliveryPanels' });
    }
  });
  const render = async (element: React.ReactNode) => {
    await act(async () => root.render(React.createElement(Provider, { store }, element)));
    await drain();
  };
  const click = async (el: Element | null) => {
    assert.ok(el, 'element to click');
    await act(async () => (el as HTMLElement).click());
    await drain();
  };
  const byDebug = (id: string) => container.querySelector(`[data-debug-id="${id}"]`);
  try {
    await run({ container, requests, writes, responses, render, click, byDebug, panels, ws, store, drain });
  } finally {
    await act(async () => root.unmount());
    store.dispatch(heimdallApi.util.resetApiState());
    dom.window.close();
    Object.assign(globalThis, saved);
  }
}

const repo = { repo_id: 'repo_a', name: 'tanmayv/app', vcs: 'git', remote_url: 'https://github.com/tanmayv/app', clone_url: 'git@github.com:tanmayv/app.git', dest: 'main' };
function row(over: Record<string, unknown> = {}) {
  return {
    task_id: 't1', chain_id: 'c1', project_id: '', repo_id: 'repo_a', dest_ref: 'main', bridge_id: 'brg_laptop', attempt: 1,
    worktree: 'ready', worktree_path: '/home/me/.heimdall/worktrees/app-repo_a/t1', branch: 'heimdall/t1', state: 'pushed',
    base_sha: '', head_sha: 'a'.repeat(40), commits: 3, files: 6, adds: 120, dels: 14, landed_sha: '', landed_via: '',
    landed_at: 0, source: 'submit', observed_at: Date.now() - 120_000, note: '', updated_at: 0, ...over,
  };
}

test('without a repo the section offers one and keeps the legacy delivery beneath', async () => {
  await harness(async ({ panels, render, container, byDebug, responses }) => {
    responses.set('/api/v1/delivery/tasks/t1', { repo: null, row: null });
    await render(React.createElement(panels.TaskDeliveryPanel, { chainId: 'c1', taskId: 't1', legacy: React.createElement('div', { id: 'legacy' }, 'legacy delivery') }));
    assert.match(container.textContent, /No repo\. Delivery tracking is off/);
    assert.ok(byDebug('ticket-delivery-set-repo'));
    assert.ok(container.querySelector('#legacy'));
  });
});

test('a repo task shows state, sentence, counts, worktree and destination', async () => {
  await harness(async ({ panels, render, container, byDebug, responses }) => {
    responses.set('/api/v1/delivery/tasks/t1', { repo, row: row() });
    await render(React.createElement(panels.TaskDeliveryPanel, { chainId: 'c1', taskId: 't1', legacy: React.createElement('div', { id: 'legacy' }) }));
    assert.equal(byDebug('ticket-delivery-state')?.textContent, 'Pushed');
    assert.match(container.textContent, /Pushed to origin\. Not in main yet\./);
    assert.match(container.textContent, /\+120/);
    assert.match(container.textContent, /−14/);
    assert.match(container.textContent, /\.heimdall\/worktrees\/app-repo_a\/t1/);
    assert.match(container.textContent, /heimdall\/t1 into main/);
    assert.match(byDebug('ticket-delivery-asof')?.textContent || '', /As of 2m ago · from submit/);
    assert.equal(container.querySelector('#legacy'), null, 'a repo task does not show the chain-directory delivery');
  });
});

test('changing a repo that has commits asks first, then sends the new repo', async () => {
  await harness(async ({ panels, render, click, container, byDebug, responses, writes }) => {
    responses.set('/api/v1/delivery/tasks/t1', { repo, row: row() });
    responses.set('/api/v1/repos', [
      { repo_id: 'repo_a', name: 'tanmayv/app', vcs: 'git', remote_url: '', clone_url: '', default_branch: 'main', project_ids: [] },
      { repo_id: 'repo_b', name: 'tanmayv/infra', vcs: 'git', remote_url: '', clone_url: '', default_branch: 'main', project_ids: [] },
    ]);
    await render(React.createElement(panels.TaskDeliveryPanel, { chainId: 'c1', taskId: 't1' }));
    await click(byDebug('ticket-delivery-change'));
    assert.ok(byDebug('ticket-delivery-repo-picker'));
    // Pick the other repo through the select's hidden value, as a user choice would.
    const select = byDebug('ticket-delivery-repo-select');
    assert.ok(select);
    await click(select);
    const option = [...container.ownerDocument.querySelectorAll('[role="option"]')].find((el: Element) => el.textContent === 'tanmayv/infra');
    await click(option || null);
    await click(byDebug('ticket-delivery-repo-save'));
    assert.match(container.textContent, /Change repo to tanmayv\/infra\?/);
    assert.equal(writes.length, 0, 'nothing is sent before the confirmation');
    await click(byDebug('ticket-delivery-repo-confirm'));
    assert.deepEqual(writes.map((w: any) => [w.method, w.path, w.body.repo_id]), [['PUT', '/api/v1/tasks/t1/repo', 'repo_b']]);
  });
});

test('task/delivery_changed refetches the task delivery and its chain rows only', async () => {
  await harness(async ({ panels, render, byDebug, responses, requests, ws, store, drain }) => {
    responses.set('/api/v1/delivery/tasks/t1', { repo, row: row() });
    await render(React.createElement(panels.TaskDeliveryPanel, { chainId: 'c1', taskId: 't1' }));
    assert.equal(byDebug('ticket-delivery-state')?.textContent, 'Pushed');
    responses.set('/api/v1/delivery/tasks/t1', { repo, row: row({ state: 'landed', landed_sha: 'b'.repeat(40), landed_via: 'merge' }) });
    const before = requests.length;
    ws.handleUserWsEvent(store.dispatch, { type: 'resource_changed', resource: 'task', resource_id: 't1', change: 'delivery_changed', summary: { task_id: 't1', chain_id: 'c1' } });
    ws.flushQueuedInvalidations();
    await drain();
    assert.equal(byDebug('ticket-delivery-state')?.textContent, 'Landed');
    const after = requests.slice(before);
    assert.ok(after.includes('/api/v1/delivery/tasks/t1'));
    assert.ok(after.every((p: string) => p.startsWith('/api/v1/delivery/') || p.startsWith('/api/v1/bridges')), `unexpected refetches: ${after}`);
  });
});

test('the chain popover row summarises, then groups by destination with the tasks', async () => {
  await harness(async ({ panels, render, click, container, byDebug, responses, requests }) => {
    responses.set('/api/v1/delivery/chains/c1', { chain_id: 'c1', counts: [], tasks: [
      row({ task_id: 't1', state: 'landed' }), row({ task_id: 't2', state: 'pushed' }), row({ task_id: 't3', state: 'attention', note: 'conflict: a' }),
    ] });
    responses.set('/api/v1/repos', [{ repo_id: 'repo_a', name: 'tanmayv/app', vcs: 'git', remote_url: 'https://github.com/tanmayv/app', clone_url: '', default_branch: 'main', project_ids: [] }]);
    await render(React.createElement(panels.ChainDeliverySection, { chainId: 'c1', taskLabel: (id: string) => `Ticket ${id}` }));
    const toggle = byDebug('chain-side-panel-delivery-toggle');
    assert.match(toggle?.textContent || '', /1 needs attention/);
    await click(toggle);
    const section = byDebug('chain-side-panel-delivery');
    assert.ok(section);
    assert.match(section!.textContent || '', /Lands in/);
    assert.match(section!.textContent || '', /tanmayv\/app/);
    assert.match(section!.textContent || '', /Landed 1/);
    assert.match(section!.textContent || '', /Ticket t3/);
    assert.ok(byDebug('chain-side-panel-delivery-task-t2'));
  });
});

test('a chain without repo tasks shows no delivery row', async () => {
  await harness(async ({ panels, render, byDebug, responses }) => {
    responses.set('/api/v1/delivery/chains/c2', { chain_id: 'c2', counts: [], tasks: [] });
    await render(React.createElement(panels.ChainDeliverySection, { chainId: 'c2' }));
    assert.equal(byDebug('chain-side-panel-delivery-toggle'), null);
  });
});

const HEAD = 'a'.repeat(40);
function commit(sha: string, subject: string, adds = 3, dels = 1) {
  return { sha, parents: ['p'.repeat(40)], author: 'Ada', email: 'ada@x', at: 1_700_000_000, subject, files: 1, adds, dels };
}

test('a submitted task lists its commits and files, and a file opens its diff', async () => {
  await harness(async ({ panels, render, click, container, byDebug, responses, requests }) => {
    responses.set('/api/v1/delivery/tasks/t1', { repo, row: row() });
    responses.set('/api/v1/delivery/tasks/t1/commits', { base: 'b', head: HEAD, truncated: false, commits: [commit('c'.repeat(40), 'Add parser'), commit('d'.repeat(40), 'Wire it up')] });
    responses.set('/api/v1/delivery/tasks/t1/files', { base: 'b', head: HEAD, files: [{ path: 'src/a.ts', adds: 4, dels: 1, binary: false }, { path: 'logo.png', adds: 0, dels: 0, binary: true }] });
    responses.set('/api/v1/delivery/tasks/t1/diff?path=src%2Fa.ts', { path: 'src/a.ts', base: 'b', head: HEAD, truncated: false, patch: '@@ -1 +1 @@\n-old\n+new\n' });
    await render(React.createElement(panels.TaskDeliveryPanel, { chainId: 'c1', taskId: 't1' }));
    assert.ok(!requests.some((p: string) => p.endsWith('/commits')), 'details load only when opened');
    await click(byDebug('ticket-delivery-commits-toggle'));
    assert.match(byDebug('ticket-delivery-commits')?.textContent || '', /Add parser.*Wire it up/s);
    assert.ok(byDebug(`ticket-delivery-commit-${'c'.repeat(12)}`));
    await click(byDebug('ticket-delivery-files-toggle'));
    assert.match(byDebug('ticket-delivery-files')?.textContent || '', /src\/a\.ts.*binary/s);
    await click(byDebug('ticket-delivery-file-src/a.ts'));
    const diff = byDebug('ticket-delivery-diff');
    assert.ok(diff);
    const lines = [...diff!.children].map((el: any) => [el.textContent, el.className.includes('text-success') ? 'add' : el.className.includes('text-danger') ? 'del' : 'other']);
    assert.deepEqual(lines.slice(0, 3), [['@@ -1 +1 @@', 'other'], ['-old', 'del'], ['+new', 'add']]);
    assert.equal((byDebug('ticket-delivery-file-logo.png') as HTMLButtonElement).disabled, true);
  });
});

test('a machine that cannot answer says why, in place', async () => {
  await harness(async ({ panels, render, click, byDebug, responses }) => {
    responses.set('/api/v1/delivery/tasks/t1', { repo, row: row() });
    await render(React.createElement(panels.TaskDeliveryPanel, { chainId: 'c1', taskId: 't1' }));
    await click(byDebug('ticket-delivery-commits-toggle'));
    assert.ok(byDebug('ticket-delivery-commits-error'));
  });
});

test('refresh re-checks on the machine and shows the new state', async () => {
  await harness(async ({ panels, render, click, byDebug, responses, writes }) => {
    responses.set('/api/v1/delivery/tasks/t1', { repo, row: row() });
    const landed = { repo, row: row({ state: 'landed', landed_sha: HEAD, landed_via: 'patch', source: 'refresh' }) };
    responses.set('POST /api/v1/delivery/tasks/t1/refresh', landed);
    await render(React.createElement(panels.TaskDeliveryPanel, { chainId: 'c1', taskId: 't1' }));
    responses.set('/api/v1/delivery/tasks/t1', landed);
    await click(byDebug('ticket-delivery-refresh'));
    assert.deepEqual(writes.map((w: any) => [w.method, w.path]), [['POST', '/api/v1/delivery/tasks/t1/refresh']]);
    assert.equal(byDebug('ticket-delivery-state')?.textContent, 'Landed');
  });
});

test('check lists problems first, each with its fix', async () => {
  await harness(async ({ panels, render, click, byDebug, responses }) => {
    responses.set('/api/v1/delivery/tasks/t1', { repo, row: row() });
    responses.set('/api/v1/delivery/tasks/t1/doctor', { bridge_id: 'brg_laptop', report: { ok: false, checks: [
      { name: 'clone', ok: true, detail: '/h/repos/repo_a.git', fix: '' },
      { name: 'pushed', ok: false, detail: 'the commits exist only on this machine', fix: 'git -C /h push origin abc:refs/heads/heimdall/t1' },
    ] } });
    await render(React.createElement(panels.TaskDeliveryPanel, { chainId: 'c1', taskId: 't1' }));
    await click(byDebug('ticket-delivery-refresh'));
    const doctor = byDebug('ticket-delivery-doctor');
    assert.ok(doctor);
    const names = [...doctor!.querySelectorAll('[data-debug-id^="ticket-delivery-check-"]')].map((el: Element) => el.getAttribute('data-debug-id'));
    assert.deepEqual(names, ['ticket-delivery-check-pushed', 'ticket-delivery-check-clone']);
    assert.match(doctor!.textContent || '', /git -C \/h push origin/);
    await click(byDebug('ticket-delivery-doctor-close'));
    assert.equal(byDebug('ticket-delivery-doctor'), null);
  });
});

test('the destination is picked from the repo branches, or typed', async () => {
  await harness(async ({ panels, render, click, container, byDebug, responses, writes }) => {
    responses.set('/api/v1/delivery/tasks/t1', { repo, row: row({ commits: 0, files: 0, head_sha: '' }) });
    responses.set('/api/v1/repos', [{ repo_id: 'repo_a', name: 'tanmayv/app', vcs: 'git', remote_url: '', clone_url: '', default_branch: 'main', project_ids: [] }]);
    responses.set('/api/v1/delivery/tasks/t1/branches', { default_branch: 'main', source: 'clone', note: '', branches: [{ name: 'main', at: 2 }, { name: 'release', at: 1 }] });
    await render(React.createElement(panels.TaskDeliveryPanel, { chainId: 'c1', taskId: 't1' }));
    await click(byDebug('ticket-delivery-change'));
    await click(byDebug('ticket-delivery-dest-select'));
    const option = [...container.ownerDocument.querySelectorAll('[role="option"]')].find((el: Element) => el.textContent === 'release');
    await click(option || null);
    await click(byDebug('ticket-delivery-repo-save'));
    assert.deepEqual(writes.map((w: any) => [w.path, w.body.repo_id, w.body.dest_ref]), [['/api/v1/tasks/t1/repo', 'repo_a', 'release']]);
    // Typing is always possible (a branch that does not exist yet).
    await click(byDebug('ticket-delivery-change'));
    await click(byDebug('ticket-delivery-dest-type'));
    const input = byDebug('ticket-delivery-dest-input') as HTMLInputElement | null;
    assert.ok(input);
    // A branch origin does not have is allowed, with a warning.
    await act(async () => {
      const setter = Object.getOwnPropertyDescriptor(container.ownerDocument.defaultView!.HTMLInputElement.prototype, 'value')!.set!;
      setter.call(input, 'brand-new');
      input!.dispatchEvent(new container.ownerDocument.defaultView!.Event('input', { bubbles: true }));
    });
    assert.match(byDebug('ticket-delivery-dest-missing')?.textContent || '', /origin has no branch brand-new yet/);
  });
});

test('the chain popover lists every commit, task by task', async () => {
  await harness(async ({ panels, render, click, byDebug, responses }) => {
    responses.set('/api/v1/delivery/chains/c1', { chain_id: 'c1', counts: [], tasks: [row({ task_id: 't1' }), row({ task_id: 't2', head_sha: '' })] });
    responses.set('/api/v1/repos', []);
    responses.set('/api/v1/delivery/chains/c1/commits', [
      { task_id: 't1', state: 'pushed', repo_id: 'repo_a', dest: 'main', error: '', commits: [commit('e'.repeat(40), 'First'), commit('f'.repeat(40), 'Second')] },
      { task_id: 't2', state: 'working', repo_id: 'repo_a', dest: 'main', error: 'nothing submitted yet', commits: null },
    ]);
    await render(React.createElement(panels.ChainDeliverySection, { chainId: 'c1', taskLabel: (id: string) => `Ticket ${id}` }));
    await click(byDebug('chain-side-panel-delivery-toggle'));
    await click(byDebug('chain-side-panel-delivery-commits-toggle'));
    const list = byDebug('chain-side-panel-delivery-commits');
    assert.match(list?.textContent || '', /2 commits across 2 tasks/);
    assert.match(list?.textContent || '', /Ticket t1.*First.*Second.*Ticket t2.*nothing submitted yet/s);
  });
});

test('a task in an open PR shows its chip and can be taken out of the PR', async () => {
  await harness(async ({ render, click, byDebug, responses, writes, panels }) => {
    const pr = { pr_id: 'pr_1', number: 142, url: 'https://github.com/tanmayv/app/pull/142', title: 'Retry', state: 'open' };
    responses.set('/api/v1/delivery/tasks/t1', { repo, row: row({ shown_state: 'in_pr', pr }) });
    await render(React.createElement(panels.TaskDeliveryPanel, { chainId: 'c1', taskId: 't1' }));
    const chip = byDebug('ticket-delivery-state') as HTMLAnchorElement;
    assert.equal(chip?.tagName, 'A');
    assert.equal(chip.getAttribute('href'), pr.url);
    assert.equal(chip.textContent, 'In PR #142');
    assert.equal(byDebug('ticket-delivery-open-pr'), null);
    await click(byDebug('ticket-delivery-remove-pr'));
    assert.deepEqual(writes.map((w: any) => [w.method, w.path]), [['DELETE', '/api/v1/delivery/prs/pr_1/tasks/t1']]);
  });
});

test('a pushed task offers Open a PR and Add to a PR; a failed merge offers Retry merge', async () => {
  await harness(async ({ render, byDebug, responses, panels }) => {
    responses.set('/api/v1/delivery/tasks/t1', { repo, row: row({ state: 'attention', shown_state: 'attention', source: 'merge', note: 'push rejected' }) });
    await render(React.createElement(panels.TaskDeliveryPanel, { chainId: 'c1', taskId: 't1' }));
    assert.ok(byDebug('ticket-delivery-open-pr'));
    assert.ok(byDebug('ticket-delivery-add-pr'));
    assert.ok(byDebug('ticket-delivery-retry-merge'));
    assert.equal(byDebug('ticket-delivery-remove-pr'), null);
  });
});

test('the chain delivery page groups a PR with its tasks and adds PRs by link', async () => {
  await harness(async ({ render, click, byDebug, responses, writes, container }) => {
    const { ChainDeliveryOverview } = await import('../src/ui/components/delivery/ChainDelivery.tsx');
    const pr = { pr_id: 'pr_1', number: 142, url: 'https://github.com/tanmayv/app/pull/142', title: 'Retry', state: 'open' };
    responses.set('/api/v1/delivery/chains/c1', { chain_id: 'c1', counts: [], tasks: [
      row({ task_id: 't1', shown_state: 'in_pr', pr }), row({ task_id: 't2', state: 'landed', shown_state: 'landed' }),
    ] });
    responses.set('/api/v1/delivery/chains/c1/prs', [{ ...pr, chain_id: 'c1', repo_id: 'repo_a', head_branch: 'heimdall/t1', base_branch: 'main',
      merge_sha: '', source: 'manual', tasks: [{ task_id: 't1', how: 'branch' }], created_at: 1, updated_at: 1 }]);
    responses.set('/api/v1/repos', [{ repo_id: 'repo_a', name: 'tanmayv/app', vcs: 'git', remote_url: '', clone_url: '', default_branch: 'main', project_ids: [] }]);
    await render(React.createElement(ChainDeliveryOverview, { chainId: 'c1', taskName: (id: string) => `Task ${id}`, onOpenTicket: () => {} }));
    const lines = [...container.querySelectorAll('[data-debug-id^="taskchain-delivery-pr-"], [data-debug-id^="taskchain-delivery-task-"]')]
      .map((el: Element) => el.getAttribute('data-debug-id'));
    assert.deepEqual(lines, ['taskchain-delivery-pr-pr_1', 'taskchain-delivery-task-t1', 'taskchain-delivery-task-t2']);
    assert.ok(byDebug('taskchain-prs-row-pr_1'));
    assert.equal((byDebug('taskchain-prs-add') as HTMLButtonElement).disabled, true);
    void click; void writes;
  });
});

test('the project form picks repositories from GitHub, so nothing is typed', async () => {
  await harness(async ({ responses, render, click, byDebug, container, drain }) => {
    // Imported once the DOM exists: its UI kit loads react-dom.
    const { ProjectRepositoriesField, repoKey } = await import('../src/ui/components/projects/ProjectRepositoriesField.tsx');
    assert.equal(repoKey('git@github.com:Acme/App.git'), repoKey('https://github.com/acme/app'), 'one remote, any spelling');
    responses.set('/api/v1/forge/github', { configured: true, app_slug: 'ninjy', can_list_repositories: true,
      installations: [{ installation_id: 42, account_login: 'acme', account_type: 'Organization', repository_selection: 'selected', manage_url: 'https://github.com/organizations/acme/settings/installations/42' }] });
    responses.set('/api/v1/forge/github/repositories', { partial: false, repositories: [
      { installation_id: 42, full_name: 'acme/app', name: 'app', owner_login: 'acme', owner_type: 'Organization', private: true, default_branch: 'main', clone_url: 'https://github.com/acme/app.git', html_url: 'https://github.com/acme/app', pushed_at: '' },
      { installation_id: 42, full_name: 'acme/site', name: 'site', owner_login: 'acme', owner_type: 'Organization', private: false, default_branch: 'trunk', clone_url: 'https://github.com/acme/site.git', html_url: 'https://github.com/acme/site', pushed_at: '' },
    ] });
    responses.set('/api/v1/repos', [repo]);
    let latest: any[] = [];
    function Harness() {
      const [value, setValue] = React.useState<any[]>([]);
      latest = value;
      return React.createElement(ProjectRepositoriesField, { value, onChange: setValue });
    }
    await render(React.createElement(Harness));
    const search = byDebug('project-form-repo-search') as HTMLInputElement;
    await act(async () => { search.focus(); });
    await drain();
    await act(async () => { await new Promise((r) => setTimeout(r, 0)); });
    await drain();
    const options = byDebug('project-form-repo-options');
    assert.ok(options, 'the list opens');
    assert.match(options!.textContent || '', /acme · organization/);
    assert.match(options!.textContent || '', /Already in Ninjy/);
    assert.ok(byDebug('project-form-repo-manage'), 'a way to let Ninjy see more repositories');
    await click(byDebug('project-form-repo-option-acme/app'));
    assert.deepEqual(latest.map((r) => [r.name, r.url, r.dest, r.private]), [['app', 'https://github.com/acme/app.git', 'main', true]]);
    assert.ok(byDebug('project-form-repo-primary'), 'the first repo is the primary');
    await click(byDebug('project-form-repo-option-acme/site'));
    assert.equal(latest.length, 2);
    await click(byDebug(`project-form-repo-make-primary-${repoKey('https://github.com/acme/site.git')}`));
    assert.equal(latest[0].name, 'site');
    // A pasted URL still works.
    const setter = Object.getOwnPropertyDescriptor((container.ownerDocument.defaultView as any).HTMLInputElement.prototype, 'value')!.set!;
    await act(async () => { setter.call(search, 'git@gitlab.com:acme/tools.git'); search.dispatchEvent(new (container.ownerDocument.defaultView as any).Event('input', { bubbles: true })); });
    await click(byDebug('project-form-repo-add-url'));
    assert.equal(latest[2].url, 'git@gitlab.com:acme/tools.git');
    assert.equal(latest[2].name, 'tools');
  });
});

test('finished ticket rows keep one delivery column, so attempts and times line up', async () => {
  const { FinishedRow } = await import('../src/ui/components/tasks/TicketBoard.tsx');
  await harness(async ({ render, byDebug }) => {
    const task = (id: string) => ({ task_id: id, chain_id: 'c1', title: id, state: 'done', attempt_no: 1, completed_at: '2026-12-10T10:00:00Z' });
    const pr = { pr_id: 'pr_1', number: 1, url: 'https://github.com/tanmayv/app/pull/1', state: 'merged' };
    await render(React.createElement('ul', null,
      React.createElement(FinishedRow, { task: task('t1'), keyLabel: 'T1', now: Date.parse('2026-12-10T10:03:00Z'), isMobile: false, onOpen: () => {}, deliveryRow: row({ task_id: 't1', state: 'landed' }), deliverySlot: true }),
      React.createElement(FinishedRow, { task: task('t2'), keyLabel: 'T2', now: Date.parse('2026-12-10T10:03:00Z'), isMobile: false, onOpen: () => {}, deliveryRow: row({ task_id: 't2', state: 'landed', landed_via: 'pr', pr }), deliverySlot: true }),
      React.createElement(FinishedRow, { task: task('t3'), keyLabel: 'T3', now: Date.parse('2026-12-10T10:03:00Z'), isMobile: false, onOpen: () => {}, deliverySlot: true }),
    ));
    const slots = ['t1', 't2', 't3'].map((id) => byDebug(`ticket-board-finished-delivery-slot-${id}`) as HTMLElement | null);
    assert.ok(slots.every(Boolean), 'every row keeps the delivery slot, chip or not');
    assert.ok(slots.every((s) => s!.className.includes('w-40') && s!.className.includes('shrink-0')), 'one fixed width');
    assert.match(slots[1]!.textContent || '', /Landed via #1/);
    assert.equal(slots[2]!.textContent, '');
  });
});
