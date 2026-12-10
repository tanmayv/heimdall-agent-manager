/**
 * Pre-mount output buffer for the agent pane (REQ-MEM-UI-1).
 *
 * The pane's PTY stream can start before xterm mounts (a collapsed pane that is starting).
 * Chunks that arrive in that window are held here and replayed once when the terminal is
 * created; after that, chunks go straight to xterm, which owns the scrollback. Holding every
 * chunk for the life of the pane (the old behaviour) grew the tab's heap without bound on a
 * busy agent.
 *
 * The window before mount is bounded too: past the cap the OLDEST chunks are dropped, the same
 * policy as the shell pane's 1 MB pre-size buffer. `hasOutput` survives the drain, so the
 * empty-state checks ("Starting agent…") still know output has arrived.
 */

export const AGENT_PANE_PREMOUNT_BUFFER_MAX_BYTES = 1024 * 1024;

export type AgentPaneChunk = Uint8Array | string;

export interface AgentPaneOutputBuffer {
  chunks: AgentPaneChunk[];
  bytes: number;
  /** Non-empty output has been received since the last reset, whether or not it is still held. */
  hasOutput: boolean;
}

export function createAgentPaneOutputBuffer(): AgentPaneOutputBuffer {
  return { chunks: [], bytes: 0, hasOutput: false };
}

/** Forget everything, including `hasOutput` (target switch, restart). */
export function resetAgentPaneOutputBuffer(buffer: AgentPaneOutputBuffer): void {
  buffer.chunks = [];
  buffer.bytes = 0;
  buffer.hasOutput = false;
}

/** Hold one chunk for replay, dropping the oldest chunks past `maxBytes`. */
export function holdAgentPaneOutput(
  buffer: AgentPaneOutputBuffer,
  chunk: AgentPaneChunk,
  maxBytes: number = AGENT_PANE_PREMOUNT_BUFFER_MAX_BYTES,
): void {
  if (chunk.length === 0) return;
  buffer.hasOutput = true;
  buffer.chunks.push(chunk);
  buffer.bytes += chunk.length;
  while (buffer.bytes > maxBytes && buffer.chunks.length > 1) {
    const dropped = buffer.chunks.shift()!;
    buffer.bytes -= dropped.length;
  }
  if (buffer.bytes > maxBytes) {
    // A single chunk larger than the cap: keep its tail.
    const only = buffer.chunks[0];
    buffer.chunks[0] = only.slice(only.length - maxBytes);
    buffer.bytes = maxBytes;
  }
}

/** Hand the held chunks to the caller for replay and stop holding them. */
export function drainAgentPaneOutput(buffer: AgentPaneOutputBuffer): AgentPaneChunk[] {
  const chunks = buffer.chunks;
  buffer.chunks = [];
  buffer.bytes = 0;
  return chunks;
}
