import { useLayoutEffect, useState } from 'react';

/**
 * Width of an element in CSS px (0 until it mounts). Ticket views size
 * themselves by their pane, not the window: an aux pane can be narrow on a
 * wide screen. Pass the element from a callback ref.
 */
export function useElementWidth(el: HTMLElement | null): number {
  const [width, setWidth] = useState(0);
  useLayoutEffect(() => {
    if (!el || typeof ResizeObserver === 'undefined') return;
    setWidth(el.getBoundingClientRect().width);
    const ro = new ResizeObserver((entries) => setWidth(entries[0]?.contentRect.width || 0));
    ro.observe(el);
    return () => ro.disconnect();
  }, [el]);
  return width;
}
