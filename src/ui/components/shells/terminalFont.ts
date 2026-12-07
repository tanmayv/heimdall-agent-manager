// Font for every xterm pane. The bundled Nerd Font (src/ui/terminalFonts.css) comes first so
// icon glyphs render without a locally installed Nerd Font; the rest is the old system stack.
export const TERMINAL_FONT_FACE = 'JetBrainsMono Nerd Font Mono';

export const TERMINAL_FONT_FAMILY =
  `"${TERMINAL_FONT_FACE}", "JetBrains Mono", ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, "Liberation Mono", "Courier New", monospace`;

type FontSetLike = Pick<FontFaceSet, 'load' | 'ready'>;

/**
 * Calls `onReady` once the terminal faces have loaded (or failed to), after `document.fonts.ready`.
 * Returns a cancel function: call it on unmount so a late font load never touches a disposed
 * terminal. A face is only fetched when text uses it, so this asks for Regular and Bold explicitly
 * rather than waiting on `ready` alone, which can resolve before xterm has requested anything.
 */
export function whenTerminalFontsReady(
  onReady: () => void,
  fonts: FontSetLike | undefined = typeof document !== 'undefined' ? document.fonts : undefined,
): () => void {
  if (!fonts) return () => {};
  let cancelled = false;
  const finish = () => {
    if (!cancelled) onReady();
  };
  const face = `"${TERMINAL_FONT_FACE}"`;
  Promise.allSettled([fonts.load(`12px ${face}`), fonts.load(`bold 12px ${face}`)])
    .then(() => fonts.ready)
    .then(finish, finish);
  return () => {
    cancelled = true;
  };
}

/**
 * Makes xterm measure its cell size again. xterm re-measures only when `fontFamily` or
 * `fontSize` changes value, so the family is set to a placeholder and straight back.
 */
export function remeasureTerminalFont(term: { options: { fontFamily?: string } }): void {
  term.options.fontFamily = 'monospace';
  term.options.fontFamily = TERMINAL_FONT_FAMILY;
}
