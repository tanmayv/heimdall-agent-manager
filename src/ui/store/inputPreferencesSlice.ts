import { createSlice, type Middleware, type PayloadAction } from '@reduxjs/toolkit';
import {
  resolveEnabledGroups,
  type TerminalKeyGroupId,
  type TerminalPaneKind,
} from '../components/shells/terminalKeys';

export const INPUT_PREFERENCES_STORAGE_KEY = 'heimdall:input-preferences:v1';

/**
 * REQ-KEYBAR-1/2 — the terminal touch key bar's per-device choices. Every field is optional:
 * absent means "use the default" (bar shown on touch devices; default keys per pane kind), so a
 * value saved before the key bar existed loads unchanged and nothing needs migrating.
 */
export interface TerminalKeyBarPreferences {
  /** The pane's `⌨ Keys` toggle. Absent = follow the device (shown on touch devices). */
  visible?: boolean;
  /** Enabled key groups per pane kind. Absent = that kind's defaults; [] = all off. */
  enabledKeys?: Partial<Record<TerminalPaneKind, TerminalKeyGroupId[]>>;
}

export interface InputPreferencesState {
  useExternalKeyboard: boolean;
  terminalKeyBar?: TerminalKeyBarPreferences;
}

const PANE_KINDS: TerminalPaneKind[] = ['shell', 'agent'];

function parseTerminalKeyBar(raw: unknown): TerminalKeyBarPreferences | undefined {
  if (!raw || typeof raw !== 'object') return undefined;
  const source = raw as { visible?: unknown; enabledKeys?: unknown };
  const out: TerminalKeyBarPreferences = {};
  if (typeof source.visible === 'boolean') out.visible = source.visible;
  if (source.enabledKeys && typeof source.enabledKeys === 'object') {
    const enabled: Partial<Record<TerminalPaneKind, TerminalKeyGroupId[]>> = {};
    for (const kind of PANE_KINDS) {
      const saved = (source.enabledKeys as Record<string, unknown>)[kind];
      if (Array.isArray(saved)) enabled[kind] = resolveEnabledGroups(kind, saved);
    }
    if (Object.keys(enabled).length > 0) out.enabledKeys = enabled;
  }
  return Object.keys(out).length > 0 ? out : undefined;
}

function parsePreference(raw: string | null): InputPreferencesState {
  try {
    const saved = raw ? JSON.parse(raw) : null;
    const terminalKeyBar = parseTerminalKeyBar(saved?.terminalKeyBar);
    return {
      useExternalKeyboard: saved?.useExternalKeyboard === true,
      ...(terminalKeyBar ? { terminalKeyBar } : {}),
    };
  } catch {
    return { useExternalKeyboard: false };
  }
}

function loadPreference(): InputPreferencesState {
  try {
    return parsePreference(typeof window === 'undefined' ? null : window.localStorage.getItem(INPUT_PREFERENCES_STORAGE_KEY));
  } catch {
    return { useExternalKeyboard: false };
  }
}

const inputPreferencesSlice = createSlice({
  name: 'inputPreferences',
  // Read on store creation/reset so the browser-local choice survives user switches.
  initialState: loadPreference,
  reducers: {
    externalKeyboardSet(state, action: PayloadAction<boolean>) {
      state.useExternalKeyboard = action.payload;
    },
    terminalKeyBarVisibilitySet(state, action: PayloadAction<boolean>) {
      state.terminalKeyBar = { ...state.terminalKeyBar, visible: action.payload };
    },
    terminalKeyGroupToggled(state, action: PayloadAction<{ paneKind: TerminalPaneKind; group: TerminalKeyGroupId; enabled: boolean }>) {
      const { paneKind, group, enabled } = action.payload;
      const current = resolveEnabledGroups(paneKind, state.terminalKeyBar?.enabledKeys?.[paneKind]);
      const next = enabled ? [...current, group] : current.filter((id) => id !== group);
      state.terminalKeyBar = {
        ...state.terminalKeyBar,
        enabledKeys: { ...state.terminalKeyBar?.enabledKeys, [paneKind]: resolveEnabledGroups(paneKind, next) },
      };
    },
    terminalKeysReset(state, action: PayloadAction<TerminalPaneKind>) {
      const enabledKeys = { ...state.terminalKeyBar?.enabledKeys };
      delete enabledKeys[action.payload];
      const rest: TerminalKeyBarPreferences = { ...state.terminalKeyBar };
      if (Object.keys(enabledKeys).length > 0) rest.enabledKeys = enabledKeys;
      else delete rest.enabledKeys;
      if (Object.keys(rest).length > 0) state.terminalKeyBar = rest;
      else delete state.terminalKeyBar;
    },
    inputPreferencesLoaded(_state, action: PayloadAction<InputPreferencesState>) {
      return action.payload;
    },
  },
});

export const {
  externalKeyboardSet,
  terminalKeyBarVisibilitySet,
  terminalKeyGroupToggled,
  terminalKeysReset,
  inputPreferencesLoaded,
} = inputPreferencesSlice.actions;

const isUserPreferenceChange = (action: unknown) =>
  externalKeyboardSet.match(action) ||
  terminalKeyBarVisibilitySet.match(action) ||
  terminalKeyGroupToggled.match(action) ||
  terminalKeysReset.match(action);

// Persist only dispatched user changes, never reducer initialization or replay.
export const inputPreferencesMiddleware: Middleware = (api) => next => action => {
  const result = next(action);
  if (isUserPreferenceChange(action)) {
    try {
      const state = (api.getState() as { inputPreferences?: InputPreferencesState }).inputPreferences;
      if (state) {
        window.localStorage.setItem(INPUT_PREFERENCES_STORAGE_KEY, JSON.stringify({
          useExternalKeyboard: state.useExternalKeyboard,
          ...(state.terminalKeyBar ? { terminalKeyBar: state.terminalKeyBar } : {}),
        }));
      }
    } catch {
      // In-memory input preferences remain usable without browser storage.
    }
  }
  return result;
};

export const selectUseExternalKeyboard = (state: { inputPreferences?: InputPreferencesState }) =>
  state.inputPreferences?.useExternalKeyboard ?? false;

/** The pane's `⌨ Keys` override, or undefined to follow the device. */
export const selectTerminalKeyBarVisibility = (state: { inputPreferences?: InputPreferencesState }) =>
  state.inputPreferences?.terminalKeyBar?.visible;

/** Enabled key groups for a pane kind, in catalogue order, defaults applied. */
export const selectEnabledTerminalKeyGroups = (
  state: { inputPreferences?: InputPreferencesState },
  paneKind: TerminalPaneKind,
): TerminalKeyGroupId[] => resolveEnabledGroups(paneKind, state.inputPreferences?.terminalKeyBar?.enabledKeys?.[paneKind]);

// Other tabs update Redux without writing back to storage (no echo loop).
export function setupInputPreferencesSync(dispatch: (action: ReturnType<typeof inputPreferencesLoaded>) => unknown) {
  if (typeof window === 'undefined') return () => {};
  const onStorage = (event: StorageEvent) => {
    try {
      if (event.storageArea !== window.localStorage) return;
      if (event.key === INPUT_PREFERENCES_STORAGE_KEY || event.key === null) {
        dispatch(inputPreferencesLoaded(parsePreference(event.newValue)));
      }
    } catch {
      // Accessing localStorage itself can throw in restricted browsers.
    }
  };
  window.addEventListener('storage', onStorage);
  return () => window.removeEventListener('storage', onStorage);
}

export default inputPreferencesSlice.reducer;
