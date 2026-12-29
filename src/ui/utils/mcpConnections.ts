// Shared wording for AI connection rows (Settings › AI connections and the
// consent page's "your other connections" list).

/** Hosted: the service decrypts; device: an approved device does. */
export function mcpModeLabel(mode: string): string {
  return mode === 'hosted' ? 'Hosted decryption' : 'Device decryption';
}

/** A connection time for display; 0 or missing means it never happened. */
export function mcpConnectionTime(ms: number | undefined, never = 'Never'): string {
  if (!ms || ms <= 0) return never;
  return new Date(ms).toLocaleString(undefined, { dateStyle: 'medium', timeStyle: 'short' });
}

/** Wording for the consent page's opt-in, e.g. "Revoke my other 3 Claude connections after this one works". */
export function mcpSupersedeLabel(count: number, clientName: string): string {
  return `Revoke my other ${count} ${clientName} connection${count === 1 ? '' : 's'} after this one works`;
}
