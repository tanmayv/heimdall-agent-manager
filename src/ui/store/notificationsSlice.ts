import { createSlice, type PayloadAction } from '@reduxjs/toolkit';
import type { NotificationCategory } from '../api/notificationMapper';
import { desktopNotifications } from '../utils/desktopNotifications.ts';
import { desktopCapabilities } from '../bridge/desktopBridge.ts';
import { loadUiSoundPreferences, type UiSoundPreferences, type UiSoundChoice, type UiSoundEvent } from '../services/uiSounds/preferences.ts';

// Native OS notification settings for browser and Electron delivery.
//
// v1 scope: a single master enable toggle plus per-category toggles (chat,
// attention). Persistence uses localStorage directly (mirroring the shell's
// existing `heimdall:*` keys) so the setting survives reloads without new
// backend plumbing. Default is OFF until the user explicitly enables it from
// the Settings toggle (which is also the only place we request permission).

export type NotificationPermission = 'default' | 'granted' | 'denied' | 'unsupported';

export type NotificationCategoryPrefs = Record<NotificationCategory, boolean>;

export type NotificationsState = {
  // Master switch. Even when true, notifications only fire if permission is
  // 'granted' and the event passes the current-conversation focus policy.
  enabled: boolean;
  // Per-category opt-outs (both default on when the master switch is enabled).
  categories: NotificationCategoryPrefs;
  // Browser permission, or desktop API capability (OS policy is checked by the
  // native backend). Updated via explicit user gesture / feature detection.
  permission: NotificationPermission;
  // In-app audio does not require OS notification permission.
  sounds: UiSoundPreferences;
};

export const NOTIFICATIONS_STORAGE_KEY = 'heimdall:notifications:v1';

function detectPermission(): NotificationPermission {
  try {
    if (desktopCapabilities().desktop) {
      return desktopNotifications()?.supported === true ? 'granted' : 'unsupported';
    }
    if (typeof window === 'undefined' || !('Notification' in window) || !window.Notification) {
      return 'unsupported';
    }
    const current = window.Notification.permission;
    if (current === 'granted' || current === 'denied' || current === 'default') return current;
    return 'default';
  } catch (_err) {
    return 'unsupported';
  }
}

function loadPersisted(): Pick<NotificationsState, 'enabled' | 'categories' | 'sounds'> {
  let parsed: any;
  try {
    const raw = typeof window === 'undefined' ? null : window.localStorage.getItem(NOTIFICATIONS_STORAGE_KEY);
    if (raw) parsed = JSON.parse(raw);
  } catch (_err) {
    /* use defaults if storage is unavailable or invalid */
  }
  return {
    enabled: Boolean(parsed?.enabled),
    categories: {
      chat: parsed?.categories?.chat !== false,
      attention: parsed?.categories?.attention !== false,
    },
    sounds: loadUiSoundPreferences(parsed?.sounds),
  };
}

function persist(state: NotificationsState) {
  try {
    if (typeof window === 'undefined' || !window.localStorage) return;
    window.localStorage.setItem(NOTIFICATIONS_STORAGE_KEY, JSON.stringify({ enabled: state.enabled, categories: state.categories, sounds: state.sounds }));
  } catch (_err) {
    /* ignore persistence errors (private mode, quota) */
  }
}

function buildInitialState(): NotificationsState {
  const persisted = loadPersisted();
  const permission = detectPermission();
  return {
    // Never leave the master switch "on" if we cannot actually notify.
    enabled: persisted.enabled && permission === 'granted',
    categories: persisted.categories,
    permission,
    sounds: persisted.sounds,
  };
}

const notificationsSlice = createSlice({
  name: 'notifications',
  initialState: buildInitialState,
  reducers: {
    // Recompute permission from the live browser state (feature detect only —
    // no requestPermission side effect here).
    notificationPermissionRefreshed(state) {
      state.permission = detectPermission();
      if (state.permission !== 'granted' && state.enabled) {
        state.enabled = false;
        persist(state);
      }
    },
    // Set after an explicit user-gesture requestPermission() resolves.
    notificationPermissionSet(state, action: PayloadAction<NotificationPermission>) {
      state.permission = action.payload;
      if (action.payload !== 'granted' && state.enabled) {
        state.enabled = false;
        persist(state);
      }
    },
    notificationsEnabledSet(state, action: PayloadAction<boolean>) {
      // Only allow enabling when permission is granted; disabling is always ok.
      state.enabled = action.payload && state.permission === 'granted';
      persist(state);
    },
    notificationCategorySet(state, action: PayloadAction<{ category: NotificationCategory; enabled: boolean }>) {
      state.categories[action.payload.category] = action.payload.enabled;
      persist(state);
    },
    uiSoundsEnabledSet(state, action: PayloadAction<boolean>) {
      state.sounds.enabled = action.payload;
      persist(state);
    },
    voiceCommandSoundEnabledSet(state, action: PayloadAction<boolean>) {
      state.sounds.voiceCommandEnabled = action.payload;
      persist(state);
    },
    uiSoundPreferencesSynced(state, action: PayloadAction<UiSoundPreferences>) {
      state.sounds = action.payload;
    },
    uiSoundChoiceSet(state, action: PayloadAction<{ event: UiSoundEvent; choice: UiSoundChoice }>) {
      state.sounds.choices[action.payload.event] = action.payload.choice;
      persist(state);
    },
  },
});

export const {
  notificationPermissionRefreshed,
  notificationPermissionSet,
  notificationsEnabledSet,
  notificationCategorySet,
  uiSoundsEnabledSet,
  voiceCommandSoundEnabledSet,
  uiSoundChoiceSet,
  uiSoundPreferencesSynced,
} = notificationsSlice.actions;

// Playback consults disk before competing for an incoming cue so a settings
// write in another renderer is already visible even before its storage event.
export function currentUiSoundPreferences(fallback: UiSoundPreferences): UiSoundPreferences {
  try {
    const raw = typeof window === 'undefined' ? null : window.localStorage.getItem(NOTIFICATIONS_STORAGE_KEY);
    if (raw) return loadUiSoundPreferences(JSON.parse(raw)?.sounds);
  } catch { /* settings still work in this renderer if storage is unavailable */ }
  return fallback;
}

// Selector helpers (kept tiny + framework-agnostic for reuse/testing).
export function selectNotificationsState(root: any): NotificationsState {
  return (root?.notifications as NotificationsState) || buildInitialState();
}

export function notificationsActive(state: NotificationsState): boolean {
  return Boolean(state?.enabled) && state?.permission === 'granted';
}

export function categoryEnabled(state: NotificationsState, category: NotificationCategory): boolean {
  return notificationsActive(state) && state.categories[category] !== false;
}

export default notificationsSlice.reducer;
