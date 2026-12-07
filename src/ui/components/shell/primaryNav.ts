/** Primary sidebar entries shown before the "Show more" toggle. */
export const PRIMARY_NAV_VISIBLE_COUNT = 4;
export const PRIMARY_NAV_EXPANDED_KEY = 'heimdall:shell:primary-nav-expanded';

/**
 * Splits the primary nav so a long list does not push the Bot and Task Chains
 * sections down. Collapsed, it keeps the first `limit` entries plus the active
 * one (so the current page is never hidden); `hiddenCount` sizes the toggle.
 */
export function splitPrimaryNav<T>(items: T[], expanded: boolean, isActive: (item: T) => boolean, limit = PRIMARY_NAV_VISIBLE_COUNT): { visible: T[]; hiddenCount: number } {
  if (items.length <= limit) return { visible: items, hiddenCount: 0 };
  const rest = items.slice(limit);
  if (expanded) return { visible: items, hiddenCount: rest.length };
  const activeRest = rest.filter(isActive);
  return { visible: [...items.slice(0, limit), ...activeRest], hiddenCount: rest.length - activeRest.length };
}
