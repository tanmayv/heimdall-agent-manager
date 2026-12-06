// Fixture page for tests/e2e/video_artifact_browser_check.mjs: the Artifact Viewer
// showing a `video` artifact in one state, chosen by ?state=ready|loading|locked|
// other_vault|error. The MP4 itself comes from the check script at /__video-fixture.mp4.
import { configureStore } from '@reduxjs/toolkit';
import { createRoot } from 'react-dom/client';
import { Provider } from 'react-redux';
import '../../src/ui/styles.css';
import { heimdallApi } from '../../src/ui/api/heimdallApi';
import ArtifactViewer from '../../src/ui/components/ArtifactViewer';
import vault, { keyringInstalled } from '../../src/ui/store/vaultSlice';
import workspaceLayout from '../../src/ui/store/workspaceLayoutSlice';
import auxPanes from '../../src/ui/store/auxPanesSlice';
import workspaceChrome from '../../src/ui/store/workspaceChromeSlice';
import { encryptVaultBytes, setActiveVaultKey } from '../../src/ui/utils/vaultCrypto';
import { importKeyring, serializeKeyringBytes } from '../../src/ui/utils/vaultKeyring';

const state = new URLSearchParams(location.search).get('state') || 'ready';
const ARTIFACT = 'art_video_fixture';
const keyring = (vaultId: string, fill: number) => importKeyring(serializeKeyringBytes({
  userId: 'usr_fixture', vaultId, currentEpoch: 1, entries: [{ epoch: 1, key: new Uint8Array(32).fill(fill) }],
}));

async function content(): Promise<Response> {
  if (state === 'loading') return new Promise<Response>(() => {});
  if (state === 'error') return new Response('gone', { status: 500 });
  const mp4 = new Uint8Array(await (await fetch('/__video-fixture.mp4')).arrayBuffer());
  if (state === 'ready') return new Response(mp4, { headers: { 'Content-Type': 'video/mp4' } });
  // locked: sealed and no vault unlocked; other_vault: sealed by a vault that is not the open one.
  const sealed = await encryptVaultBytes(mp4, await keyring('7e57000000000001', 7));
  return new Response(sealed, { headers: { 'Content-Type': 'video/mp4' } });
}

const realFetch = window.fetch.bind(window);
window.fetch = async (input, init) => {
  const url = new URL(String(input instanceof Request ? input.url : input), location.href);
  if (!url.pathname.includes(ARTIFACT)) return realFetch(input, init);
  if (url.pathname.endsWith('/content')) return content();
  return Response.json({ artifact: {
    artifact_id: ARTIFACT, name: 'Recording: Example Domain.mp4', kind: 'video', mime: 'video/mp4',
    link: `artifact://${ARTIFACT}`, size_bytes: 120000, current_version_no: 1,
  } });
};

const store = configureStore({
  reducer: {
    vault, workspaceLayout, auxPanes, workspaceChrome,
    chat: (s: any = { session: { daemonUrl: '', clientToken: 'v1' } }) => s,
    [heimdallApi.reducerPath]: heimdallApi.reducer,
  },
  middleware: getDefault => getDefault({ serializableCheck: false, immutableCheck: false }).concat(heimdallApi.middleware),
});

(async () => {
  if (state === 'other_vault') {
    setActiveVaultKey(await keyring('7e57000000000002', 9));
    store.dispatch(keyringInstalled({ currentEpoch: 1 }));
  }
  createRoot(document.getElementById('root')!).render(<Provider store={store}>
    <ArtifactViewer artifactId={ARTIFACT} daemonUrl="" clientToken="v1" onClose={() => {}} />
  </Provider>);
})();
