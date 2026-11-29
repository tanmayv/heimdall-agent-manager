export const CHANNEL_QUOTE_PREVIEW_LIMIT = 240;

/** Preview of an authenticated original after local decryption. */
export function boundChannelQuotePreview(original: string): string {
  const chars = Array.from(original.trim());
  return chars.length > CHANNEL_QUOTE_PREVIEW_LIMIT
    ? chars.slice(0, CHANNEL_QUOTE_PREVIEW_LIMIT).join('') + '…'
    : chars.join('');
}
