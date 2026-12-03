import { ARRIVAL_WINDOW_MS, uiSoundPlayer, uiSoundUnlocked } from './playback.ts';
import { currentUiSoundPreferences } from '../../store/notificationsSlice.ts';
import type { UiSoundEvent, UiSoundPreferences } from './preferences.ts';

type Arrival = { event: Exclude<UiSoundEvent, 'sent'>; id: string };
type RecentArrivals = { ids: string[]; last?: number };
const SHARED_SEEN_LIMIT = 256;

function coordinateTabs(userId: string) {
  const scope = `heimdall:ui-sounds:${userId}`;
  const locks = navigator.locks;
  const channel = new BroadcastChannel(scope);
  const speechLock = scope + ':speech';
  const receipts = scope + ':recent';
  let speaking: { ready: Promise<void>; release: () => void } | undefined;
  let disposed = false;

  channel.onmessage = (event) => {
    if (event.data === 'speech-start') uiSoundPlayer.stopArrival();
  };

  function setSpeaking(active: boolean): Promise<void> {
    if (!active) {
      speaking?.release();
      speaking = undefined;
      return Promise.resolve();
    }
    if (speaking) return speaking.ready;
    let acquired!: () => void;
    let release!: () => void;
    const ready = new Promise<void>(resolve => { acquired = resolve; });
    const ended = new Promise<void>(resolve => { release = resolve; });
    speaking = { ready, release };
    // Any number of speaking renderers hold the shared lock. An arrival
    // must be able to take it exclusively, without waiting for speech to end.
    void locks.request(speechLock, { mode: 'shared' }, () => {
      acquired();
      return ended;
    }).catch(() => acquired());
    channel.postMessage('speech-start');
    return ready;
  }

  async function arrive(arrival: Arrival, prefs: UiSoundPreferences): Promise<boolean> {
    // Only a renderer that could play should compete for the shared receipt.
    if (disposed || !uiSoundUnlocked()) return false;
    return await locks.request(receipts, async () => {
      if (disposed) return false;
      // The receipt lock makes this read/modify/write indivisible across the
      // tabs that all received the same relayed frame. No message text is kept.
      const storage = window.localStorage;
      const raw = storage.getItem(receipts);
      let recent: RecentArrivals = { ids: [] };
      if (raw) {
        try {
          const saved = JSON.parse(raw);
          if (Array.isArray(saved?.ids)) recent = saved;
        } catch { /* replace invalid local state */ }
      }
      if (recent.ids.includes(arrival.id)) return false;
      recent.ids = [...recent.ids.slice(1 - SHARED_SEEN_LIMIT), arrival.id];
      return await locks.request(speechLock, { ifAvailable: true }, (lock) => {
        if (disposed) return false;
        const latest = currentUiSoundPreferences(prefs);
        const enabled = latest.enabled && latest.choices[arrival.event] !== 'none';
        const now = Date.now();
        const elapsed = now - (recent.last ?? -Infinity);
        const play = lock && enabled && (!Number.isFinite(elapsed) || elapsed < 0 || elapsed >= ARRIVAL_WINDOW_MS);
        if (play) recent.last = now;
        // Record quiet arrivals too: a delayed relay can't play a suppressed
        // arrival after the burst or spoken reply ends.
        storage.setItem(receipts, JSON.stringify(recent));
        if (play) uiSoundPlayer.cue(arrival, latest);
        return Boolean(play);
      });
    }).catch(() => false);
  }

  return {
    arrive,
    setSpeaking,
    dispose() {
      if (disposed) return;
      disposed = true;
      void setSpeaking(false);
      channel.close();
    },
  };
}

let tabs: ReturnType<typeof coordinateTabs> | undefined;

// The call provider owns the same authenticated lifetime as the user socket.
export function bindUiSoundTabs(userId: string) {
  let bound: typeof tabs;
  try {
    if (userId && typeof navigator !== 'undefined' && navigator.locks && typeof BroadcastChannel === 'function') {
      bound = coordinateTabs(userId);
    }
  } catch { /* browser audio and coordination are best effort */ }
  tabs?.dispose();
  tabs = bound;
  return () => {
    bound?.dispose();
    if (tabs !== bound) return;
    tabs = undefined;
    uiSoundPlayer.setCallSpeaking(false);
    uiSoundPlayer.stopArrival();
  };
}

export function clearUiSoundTabs() {
  tabs?.dispose();
  tabs = undefined;
}

export function playUiSoundArrival(arrival: Arrival, prefs: UiSoundPreferences): Promise<boolean> {
  if (tabs) return tabs.arrive(arrival, prefs);
  // Older renderers without coordination should not sound in background tabs.
  if (typeof document !== 'undefined' && document.hasFocus() && uiSoundUnlocked()) {
    uiSoundPlayer.cue(arrival, prefs);
    return Promise.resolve(true);
  }
  return Promise.resolve(false);
}

export function setUiSoundCallSpeaking(speaking: boolean): Promise<void> {
  uiSoundPlayer.setCallSpeaking(speaking);
  return tabs?.setSpeaking(speaking) ?? Promise.resolve();
}
