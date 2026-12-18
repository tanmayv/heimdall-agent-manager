import { Badge } from '@ui';

/**
 * Content provenance (sandboxed agents, M1.9). The hub stamps chat messages,
 * task comments and task events written by a sandboxed agent with
 * `origin: "sandbox"`; host and human content carry `""` (or no field).
 */
export const SANDBOX_ORIGIN = 'sandbox';

export const SANDBOX_ORIGIN_TITLE = 'Written from a sandboxed agent';

/** Wire value -> the only origin the UI marks. Anything else reads as host. */
export function normalizeContentOrigin(value: unknown): '' | 'sandbox' {
  return value === SANDBOX_ORIGIN ? SANDBOX_ORIGIN : '';
}

export function isSandboxOrigin(value: unknown): boolean {
  return normalizeContentOrigin(value) === SANDBOX_ORIGIN;
}

/** Small inert pill shown next to the author of sandbox-written content. */
export function SandboxOriginBadge({ debugId }: { debugId: string }) {
  return (
    <Badge tone="neutral" title={SANDBOX_ORIGIN_TITLE} aria-label={SANDBOX_ORIGIN_TITLE} data-debug-id={debugId}
      data-content-origin={SANDBOX_ORIGIN} className="align-middle">
      sandbox
    </Badge>
  );
}

export default SandboxOriginBadge;
