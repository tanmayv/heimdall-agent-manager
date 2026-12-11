import { createContext, useContext } from 'react';
import type { AuxContent } from '../store/auxTabId';

/**
 * Opens content in the side panel (aux dock) of the surface the markdown is
 * rendered in: a conversation (a coordinator's chat opens its task chain's
 * panel) or a tab of the panel itself. Absent outside those surfaces, where
 * links fall back to this tab (see markdownLinks.ts).
 */
export type MarkdownAuxOpener = (content: AuxContent, title?: string) => void;

export const MarkdownAuxContext = createContext<MarkdownAuxOpener | null>(null);

export function useMarkdownAuxOpener(): MarkdownAuxOpener | null {
  return useContext(MarkdownAuxContext);
}
