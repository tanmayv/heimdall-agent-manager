// Sidebar chain rows show live facts (unread, agents, progress). Their list
// and paging are owned outside RTK Query, so activity reaches them here: the
// user WS notes which chain changed ('*' when it cannot tell), and the sidebar
// refreshes the indicators of its visible rows, throttled.
const listeners = new Set<(chainIds: ReadonlySet<string>) => void>();
let pending = new Set<string>();
let scheduled = false;

export const ANY_CHAIN = '*';

export function subscribeChainActivity(listener: (chainIds: ReadonlySet<string>) => void): () => void {
  listeners.add(listener);
  return () => { listeners.delete(listener); };
}

/** Note that a chain's row facts may have changed. Delivered once per tick. */
export function noteChainActivity(chainId: string): void {
  if (!listeners.size) return;
  pending.add(chainId || ANY_CHAIN);
  if (scheduled) return;
  scheduled = true;
  queueMicrotask(() => {
    scheduled = false;
    const batch = pending;
    pending = new Set();
    listeners.forEach(listener => listener(batch));
  });
}
