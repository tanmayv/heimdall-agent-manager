import { useSyncExternalStore } from 'react';

/**
 * Whether the chain panel beside the conversation is open. One app-wide
 * preference (desktop: a column beside the transcript; mobile: a bottom sheet),
 * persisted on desktop so the panel comes back the way the user left it.
 * Mobile always starts closed: the sheet covers the conversation.
 */
const STORAGE_KEY = 'heimdall:chainPanel:open';

type Listener = () => void;
const listeners = new Set<Listener>();

function readStored(): boolean {
  try {
    const raw = globalThis.localStorage?.getItem(STORAGE_KEY);
    return raw === null || raw === undefined ? true : raw === '1';
  } catch {
    return true;
  }
}

let desktopOpen = readStored();
let mobileOpen = false;

function emit(): void {
  for (const l of listeners) l();
}

export function isChainPanelOpen(isMobile: boolean): boolean {
  return isMobile ? mobileOpen : desktopOpen;
}

export function setChainPanelOpen(isMobile: boolean, open: boolean): void {
  if (isMobile) {
    if (mobileOpen === open) return;
    mobileOpen = open;
  } else {
    if (desktopOpen === open) return;
    desktopOpen = open;
    try {
      globalThis.localStorage?.setItem(STORAGE_KEY, open ? '1' : '0');
    } catch {
      // Storage can be unavailable (private mode); the in-memory value still works.
    }
  }
  emit();
}

export function toggleChainPanel(isMobile: boolean): void {
  setChainPanelOpen(isMobile, !isChainPanelOpen(isMobile));
}

function subscribe(listener: Listener): () => void {
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
  };
}

export function useChainPanelOpen(isMobile: boolean): boolean {
  return useSyncExternalStore(
    subscribe,
    () => isChainPanelOpen(isMobile),
    () => false,
  );
}
