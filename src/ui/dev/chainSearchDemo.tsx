/** Local evidence fixture for REQ-SR-5: the real Home task-chain search over a
 * stubbed bridge list, so each "why search cannot run" message can be seen. No
 * backend or bridge. Not a build entry. Open /chain-search-demo.html?state=…&q=…
 * with state one of: offline, locked, building, error (see BRIDGE_STATES). */
import { createRoot } from 'react-dom/client';
import { Provider } from 'react-redux';
import { configureStore } from '@reduxjs/toolkit';
import { heimdallApi } from '../api/heimdallApi';
import vaultReducer, { keyringInstalled } from '../store/vaultSlice';
import searchTitleReducer from '../store/searchTitleSlice';
import { applyThemeToDocument } from '../store/themeSlice';
import { AuthUserProvider } from '../components/auth/AuthUserContext';
import { HomeChainSearch } from '../components/home/HomeChainSearch';
import { deriveTaskChainSearchKey, setActiveTaskChainSearchKey } from '../utils/taskChainSearchKey';
import '../styles.css';

const OWNER = 'user_demo';
const LIVE = { bridge_id: 'brg_riverwood', status: 'online', runtime_connected: true, vault_status: 'unlocked' };
const BRIDGE_STATES: Record<string, Record<string, unknown>> = {
  offline: { ...LIVE, status: 'offline', runtime_connected: false },
  locked: { ...LIVE, vault_status: 'locked' },
  building: { ...LIVE, task_chain_search_ready: false, recall_ready: true },
  // The 2026-12-19 incident on its chain index: a decrypt failure, recall still fine.
  error: { ...LIVE, task_chain_search_ready: false, recall_ready: true, task_chain_search_last_error: 'decrypt' },
};
const CHAINS = [
  { chain_id: 'chain_1', project_id: 'proj_ham', title: 'Voice pipeline: speech app restart failure', status: 'active', updated_at: new Date().toISOString() },
];

async function main() {
  setActiveTaskChainSearchKey(await deriveTaskChainSearchKey('11'.repeat(32), 1));
  const params = new URLSearchParams(location.search);
  const bridgeRow = BRIDGE_STATES[params.get('state') || 'error'] || BRIDGE_STATES.error;
  const json = (body: unknown) => new Response(JSON.stringify(body), { status: 200, headers: { 'Content-Type': 'application/json' } });
  window.fetch = async (input: RequestInfo | URL) => {
    const url = new URL(String((input as any)?.url ?? input), location.href);
    if (url.pathname.endsWith('/bridges')) return json({ data: [bridgeRow] });
    if (url.pathname.endsWith('/task-chains')) return json({ data: CHAINS });
    return json({ data: {} });
  };
  applyThemeToDocument('default-dark');
  const store = configureStore({
    reducer: { vault: vaultReducer, searchTitle: searchTitleReducer, [heimdallApi.reducerPath]: heimdallApi.reducer },
    middleware: (gdm) => gdm({ serializableCheck: false, immutableCheck: false }).concat(heimdallApi.middleware),
  });
  store.dispatch(keyringInstalled({ currentEpoch: 1 })); // the search runs only while unlocked
  createRoot(document.getElementById('root')!).render(
    <Provider store={store}>
      <AuthUserProvider value={{ user_id: OWNER } as any}>
        <div style={{ maxWidth: 640, margin: '48px auto' }}><HomeChainSearch /></div>
      </AuthUserProvider>
    </Provider>,
  );
  const q = params.get('q');
  if (!q) return;
  for (let i = 0; i < 100; i += 1) {
    const input = document.querySelector<HTMLInputElement>('[data-debug-id="home-chain-search-input"]');
    if (input) {
      Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(input, q);
      input.dispatchEvent(new Event('input', { bubbles: true }));
      return;
    }
    await new Promise((r) => setTimeout(r, 50));
  }
}
void main();
