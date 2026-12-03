import { makeVaultStore } from './helpers/vaultEndpointHarness.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import React, { act } from 'react';

async function harness(run: (h: any) => Promise<void>) {
  const { JSDOM } = await import('jsdom');
  const dom = new JSDOM('<div id="root"></div>', { url: 'https://delivery.test/' });
  const saved = Object.fromEntries(['window', 'document', 'fetch', 'IS_REACT_ACT_ENVIRONMENT'].map((k) => [k, (globalThis as any)[k]]));
  const requests: string[] = [];
  const responses = new Map<string, unknown>();
  Object.assign(globalThis, {
    window: dom.window,
    document: dom.window.document,
    IS_REACT_ACT_ENVIRONMENT: true,
    fetch: async (input: string) => {
      const url = new URL(input, dom.window.location.href);
      const path = url.pathname + url.search;
      requests.push(path);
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
    await Promise.all(queries);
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
    await run({ container, requests, responses, render, expand, components, status });
  } finally {
    await act(async () => root.unmount());
    store.dispatch(heimdallApi.util.resetApiState());
    dom.window.close();
    Object.assign(globalThis, saved);
  }
}

const ref = { clone_id: 7, directory_id: 'dir', branch: 'ticket/measure', device: 'Riverwood', bucket: 'unpushed',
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
    assert.match(container.textContent, /Checkpoints/);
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
      { ...observation, cross_copy: { state: 'diverged', other_clone_ids: ['8'] }, future_addition: 'ignored' },
      { ...observation, clone_id: '8', ahead: null, behind: null, dirty_files: null },
      { ...observation, branch: 'ticket/older', head_sha: 'moved-since-report', ahead: 67 },
    ] });
    await render(React.createElement(components.ChainDeliveryView, { chainId: 'main', keys: new Map() }));
    await expand(container.querySelector('details'));
    const cells = [...container.querySelectorAll('tbody tr')].map((row: Element) => [...row.querySelectorAll('td')].map((cell) => cell.textContent));
    assert.deepEqual(cells.map((row) => [row[3], row[4]]), [['2 / 0', '0'], ['— / —', '—'], ['— / —', '—']]);
    assert.match(cells[0][1] || '', /Copies diverged/);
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
    assert.match(orphans.textContent, /No linked ticket/);
    assert.deepEqual(requests, [route, `${base}?task_id=task-a`, `${base}?orphans=1`]);
  });
});
