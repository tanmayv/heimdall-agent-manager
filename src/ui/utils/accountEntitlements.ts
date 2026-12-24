/** Hub-resolved parameters. Feature consumers must not branch on plan IDs. */
export interface UserEntitlements {
  max_bridges: number;
  terminal_streaming_enabled: boolean;
  terminal_input_enabled: boolean;
  max_concurrent_streams: number;
  shells_enabled: boolean;
  /** WhatsApp bot access; invite-only (admin override), never part of a plan by default. */
  whatsapp_enabled: boolean;
  /** The cloud (remote) bridge: the Hobbyist plan, not free. Absent on older hubs. */
  cloud_bridge_enabled?: boolean;
  /** MCP connections (Claude, ChatGPT, other clients): the Hobbyist plan, not free. Absent on older hubs. */
  mcp_enabled?: boolean;
}

export const PERMISSIVE_ENTITLEMENTS: UserEntitlements = Object.freeze({
  max_bridges: -1,
  terminal_streaming_enabled: true,
  terminal_input_enabled: true,
  max_concurrent_streams: -1,
  shells_enabled: true,
  whatsapp_enabled: true,
  cloud_bridge_enabled: true,
  mcp_enabled: true,
});

export function atPlanLimit(allowed: number, current: number): boolean {
  return allowed >= 0 && current >= allowed;
}

export function describeEntitlements(params: UserEntitlements): string {
  const bridges = params.max_bridges < 0 ? 'Unlimited bridges' : `${params.max_bridges} ${params.max_bridges === 1 ? 'bridge' : 'bridges'}`;
  const streams = params.max_concurrent_streams < 0 ? 'Unlimited streams' : `${params.max_concurrent_streams} streams`;
  return `${bridges} · Terminal streaming ${params.terminal_streaming_enabled ? 'included' : 'not included'} · ${params.terminal_input_enabled ? 'Interactive input' : 'View-only'} · ${streams} · Shells ${params.shells_enabled ? 'included' : 'not included'}`;
}

/** One "used of allowed" row from GET /account/billing (`usage`); allowed -1 = unlimited. */
export interface UsageRow {
  resource: string;
  label: string;
  used: number;
  allowed: number;
  unit: string;
}

export interface UsageView {
  text: string;
  /** 0-100, or null when unlimited. */
  percent: number | null;
  /** At or above 80% of the quota. */
  warn: boolean;
}

/** Binary sizes with decimal-style labels, as the design shows them: 734003200 -> "700 MB". */
export function formatStorageBytes(bytes: number): string {
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  let value = Math.max(0, bytes);
  let unit = 0;
  while (value >= 1024 && unit < units.length - 1) { value /= 1024; unit += 1; }
  const rounded = unit === 0 || value >= 100 ? Math.round(value) : Math.round(value * 10) / 10;
  return `${rounded} ${units[unit]}`;
}

export function describeUsage(row: UsageRow): UsageView {
  const format = (n: number) => row.unit === 'byte' ? formatStorageBytes(n) : String(n);
  if (row.allowed < 0) return { text: `${format(row.used)} used · no limit`, percent: null, warn: false };
  const ratio = row.allowed === 0 ? (row.used > 0 ? 1 : 0) : row.used / row.allowed;
  return { text: `${format(row.used)} of ${format(row.allowed)}`, percent: Math.min(100, Math.round(ratio * 100)), warn: ratio >= 0.8 };
}
