// Browser-only fixture. The deck uses its real request and error code paths,
// but all API responses are synthetic and the browser runner blocks remote hosts.
import React from 'react';
import { createRoot } from 'react-dom/client';
import { Provider } from 'react-redux';
import { configureStore } from '@reduxjs/toolkit';
import { heimdallApi } from '../../src/ui/api/heimdallApi';
import { AttentionDeck } from '../../src/ui/components/attention/AttentionDeck';
import vault from '../../src/ui/store/vaultSlice';
import { createHiddenCards } from '../../src/ui/services/attention/hiddenCards';
import '../../src/ui/styles.css';

const store = configureStore({
  reducer: { vault, [heimdallApi.reducerPath]: heimdallApi.reducer },
  middleware: (g) => g().concat(heimdallApi.middleware),
});
const card = {
  card_id: 'crd_fixture_archive', kind: 'approval', provider: 'knowledge_topic_change',
  status: 'pending', reason: 'approval', type: 'approve', urgency: 'warn',
  headline: 'Archive knowledge topic', attention_since: new Date().toISOString(),
  operation_labels: ['Archive knowledge topic'], action_refs: {}, context: {},
};
const retryable = new URLSearchParams(location.search).has('retryable');
let cards = sessionStorage.getItem('topic-card-retired') ? [] :
  retryable ? [card] : [card, { ...card, card_id: 'crd_fixture_duplicate' }];

window.fetch = async (input, init) => {
  const path = new URL(input instanceof Request ? input.url : String(input), location.href);
  if (path.pathname.endsWith('/accept') && init?.method === 'POST') {
    if (retryable) return Response.json({ error: { message: 'Could not save the topic. Try again or reject the proposal.' } }, { status: 500 });
    cards = [];
    sessionStorage.setItem('topic-card-retired', '1');
    return Response.json({ error: { message: 'This proposal was removed because a knowledge topic changed.' } }, { status: 409 });
  }
  if (path.pathname.endsWith('/reject') && init?.method === 'POST') {
    cards = cards.filter((row) => !path.pathname.endsWith('/' + row.card_id + '/reject'));
    return Response.json({ data: { status: 'rejected' } });
  }
  if (path.pathname.endsWith('/attention')) {
    const kind = path.searchParams.get('kind');
    return Response.json({ data: {
      counts: { total: cards.length, approval: cards.length },
      items: !kind || kind === 'approval' ? cards : [],
    } });
  }
  return Response.json({ data: {} });
};

createRoot(document.getElementById('root')!).render(
  <Provider store={store}>
    <AttentionDeck open range="all" onClose={() => {}} onRangeChange={() => {}} hiddenCards={createHiddenCards()} />
  </Provider>,
);
