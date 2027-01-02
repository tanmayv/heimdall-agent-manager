import { useLayoutEffect, useState } from 'react';
import { setChainPanelCrowded } from './chainPanelState';

/** The panel (340px and its margin) plus a chat still wide enough to read. */
export const CHAIN_PANEL_ROOM = 352 + 480;

/** A ref for the row that holds the chat and the chain panel: see setChainPanelCrowded. The row mounts only once the chat has loaded. */
export function useChainPanelRoom(isMobile: boolean): (row: HTMLDivElement | null) => void {
  const [row, setRow] = useState<HTMLDivElement | null>(null);
  useLayoutEffect(() => {
    if (isMobile || !row) return undefined;
    let fits = true;
    const measure = () => {
      const width = row.clientWidth;
      // Not laid out (a hidden pane): nothing to decide on.
      if (!width || (width >= CHAIN_PANEL_ROOM) === fits) return;
      fits = !fits;
      setChainPanelCrowded(!fits);
    };
    measure();
    const observer = typeof ResizeObserver === 'undefined' ? null : new ResizeObserver(measure);
    observer?.observe(row);
    return () => { observer?.disconnect(); if (!fits) setChainPanelCrowded(false); };
  }, [isMobile, row]);
  return setRow;
}
