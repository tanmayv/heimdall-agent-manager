/**
 * The UI's one runtime-transport vocabulary (G9), mirroring
 * src/contracts/runtime_transport.odin. Components never compare transport
 * names: they parse with `runtimeTransportOr`/`isRuntimeTransport` and decide
 * on `runtimeTransportTraits`. scripts/check-provider-branches.sh allows the
 * literal names only here.
 */
export type RuntimeTransport = 'pty' | 'acp';

export interface RuntimeTransportTraits {
  /** Display name. */
  label: string;
  /**
   * The runtime speaks a structured protocol (ACP or an app-server driver): the
   * structured chat pane, approvals inline in the conversation.
   */
  structuredChat: boolean;
  /**
   * The runtime is an installed/detected ACP runtime, so selecting or launching
   * it is gated on the Hub's acp_availability verdict.
   */
  acpRuntime: boolean;
}

const TRAITS: Record<RuntimeTransport, RuntimeTransportTraits> = {
  pty: { label: 'PTY', structuredChat: false, acpRuntime: false },
  acp: { label: 'ACP', structuredChat: true, acpRuntime: true },
};
/** An unknown transport supports nothing (as runtime_transport_capabilities). */
const NO_TRAITS: RuntimeTransportTraits = { label: '', structuredChat: false, acpRuntime: false };

export const RUNTIME_TRANSPORTS = Object.keys(TRAITS) as RuntimeTransport[];

export function isRuntimeTransport(value: unknown): value is RuntimeTransport {
  return typeof value === 'string' && Object.prototype.hasOwnProperty.call(TRAITS, value);
}

/** A known transport, else `fallback` (absent legacy values are PTY). */
export function runtimeTransportOr(value: unknown, fallback: RuntimeTransport = 'pty'): RuntimeTransport {
  return isRuntimeTransport(value) ? value : fallback;
}

export function runtimeTransportTraits(transport: unknown): RuntimeTransportTraits {
  return isRuntimeTransport(transport) ? TRAITS[transport] : NO_TRAITS;
}

export function runtimeTransportLabel(transport: unknown): string {
  return runtimeTransportTraits(transport).label;
}

/** Wire names of the ACP runtime protocols (contracts ACP_PROTOCOL_NAMES). */
export type AcpProtocol = 'acp' | 'codex_app_server';
export function isAcpProtocol(value: unknown): value is AcpProtocol {
  return value === 'acp' || value === 'codex_app_server';
}

/**
 * The runtime selector's option text: the transport label, naming an
 * app-server protocol (descriptor data from the Hub) when the ACP runtime uses one.
 */
export function runtimeTransportOptionLabel(transport: RuntimeTransport, protocol: AcpProtocol | null | undefined): string {
  const label = runtimeTransportLabel(transport);
  return runtimeTransportTraits(transport).acpRuntime && protocol === 'codex_app_server' ? `${label} (Codex app-server)` : label;
}
