import { makeVaultStore } from './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import React, { act } from 'react';

async function harness(run: (h: any) => Promise<void>) {
  const { JSDOM } = await import('jsdom');
  const dom = new JSDOM('<div id="root"></div>', { url: 'https://delivery.test/' });
  const saved = Object.fromEntries(['window', 'document', 'fetch', 'IS_REACT_ACT_ENVIRONMENT'].map((k) => [k, (globalThis as any)[k]]));
  const requests: string[] = [];
  const actions: unknown[] = [];
  const responses = new Map<string, unknown>();
  Object.assign(globalThis, {
    window: dom.window,
    document: dom.window.document,
    IS_REACT_ACT_ENVIRONMENT: true,
    fetch: async (input: string, init?: RequestInit) => {
      const url = new URL(input, dom.window.location.href);
      const path = url.pathname + url.search;
      requests.push(path);
      if (init?.method === 'POST') actions.push(JSON.parse(String(init.body)));
      return Response.json({ data: responses.get(path) }, { status: responses.has(path) ? 200 : 404 });
    },
  });
  const { createRoot } = await import('react-dom/client');
  const { Provider } = await import('react-redux');
  const { heimdallApi } = await import('../src/ui/api/heimdallApi.ts');
  const components = await import('../src/ui/components/workDelivery/DeliveryViews.tsx');
  const status = await import('../src/ui/components/workDelivery/DeliveryStatus.tsx');
  const store = await makeVaultStore();
  const container = dom.window.document.querySelector('#root')!;
  const root = createRoot(container);
  const drain = async () => act(async () => {
    const queries = store.dispatch(heimdallApi.util.getRunningQueriesThunk());
    await Promise.all([...queries, ...store.dispatch(heimdallApi.util.getRunningMutationsThunk())]);
    // Flush RTK auto-batched completion notifications before asserting DOM.
    store.dispatch({ type: 'test/flushDeliveryQueries' });
  });
  const render = async (element: React.ReactNode) => {
    await act(async () => root.render(React.createElement(Provider, { store }, element)));
    await drain();
  };
  const expand = async (details: HTMLDetailsElement) => {
    await act(async () => {
      details.open = true;
      details.dispatchEvent(new dom.window.Event('toggle'));
    });
    await drain();
  };
  try {
    const click = async (button: HTMLButtonElement) => {
      assert.ok(button);
      await act(async () => button.click());
      await drain();
    };
    await run({ container, requests, actions, document: dom.window.document, responses, render, expand, click, components, status });
  } finally {
    await act(async () => root.unmount());
    store.dispatch(heimdallApi.util.resetApiState());
    dom.window.close();
    Object.assign(globalThis, saved);
  }
}

const ref = { clone_id: 7, bridge_id: 'bridge-a', directory_id: 'dir', branch: 'ticket/measure', device: 'Riverwood', bucket: 'unpushed',
  head_sha: 'abc123456789', provider: 'git', reported_at: '2026-12-03T17:00:00Z', destination_ref: 'origin/main' };
const observation = {
  clone_id: '7', bridge_id: 'bridge-a', branch: ref.branch, head_sha: ref.head_sha,
  ahead: 2, behind: 0, dirty_files: 0, diffstat: null, landed_evidence: null,
  cross_copy: null, as_of: ref.reported_at,
};
const available = { v: 1, status: 'ok', unavailable_reason: null, as_of: ref.reported_at };


test('Status chips show aggregate counts and row names, with focusable explanations', async () => {
  await harness(async ({ status, render, container }) => {
    await render(React.createElement(React.Fragment, {},
      React.createElement(status.DeliveryCounts, { rollup: { landed: 1, pending_tasks: 1, needs_integration: 0, unknown: 0 }, includeLanded: true }),
      React.createElement(status.DeliveryStatus, { status: 'unpushed' })));
    const aggregate = container.querySelector('[aria-label="1 ticket · Pending"]');
    const item = container.querySelector('[aria-label="Unpushed"]');
    assert.equal(aggregate.querySelector('[aria-hidden=true]:not(svg)').textContent, '1');
    assert.equal(item.querySelector('[aria-hidden=true]:not(svg)').textContent, 'Unpushed');
    assert.equal(item.tabIndex, 0);
    assert.ok(item.querySelector('svg'));
    assert.equal(container.querySelectorAll('[role=tooltip]').length, 5);
    assert.equal([...container.querySelectorAll('[role=tooltip]')].find((el: Element) => el.id === item.getAttribute('aria-describedby')).textContent, 'Unpushed');
  });
});

test('Chain Delivery fetches one bounded page regardless of row count and keeps saved refs on expand', async () => {
  await harness(async ({ components, container, render, expand, requests, responses }) => {
    for (const scale of [3, 50]) {
      const chainId = `chain-${scale}`;
      const route = `/api/v1/task-chains/${chainId}/delivery`;
      const items = Array.from({ length: scale }, (_, i) => ({
        task_id: `task-${i}`, title: `Ticket ${i}`, bucket: 'unpushed', refs: [ref],
      }));
      const relay = `/api/v1/task-chains/${chainId}/directories/dir/vcs/delivery-details?task_id=task-0`;
      responses.set(relay, { ...available, refs: [observation] });
      responses.set(route, { directories: [{ directory_id: 'dir', destination_ref: 'origin/main' }], items });
      await render(React.createElement(components.ChainDeliveryView, { key: chainId, chainId, keys: new Map() }));
      assert.equal(container.querySelectorAll('.delivery-row').length, scale + 1);
      assert.ok(!requests.includes(relay), 'the relay must stay idle while rows are collapsed');
      assert.doesNotMatch(container.textContent, /ticket\/measure/);
      await expand(container.querySelector('details'));
      assert.match(container.textContent, /ticket\/measure · abc12345/);
      assert.match(container.textContent, /2 \/ 0/);
      assert.equal(requests.filter((p: string) => p === relay).length, 1);
      assert.equal(requests.filter((p: string) => p === route).length, 1);
      assert.ok(!requests.some((p: string) => p.startsWith('/api/v1/tasks/')));
    }
  });
});

test('Ticket panel fetches its single Delivery read on first expand, with last report and checkpoints', async () => {
  await harness(async ({ components, container, render, expand, requests, responses }) => {
    const route = '/api/v1/tasks/task-a/delivery';
    responses.set(route, { task: { task_id: 'task-a', title: 'Measure', bucket: 'unknown', refs: [{ ...ref, offline: true }] },
      checkpoints: [{ ...ref, stage: 'submit', recorded_at: ref.reported_at }] });
    await render(React.createElement(components.TicketDeliverySection, { chainId: 'chain-a', taskId: 'task-a', bucket: 'unknown', onOpenTicket() {} }));
    assert.deepEqual(requests, []);
    await expand(container.querySelector('details'));
    assert.deepEqual(requests, [route]);
    assert.ok(container.querySelector('[aria-label="Device offline"]'));
    assert.match(container.textContent, /Unavailable · 2026-12-03 17:00 UTC/);
    const checkpoints = container.querySelector('details details');
    assert.equal(checkpoints?.firstElementChild?.tagName, 'SUMMARY');
    assert.equal(checkpoints.firstElementChild.textContent, 'Checkpoints');
    assert.equal(checkpoints.open, false, 'opening Delivery must leave the checkpoint history collapsed');
    await expand(checkpoints);
    const history = checkpoints.querySelector('ol');
    assert.match(history.textContent, /submit · Riverwood/);
    assert.match(history.textContent, /ticket\/measure · abc12345/);
    assert.deepEqual(requests, [route], 'opening the checkpoint history must reuse the existing Delivery read');
    assert.doesNotMatch(container.textContent, /Open linked integration ticket/);
  });
});

test('Relay v1 uses clone and branch together, preserves null and zero, and ignores other heads', async () => {
  await harness(async ({ components, container, render, expand, requests, responses }) => {
    const route = '/api/v1/task-chains/main/delivery';
    const relay = '/api/v1/task-chains/main/directories/dir/vcs/delivery-details?task_id=task-a';
    responses.set(route, {
      directories: [{ directory_id: 'dir', destination_ref: 'origin/main' }],
      items: [{ task_id: 'task-a', title: 'Measure', bucket: 'unpushed', refs: [
        ref, { ...ref, clone_id: 8, device: 'Dawnstar' }, { ...ref, branch: 'ticket/older', head_sha: 'saved-head' },
      ] }],
    });
    responses.set(relay, { ...available, future_addition: 'ignored', refs: [
      { ...observation, cross_copy: { state: 'different', other_clone_ids: ['8'] }, future_addition: 'ignored' },
      { ...observation, clone_id: '8', ahead: null, behind: null, dirty_files: null, as_of: null, cross_copy: { state: 'same', other_clone_ids: [] } },
      { ...observation, branch: 'ticket/older', head_sha: 'moved-since-report', ahead: 67 },
    ] });
    await render(React.createElement(components.ChainDeliveryView, { chainId: 'main', keys: new Map() }));
    await expand(container.querySelector('details'));
    const cells = [...container.querySelectorAll('tbody tr')].map((row: Element) => [...row.querySelectorAll('td')].map((cell) => cell.textContent));
    assert.deepEqual(cells.map((row) => [row[3], row[4]]), [['2 / 0', '0'], ['— / —', '—'], ['— / —', '—']]);
    assert.match(cells[0][1] || '', /Copies differ$/);
    assert.doesNotMatch(cells[1][1] || '', /Copies/);
    assert.equal(container.querySelectorAll('tbody tr')[1]?.querySelector('time')?.getAttribute('datetime'), new Date(ref.reported_at).toISOString());
    assert.deepEqual(requests, [route, relay]);
  });
});

test('Typed relay unavailability keeps the saved ref, and orphan details load separately only on expand', async () => {
  await harness(async ({ components, container, render, expand, requests, responses }) => {
    const route = '/api/v1/task-chains/main/delivery';
    const base = '/api/v1/task-chains/main/directories/dir/vcs/delivery-details';
    responses.set(route, {
      directories: [{ directory_id: 'dir', destination_ref: 'origin/main' }],
      items: [{ task_id: 'task-a', title: 'Measure', bucket: 'unpushed', refs: [ref] }],
    });
    responses.set(`${base}?task_id=task-a`, { v: 1, status: 'unavailable', unavailable_reason: 'bridge_offline', as_of: null });
    responses.set(`${base}?orphans=1`, { ...available, orphans: [{
      clone_id: '7', bridge_id: 'bridge-a', kind: 'worktree', name: 'experiment/uncached',
      path: '/sample/experiment', head_sha: 'abc23456789', ahead: null, as_of: ref.reported_at,
    }] });
    await render(React.createElement(components.ChainDeliveryView, { chainId: 'main', keys: new Map() }));
    const [ticket, orphans] = container.querySelectorAll('details');
    assert.deepEqual(requests, [route]);
    await expand(ticket);
    assert.match(ticket.textContent, /Bridge offline/);
    assert.match(ticket.textContent, /ticket\/measure · abc12345/);
    assert.match(ticket.textContent, /Unavailable · 2026-12-03 17:00 UTC/);
    assert.deepEqual(requests, [route, `${base}?task_id=task-a`]);
    await expand(orphans);
    assert.match(orphans.textContent, /experiment\/uncached/);
    assert.match(orphans.textContent, /Riverwood/);
    assert.match(orphans.textContent, /No linked ticket/);
    assert.deepEqual(requests, [route, `${base}?task_id=task-a`, `${base}?orphans=1`]);
  });
});

test('A configured chain with no tickets can still discover orphans on demand', async () => {
  await harness(async ({ components, container, render, expand, requests, responses }) => {
    const list = '/api/v1/task-chains/empty/delivery';
    const relay = '/api/v1/task-chains/empty/directories/dir/vcs/delivery-details?orphans=1';
    responses.set(list, { directories: [{ directory_id: 'dir', destination_ref: 'origin/main' }], items: [] });
    responses.set(relay, { ...available, orphans: [{
      clone_id: '12', bridge_id: 'bridge-unlabelled', kind: 'worktree', name: 'experiments/local-only',
      path: '/sample/local-only', head_sha: 'ffabc23456789', ahead: 1, as_of: ref.reported_at,
    }, {
      clone_id: '13', bridge_id: 'bridge-inventory', kind: 'branch', name: 'experiments/pending',
      path: null, head_sha: 'aabc23456789', ahead: 2, as_of: ref.reported_at,
    }] });
    await render(React.createElement(components.ChainDeliveryView, {
      chainId: 'empty', keys: new Map(), bridges: [{ bridge_id: 'bridge-inventory', label: 'Dawnstar' }],
    }));
    assert.match(container.textContent, /No tickets have been reported/);
    const orphans = container.querySelector('details');
    assert.match(orphans.textContent, /Orphan worktrees/);
    assert.deepEqual(requests, [list]);
    await expand(orphans);
    assert.match(orphans.textContent, /experiments\/local-only/);
    assert.match(orphans.textContent, /bridge-unlabelled/);
    assert.match(orphans.textContent, /Dawnstar/);
    assert.deepEqual(requests, [list, relay]);
  });
});

test('Clearing a destination leaves historical work refs readable without a relay request', async () => {
  await harness(async ({ components, container, render, expand, requests, responses }) => {
    const list = '/api/v1/task-chains/no-dest/delivery';
    responses.set(list, {
      directories: [{ directory_id: 'dir', destination_ref: '' }],
      items: [{ task_id: 'old-ticket', title: 'Old ticket', bucket: 'unpushed', refs: [ref] }],
    });
    await render(React.createElement(components.ChainDeliveryView, { chainId: 'no-dest', keys: new Map() }));
    assert.match(container.textContent, /No destination set/);
    assert.doesNotMatch(container.textContent, /Orphan worktrees/);
    const ticket = container.querySelector('details');
    assert.match(ticket.textContent, /Old ticket/);
    await expand(ticket);
    assert.match(ticket.textContent, /ticket\/measure · abc12345/);
    assert.match(ticket.textContent, /Saved report · 2026-12-03 17:00 UTC/);
    assert.deepEqual(requests, [list]);
  });
});

for (const mode of ['offline', 'jj'] as const) {
  test(`A first page of ${mode} refs leaves saved rows and a later online Git page reachable`, async () => {
    await harness(async ({ components, container, render, expand, click, requests, responses }) => {
      const list = `/api/v1/task-chains/mixed-${mode}/delivery`;
      const continuation = `${list}?cursor=next-page`;
      const directories = [{ directory_id: 'dir', destination_ref: 'origin/main' },
        { directory_id: 'git-dir', destination_ref: 'origin/main' }];
      responses.set(list, { directories, next_cursor: 'next-page', items: [{
        task_id: 'saved', title: 'Saved ticket', bucket: 'unknown',
        refs: [{ ...ref, offline: mode === 'offline', provider: mode === 'jj' ? 'jj' : 'git' }],
      }] });
      responses.set(continuation, { directories, items: [{
        task_id: 'healthy', title: 'Online Git ticket', bucket: 'unpushed',
        refs: [{ ...ref, clone_id: 8, directory_id: 'git-dir', device: 'Dawnstar', branch: 'ticket/online' }],
      }] });
      await render(React.createElement(components.ChainDeliveryView, { chainId: `mixed-${mode}`, keys: new Map() }));
      assert.match(container.textContent, mode === 'offline' ? /Bridge offline/ : /Unsupported repository/);
      const saved = container.querySelector('details');
      assert.match(saved.textContent, /Saved ticket/);
      if (mode === 'offline') {
        await click([...container.querySelectorAll('button')].find((button: Element) => button.textContent === 'View saved report'));
        assert.equal(saved.open, true);
        await expand(saved);
      } else {
        await expand(saved);
      }
      assert.match(saved.textContent, /ticket\/measure · abc12345/);
      assert.deepEqual(requests, [list]);
      await click([...container.querySelectorAll('button')].find((button: Element) => button.textContent === 'More tickets'));
      assert.match(container.textContent, /Online Git ticket/);
      assert.ok(saved.isConnected && saved.open, 'pagination keeps the expanded saved row');
      assert.match(container.textContent, /Orphan worktrees/);
      assert.deepEqual(requests, [list, continuation]);
    });
  });
}

test('The ticket panel explains a removed destination and keeps the saved ref without a targetless callout', async () => {
  await harness(async ({ components, container, render, expand, requests, responses }) => {
    const list = '/api/v1/tasks/historical/delivery';
    responses.set(list, { task: {
      task_id: 'historical', title: 'Historical ticket', bucket: 'needs_integration',
      refs: [{ ...ref, destination_ref: '', bucket: 'needs_integration', cause: 'conflict' }],
    } });
    await render(React.createElement(components.TicketDeliverySection, {
      chainId: 'main', taskId: 'historical', bucket: 'needs_integration', onOpenTicket() {},
    }));
    await expand(container.querySelector('details'));
    const headings = [...container.querySelectorAll('h3')].map((el: Element) => el.textContent);
    assert.ok(headings.includes('No destination set'));
    assert.ok(headings.every((heading) => !heading?.includes('Integration needed')));
    assert.match(container.textContent, /ticket\/measure · abc12345/);
    assert.match(container.textContent, /Saved report · 2026-12-03 17:00 UTC/);
    assert.deepEqual(requests, [list]);
  });
});

test('Orphan directory choices with the same destination name are distinct and request only the selected directory', async () => {
  await harness(async ({ components, container, render, expand, click, requests, responses }) => {
    const list = '/api/v1/task-chains/main/delivery';
    const relay = '/api/v1/task-chains/main/directories/dir-right/vcs/delivery-details?orphans=1';
    responses.set(list, { directories: [
      { directory_id: 'dir-left', destination_ref: 'origin/main' },
      { directory_id: 'dir-right', destination_ref: 'origin/main' },
    ], items: [] });
    responses.set(relay, { ...available, orphans: [] });
    await render(React.createElement(components.ChainDeliveryView, { chainId: 'main', keys: new Map() }));
    await expand(container.querySelector('details'));
    const choices = [...container.querySelectorAll('[aria-label="Load details from a directory"] button')];
    assert.deepEqual(choices.map((button: Element) => button.textContent), ['origin/main · dir-left', 'origin/main · dir-right']);
    assert.deepEqual(requests, [list]);
    await click(choices[1]);
    assert.deepEqual(requests, [list, relay]);
    assert.deepEqual(choices.map((button: Element) => button.getAttribute('aria-pressed')), ['false', 'true']);
    assert.match(container.textContent, /No orphan worktrees reported/);
  });
});

test('Ticket directories with the same device name are distinct and never fetched together', async () => {
  await harness(async ({ components, container, render, expand, click, requests, responses }) => {
    const list = '/api/v1/tasks/task-a/delivery';
    const relay = '/api/v1/task-chains/main/directories/dir-secondary/vcs/delivery-details?task_id=task-a';
    responses.set(list, { task: { task_id: 'task-a', title: 'Measure', bucket: 'unpushed', refs: [
      { ...ref, device: 'Riverwood', directory_id: 'dir-primary' },
      { ...ref, device: 'Riverwood', directory_id: 'dir-secondary', clone_id: 8 },
    ] } });
    responses.set(relay, { ...available, refs: [{ ...observation, clone_id: '8' }] });
    await render(React.createElement(components.TicketDeliverySection, {
      chainId: 'main', taskId: 'task-a', bucket: 'unpushed', onOpenTicket() {},
    }));
    await expand(container.querySelector('details'));
    const choices = [...container.querySelectorAll('[aria-label="Load details from a directory"] button')];
    assert.deepEqual(choices.map((button: Element) => button.textContent), ['Riverwood · dir-primary', 'Riverwood · dir-secondary']);
    assert.deepEqual(requests, [list]);
    await click(choices[1]);
    assert.deepEqual(requests, [list, relay]);
    assert.deepEqual(choices.map((button: Element) => button.getAttribute('aria-pressed')), ['false', 'true']);
    assert.match(container.textContent, /2 \/ 0/);
  });
});

test('Push and Merge preview the exact branch and target before a mutation', async () => {
  await harness(async ({ components, container, document, render, expand, click, requests, actions, responses }) => {
    const route = '/api/v1/tasks/task-a/delivery';
    const actionRoute = '/api/v1/tasks/task-a/owner-action';
    for (const [action, label, bucket, target] of [
      ['push', 'Push', 'unpushed', 'origin/topic'],
      ['merge', 'Merge with parent', 'not_landed', 'refs/heads/main'],
    ]) {
      responses.set(route, { task: { task_id: 'task-a', title: 'Measure', refs: [{ ...ref, bucket }] } });
      // Mount a distinct ticket so each scenario reads a fresh Delivery row.
      const taskId = action === 'push' ? 'task-a' : 'task-b';
      const delivery = route.replace('task-a', taskId);
      const endpoint = actionRoute.replace('task-a', taskId);
      responses.set(delivery, { task: { task_id: taskId, title: 'Measure', refs: [{ ...ref, bucket }] } });
      responses.set(endpoint, { ok: true, code: '', branch: ref.branch, target, bridge: 'verified-placement' });
      await render(React.createElement(components.TicketDeliverySection, {
        key: taskId, chainId: 'main', taskId, bucket, title: 'Measure', onOpenTicket: () => {},
      }));
      await expand(container.querySelector('details'));
      const control = [...container.querySelectorAll('summary button')].find((el) => el.textContent === label);
      assert.ok(control && !control.disabled);
      await click(control);
      const modal = document.querySelector('[role="dialog"]');
      assert.ok(modal);
      assert.deepEqual([...modal.querySelectorAll('code')].map((el) => el.textContent), [ref.branch, target]);
      assert.deepEqual(actions.at(-1), { action, preview: true });
      assert.equal(requests.filter((path) => path === endpoint).length, 1);
      if (action === 'merge') assert.match(modal.textContent, /does not push/i);
      await click([...modal.querySelectorAll('button')].find((el) => el.textContent === label));
      assert.equal(requests.filter((path) => path === endpoint).length, 2);
      assert.match(actions.at(-1).request_id, /^[a-f0-9-]{36}$/);
      assert.deepEqual({ ...actions.at(-1), request_id: undefined }, {
        action, request_id: undefined, bridge: 'verified-placement', branch: ref.branch, target,
      });
      assert.equal(document.querySelector('[role="dialog"]'), null);
    }
  });
});

test('Commit uses the selected dirty diagnostic on both Delivery surfaces without extra reads', async () => {
  await harness(async ({ components, container, render, expand, requests, responses }) => {
    for (const surface of ['ticket', 'chain']) {
      const chainId = `dirty-${surface}`;
      const taskId = `task-${surface}`;
      const task = { task_id: taskId, title: 'Dirty conflict', bucket: 'needs_integration', refs: [
        { ...ref, bucket: 'needs_integration', cause: 'diverged' },
      ] };
      const page = surface === 'ticket' ? `/api/v1/tasks/${taskId}/delivery` : `/api/v1/task-chains/${chainId}/delivery`;
      const relay = `/api/v1/task-chains/${chainId}/directories/dir/vcs/delivery-details?task_id=${taskId}`;
      responses.set(page, surface === 'ticket' ? { task } : {
        items: [task], directories: [{ directory_id: 'dir', destination_ref: 'origin/main' }],
      });
      responses.set(relay, { ...available, refs: [
        { ...observation, dirty_files: 2 },
      ] });
      const before = requests.length;
      if (surface === 'ticket') {
        await render(React.createElement(components.TicketDeliverySection, {
          key: taskId, chainId, taskId, bucket: task.bucket, onOpenTicket: () => {},
        }));
      } else {
        await render(React.createElement(components.ChainDeliveryView, { key: chainId, chainId, keys: new Map() }));
      }
      await expand(container.querySelector('details'));
      const commit = [...container.querySelectorAll<HTMLButtonElement>('[data-delivery-actions-slot] button')]
        .find((button) => button.textContent === 'Commit');
      assert.ok(commit && !commit.disabled, `Commit is available in the ${surface} view despite needs_integration`);
      assert.equal(container.querySelector('tbody tr td:nth-child(5)').textContent, '2');
      assert.deepEqual(requests.slice(before), [page, relay]);
    }
  });
});

test('Saved submitted delivery labels exact proof separately from a later live head', async () => {
  await harness(async ({ components, container, render, expand, responses }) => {
    const route = '/api/v1/tasks/submitted/delivery';
    const saved = { ...ref, submitted_head_sha: 'dddddddddddd' };
    responses.set(route, { task: {
      task_id: 'submitted', title: 'Submitted ticket', bucket: 'unknown',
      refs: [
        { ...saved, bucket: 'not_landed', submitted_dest_sha: 'eeeeeeeeeeee' },
        { ...saved, clone_id: 8, head_sha: '', bucket: 'landed', submitted_dest_sha: 'ffffffffffff' },
        { ...saved, clone_id: 9, head_sha: '', bucket: 'unknown' },
      ],
    } });
    await render(React.createElement(components.TicketDeliverySection, {
      chainId: 'main', taskId: 'submitted', bucket: 'unknown', onOpenTicket() {},
    }));
    await expand(container.querySelector('details'));
    const rows = [...container.querySelectorAll('tbody tr')];
    assert.equal(rows.length, 3);
    assert.ok(rows[0].querySelector('[aria-label="Pending"]'));
    assert.match(rows[0].textContent, /ticket\/measure · abc12345/);
    assert.match(rows[0].textContent, /Submitted dddddddd · Destination eeeeeeee/);
    assert.ok(rows[1].querySelector('[aria-label="Landed"]'));
    assert.match(rows[1].textContent, /Ancestor match/);
    assert.ok(rows[2].querySelector('[aria-label="Unverified"]'));
  });
});
