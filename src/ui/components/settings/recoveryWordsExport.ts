// Copy / Download / Print for the 12 recovery words (FTF W05, user decision 2026-12-16).
// The app never stores the words: each action hands them straight to the clipboard,
// a file the user saves, or the print dialog, and keeps no copy. Print uses a hidden
// iframe in this document (no popup), so it works in the desktop app, where new
// windows are routed elsewhere, and prints only the words, never the app UI.

export const RECOVERY_WORDS_FILENAME = 'ninjy-recovery-key.txt';

/** The plain-text form shared by Copy and Download: a short header and the numbered words. */
export function recoveryWordsText(words: readonly string[], now: Date = new Date()): string {
  return [
    'Ninjy recovery key',
    `Created ${now.toISOString().slice(0, 10)}`,
    'Anyone with these 12 words can restore your vault. Keep this offline and private.',
    '',
    ...words.map((word, i) => `${String(i + 1).padStart(2, ' ')}. ${word}`),
    '',
  ].join('\n');
}

const escapeHtml = (value: string) => value.replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]!));

/** A self-contained print page: the words only, black on white. */
export function recoveryWordsPrintHtml(words: readonly string[], now: Date = new Date()): string {
  const items = words.map((word) => `<li>${escapeHtml(word)}</li>`).join('');
  return `<!doctype html><html><head><meta charset="utf-8"><title>Ninjy recovery key</title><style>
body{font:14px/1.5 -apple-system,BlinkMacSystemFont,'Segoe UI',sans-serif;color:#000;background:#fff;margin:40px}
h1{font-size:20px;margin:0 0 4px}p{margin:0 0 16px;color:#333}
ol{columns:3;column-gap:32px;font:16px/2 ui-monospace,Menlo,monospace;padding-left:28px;margin:0}
</style></head><body><h1>Ninjy recovery key</h1><p>Created ${now.toISOString().slice(0, 10)}. Anyone with these 12 words can restore your vault. Keep this page somewhere safe and offline.</p><ol>${items}</ol></body></html>`;
}

export async function copyRecoveryWords(words: readonly string[], clipboard: Pick<Clipboard, 'writeText'> | undefined = (typeof window !== 'undefined' ? window.navigator : globalThis.navigator)?.clipboard): Promise<void> {
  if (!clipboard) throw new Error('Copying is not available here. Write the words down instead.');
  await clipboard.writeText(recoveryWordsText(words));
}

export function downloadRecoveryWords(words: readonly string[], doc: Document = document): void {
  const view = doc.defaultView as (Window & typeof globalThis) | null;
  const blob = new (view?.Blob ?? Blob)([recoveryWordsText(words)], { type: 'text/plain;charset=utf-8' });
  const url = (view?.URL ?? URL).createObjectURL(blob);
  const link = doc.createElement('a');
  link.href = url;
  link.download = RECOVERY_WORDS_FILENAME;
  link.style.display = 'none';
  doc.body.appendChild(link);
  try { link.click(); } finally {
    link.remove();
    // Give the download a moment to start before the URL goes away.
    (view ?? globalThis).setTimeout(() => (view?.URL ?? URL).revokeObjectURL(url), 1000);
  }
}

/** Prints the words from a hidden iframe, then removes it (and the words) from the page. */
export function printRecoveryWords(words: readonly string[], doc: Document = document, print: (target: Window) => void = (target) => target.print()): HTMLIFrameElement {
  const frame = doc.createElement('iframe');
  frame.setAttribute('aria-hidden', 'true');
  frame.setAttribute('data-debug-id', 'settings-recovery-key-print-frame');
  frame.style.cssText = 'position:fixed;right:0;bottom:0;width:0;height:0;border:0;visibility:hidden';
  doc.body.appendChild(frame);
  const target = frame.contentWindow;
  const cleanup = () => frame.remove();
  if (!target) { cleanup(); throw new Error('Printing is not available here. Write the words down instead.'); }
  target.document.open();
  target.document.write(recoveryWordsPrintHtml(words));
  target.document.close();
  target.addEventListener('afterprint', cleanup, { once: true });
  // Some engines never fire afterprint; never leave the words in the page for long.
  (doc.defaultView ?? globalThis).setTimeout(cleanup, 60_000);
  target.focus();
  print(target);
  return frame;
}
