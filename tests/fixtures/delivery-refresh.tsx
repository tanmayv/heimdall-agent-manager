import React from 'react';
import { createRoot } from 'react-dom/client';
import { Provider } from 'react-redux';
import { configureStore } from '@reduxjs/toolkit';
import { heimdallApi, setupHeimdallApiListeners } from '../../src/ui/api/heimdallApi';
import { handleUserWsEvent, flushQueuedInvalidations } from '../../src/ui/api/wsInvalidation';
import { ChainDeliveryView, TicketDeliverySection } from '../../src/ui/components/workDelivery/DeliveryViews';
import { PaneVisibilityProvider } from '../../src/ui/components/workbench/paneVisibility';
import '../../src/ui/styles.css';

// Synthetic transport around the real components/store. Uses the accepted commit
// from the retired sandbox as read-only evidence; never talks to a live Hub.
const accepted = '02ab499c753d07f7389137256ccbc10af84e0724';
const taskId = 'task_18ee26ad218d2ef6';
const chainId = 'chain_18ee26ab8ab201a2';
let landed = false;
let failure = false;
const requests: string[] = [];
const originalFetch = window.fetch;
window.fetch = async (input, init) => {
  const url = new URL(input instanceof Request ? input.url : String(input), location.href);
  if (!url.pathname.startsWith('/api/v1/')) return originalFetch(input, init);
  requests.push(url.pathname);
  if (failure) return Response.json({ error: { message: 'Temporary observation failure' } }, { status: 503 });
  const bucket = landed ? 'landed' : 'unknown';
  const task = { task_id: taskId, title: 'Retired sandbox submission', state: 'done', bucket, refs: [{
    clone_id: 1, directory_id: 'sandbox-dir', bridge_id: 'sandbox-bridge', device: 'Dawnstar',
    provider: 'git', offline: false, branch: `heimdall/${taskId}`, head_sha: '',
    submitted_head_sha: accepted, submitted_dest_sha: landed ? accepted : '', bucket,
    destination_ref: 'refs/heads/main', reported_at: new Date().toISOString(),
  }] };
  let data: unknown;
  if (url.pathname === `/api/v1/tasks/${taskId}/delivery`) data = { task };
  else if (url.pathname === `/api/v1/task-chains/${chainId}/delivery`) data = {
    items: [task], directories: [{ directory_id: 'sandbox-dir', destination_ref: 'refs/heads/main' }],
  };
  else if (url.pathname.endsWith('/vcs/delivery-details')) data = {
    v: 1, status: 'unavailable', unavailable_reason: 'not_cached', as_of: null,
  };
  else return Response.json({ error: { message: 'Fixture route missing' } }, { status: 404 });
  return Response.json({ data });
};
const store = configureStore({
  reducer: { [heimdallApi.reducerPath]: heimdallApi.reducer },
  middleware: (getDefault) => getDefault().concat(heimdallApi.middleware),
});
setupHeimdallApiListeners(store.dispatch);
const root = createRoot(document.getElementById('root')!);
const render = (visible = true, mounted = true) => root.render(<Provider store={store}>
  {mounted && <PaneVisibilityProvider visible={visible}>
    <TicketDeliverySection chainId={chainId} taskId={taskId} bucket="unknown" onOpenTicket={() => {}} />
    <ChainDeliveryView chainId={chainId} keys={new Map()} />
  </PaneVisibilityProvider>}
</Provider>);
Object.assign(window, { deliveryFixture: {
  requests,
  approved() {
    handleUserWsEvent(store.dispatch, { type: 'task_event', chain_id: chainId, task_id: taskId, kind: 'review_approved' });
    flushQueuedInvalidations();
  },
  observe(value: boolean) { landed = value; },
  fail(value: boolean) { failure = value; },
  render,
} });
render();
