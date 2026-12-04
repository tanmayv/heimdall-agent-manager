import { configureStore } from '@reduxjs/toolkit';
import { createRoot } from 'react-dom/client';
import { Provider } from 'react-redux';
import '../../src/ui/styles.css';
import { heimdallApi } from '../../src/ui/api/heimdallApi';
import { SettingsModal } from '../../src/ui/components/settings/SettingsModal';
import { voiceFixtureProfile, voiceFixtureProviders, voiceSettingsFixture } from './voiceSettingsFixture';

const stt = voiceFixtureProviders[0];
const deepgram = { ...stt, id: 'vp_deepgram', connection_revision: 'vpc_deepgram',
  config: { ...stt.config, name: 'WhisperKit fixture', protocol: 'deepgram-live' as const } };
const fixture = voiceSettingsFixture({ seed: [...voiceFixtureProviders, deepgram], initialProfile: voiceFixtureProfile, fallback: window.fetch.bind(window) });
window.fetch = fixture.fetchMock;
Object.assign(window, { voiceFixtureRequests: fixture.requests });
const store = configureStore({
  reducer: { [heimdallApi.reducerPath]: heimdallApi.reducer },
  middleware: getDefault => getDefault().concat(heimdallApi.middleware),
});
createRoot(document.getElementById('root')!).render(<Provider store={store}>
  <SettingsModal open initialTab={location.hash.includes('/voice') ? 'voice' : undefined} onOpenChange={() => {}}
    user={{ display_name: 'Voice fixture', email: 'fixture@example.test' }} />
</Provider>);
