import { useSyncExternalStore } from 'react';

/**
 * Whether the chain panel beside the conversation is open (desktop: a column
 * beside the transcript; mobile: a bottom sheet). On desktop every conversation
 * opens with it showing; closing it holds until the user moves to another
 * conversation (and across a reload of the same one). Mobile always starts
 * closed: the sheet covers the conversation.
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
// Too little room beside the chat (useChainPanelRoom): the panel steps aside and comes
// back with the room, without changing the choice above. Asking for it shows it anyway.
let desktopCrowded = false;

function emit(): void {
  for (const l of listeners) l();
}

export function isChainPanelOpen(isMobile: boolean): boolean {
  return isMobile ? mobileOpen : desktopOpen && !desktopCrowded;
}

export function setChainPanelOpen(isMobile: boolean, open: boolean): void {
  if (isMobile) {
    if (mobileOpen === open) return;
    mobileOpen = open;
  } else {
    if (isChainPanelOpen(false) === open) return;
    if (open) desktopCrowded = false;
    chooseDesktopOpen(open);
  }
  emit();
}

function chooseDesktopOpen(open: boolean): void {
  desktopOpen = open;
  try {
    globalThis.localStorage?.setItem(STORAGE_KEY, open ? '1' : '0');
  } catch {
    // Storage can be unavailable (private mode); the in-memory value still works.
  }
}

export function setChainPanelCrowded(crowded: boolean): void {
  if (desktopCrowded === crowded) return;
  desktopCrowded = crowded;
  emit();
}

const CHAIN_KEY = 'heimdall:chainPanel:chain';
let lastChain: string | null = (() => {
  try { return globalThis.localStorage?.getItem(CHAIN_KEY) ?? null; } catch { return null; }
})();

/** Desktop: a conversation the user arrives at opens with the panel showing; a reload of the same one keeps the user's choice. */
export function showChainPanelForChain(chainId: string): void {
  if (!chainId || chainId === lastChain) return;
  lastChain = chainId;
  try { globalThis.localStorage?.setItem(CHAIN_KEY, chainId); } catch { /* in memory only */ }
  if (desktopOpen) return;
  chooseDesktopOpen(true);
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
