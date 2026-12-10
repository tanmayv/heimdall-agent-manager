import { combineReducers, configureStore, createAction } from '@reduxjs/toolkit';
import { desktopUpdateMutationGuard } from '../utils/desktopUpdatePreparation';
import { heimdallApi, setupHeimdallApiListeners } from '../api/heimdallApi';
import { vaultCacheInvalidationMiddleware } from '../api/vaultCacheInvalidation';
import { paneDeferralResetMiddleware } from '../api/wsInvalidation';
import { analyticsMiddleware } from '../analytics/milestones';
import '../api/endpoints/tasks';
import '../api/endpoints/chats';
import '../api/endpoints/agents';
import '../api/endpoints/sidebar';
import chatReducer from './chatSlice';
import taskReducer from './taskSlice';
import memoryReducer from './memorySlice';
import projectReducer from './projectSlice';
import homeReducer from './homeSlice';
import composerContextReducer from './composerContextSlice';
import chainViewReducer from './chainViewSlice';
import attentionReducer from './attentionSlice';
import toastReducer from './toastSlice';
import notificationsReducer, { uiSoundPreferencesSynced, uiSoundsEnabledSet, voiceCommandSoundEnabledSet } from './notificationsSlice';
import { uiSoundPlayer, voiceCommandCuePlayer } from '../services/uiSounds/playback';
import { clearUiSoundTabs } from '../services/uiSounds/tabs';
import agentActivityReducer from './agentActivitySlice';
import agentOutputReducer from './agentOutputSlice';
import toolActivityReducer from './toolActivitySlice';
import agentRunActivityReducer from './agentRunActivitySlice';
import cardsReducer from './cardsSlice';
import themeReducer from './themeSlice';
import inputPreferencesReducer, { inputPreferencesMiddleware, setupInputPreferencesSync } from './inputPreferencesSlice';
import vaultReducer from './vaultSlice';
import deviceVaultReducer from './deviceVaultSlice';
import searchTitleReducer from './searchTitleSlice';
import workspaceLayoutReducer from './workspaceLayoutSlice';
import auxPanesReducer from './auxPanesSlice';
import workspaceChromeReducer from './workspaceChromeSlice';

export const priorUserClientStateCleared = createAction('heimdall/priorUserClientStateCleared');

const appReducer = combineReducers({
  chat: chatReducer,
  tasks: taskReducer,
  memory: memoryReducer,
  projects: projectReducer,
  home: homeReducer,
  chainView: chainViewReducer,
  composerContext: composerContextReducer,
  attention: attentionReducer,
  toasts: toastReducer,
  notifications: notificationsReducer,
  cards: cardsReducer,
  theme: themeReducer,
  inputPreferences: inputPreferencesReducer,
  vault: vaultReducer,
  deviceVault: deviceVaultReducer,
  searchTitle: searchTitleReducer,
  // Global Workspace: Main split tree of agent chats + ONE aux dock (Jetski parity).
  workspaceLayout: workspaceLayoutReducer,
  auxPanes: auxPanesReducer,
  workspaceChrome: workspaceChromeReducer,
  // Ephemeral, non-cache agent activity (push-only bubbles). Reset with the rest
  // of client state on user switch via the priorUserClientStateCleared handling
  // in rootReducer below.
  agentActivity: agentActivityReducer,
  // G12: streamed agent output, UI memory only (never persisted, gone on reload).
  agentOutput: agentOutputReducer,
  toolActivity: toolActivityReducer,
  agentRunActivity: agentRunActivityReducer,
  [heimdallApi.reducerPath]: heimdallApi.reducer,
});

const uiSoundLifecycle = () => (next: (action: unknown) => unknown) => (action: unknown) => {
  if (priorUserClientStateCleared.match(action)) {
    clearUiSoundTabs();
    uiSoundPlayer.reset();
    voiceCommandCuePlayer.stop();
  }
  if ((uiSoundsEnabledSet.match(action) && !action.payload) ||
      (uiSoundPreferencesSynced.match(action) && !action.payload.enabled)) {
    uiSoundPlayer.stopAutomatic();
    voiceCommandCuePlayer.stop();
  }
  if ((voiceCommandSoundEnabledSet.match(action) && !action.payload) ||
      (uiSoundPreferencesSynced.match(action) && !action.payload.voiceCommandEnabled)) voiceCommandCuePlayer.stop();
  return next(action);
};

const rootReducer = (state: ReturnType<typeof appReducer> | undefined, action: any) => {
  if (action.type === priorUserClientStateCleared.type) {
    state = undefined;
  }
  return appReducer(state, action);
};

const actionLogger = (store: any) => (next: any) => (action: any) => {
  if (import.meta.env.DEV && !String(action.type).startsWith('composerContext/') &&
      action.meta?.arg?.endpointName !== 'sendConversationMessage') {
    console.log('[Redux Action]', action.type, action.payload);
  }
  return next(action);
};

export const store = configureStore({
  reducer: rootReducer,
  // REQ-MEM-UI-4: the DevTools enhancer keeps an action/state history; production tabs
  // pay for it in retained heap, so it is wired only in development builds.
  devTools: import.meta.env.DEV,
  middleware: (getDefaultMiddleware) =>
    // REQ-CACHE-1: vaultCacheInvalidationMiddleware runs BEFORE heimdallApi.middleware
    // so the reset it dispatches on a lock/unlock transition is handled by the API
    // middleware in the same pass. See api/vaultCacheInvalidation.ts.
    getDefaultMiddleware().prepend(desktopUpdateMutationGuard).concat(
      actionLogger,
      inputPreferencesMiddleware,
      vaultCacheInvalidationMiddleware,
      // Sees the resetApiState that vaultCacheInvalidationMiddleware or a user switch
      // dispatches, and drops owner-specific deferral state with it.
      paneDeferralResetMiddleware,
      heimdallApi.middleware,
      // REQ-PH-5: funnel milestones from Hub answers; a no-op while analytics is off (no key).
      analyticsMiddleware,
      uiSoundLifecycle,
    ),
});

setupHeimdallApiListeners(store.dispatch);
setupInputPreferencesSync(store.dispatch);
