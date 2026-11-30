export function isCardExpired(c: { ttl_at?: string } | null | undefined): boolean {
  if (!c?.ttl_at || typeof c.ttl_at !== 'string' || !c.ttl_at.trim()) {
    return false;
  }
  const time = new Date(c.ttl_at).getTime();
  if (Number.isNaN(time)) {
    return false;
  }
  return time <= Date.now();
}
