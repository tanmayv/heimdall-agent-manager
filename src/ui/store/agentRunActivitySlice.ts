import { createSlice, type PayloadAction } from '@reduxjs/toolkit';

// Ephemeral display rows for agent runs (`ham-ctl shell run`), fed only by the
// best-effort user-WS `agent_run_event` frame (contracts.AGENT_RUN_EVENT_FRAME).
// Never persisted, never refetched, never an RTK cache: a lost frame just means a
// row is missing or ends on its own via AGENT_RUN_STALE_MS.
export const AGENT_RUN_ROWS_PER_INSTANCE = 16;
// The bridge caps every run at 30 minutes; a running row older than this lost its exit.
export const AGENT_RUN_STALE_MS = 31 * 60_000;
const SUMMARY_MAX = 512;

export type AgentRunEvent = {
  phase: 'started' | 'exited'; run_id: string; agent_instance_id: string; bridge_id: string;
  status: string; summary: string; summary_truncated: boolean; remote: boolean;
  started_unix_ms: number; finished_unix_ms: number; exit_code: number | null;
};
export type AgentRunRow = {
  run_id: string; agent_instance_id: string; bridge_id: string; summary: string;
  summary_truncated: boolean; remote: boolean; status: string;
  started_at_ms: number; finished_at_ms: number; exit_code: number | null;
};
export type AgentRunActivityState = { byInstance: Record<string, Record<string, AgentRunRow>> };

const RUN_ID = /^run_[0-9a-f]{16}_[0-9a-f]{12}$/;
const STATUSES = ['running', 'exited', 'killed', 'timed_out', 'failed', 'failed_bridge_restart'];
const ms = (v: unknown) => (Number.isSafeInteger(v) && Number(v) >= 0 ? Number(v) : 0);

// parseAgentRunEvent accepts only the shape the Hub publishes; anything else is dropped.
export function parseAgentRunEvent(raw: any): AgentRunEvent | null {
  if (!raw || raw.type !== 'agent_run_event') return null;
  const phase = raw.phase;
  if (phase !== 'started' && phase !== 'exited') return null;
  if (typeof raw.run_id !== 'string' || !RUN_ID.test(raw.run_id)) return null;
  const agent = raw.agent_instance_id;
  if (typeof agent !== 'string' || !agent.startsWith('inst_') || agent.length > 128) return null;
  if (typeof raw.status !== 'string' || !STATUSES.includes(raw.status)) return null;
  if ((phase === 'started') !== (raw.status === 'running')) return null;
  const summary = typeof raw.summary === 'string' ? raw.summary.slice(0, SUMMARY_MAX) : '';
  return {
    phase, run_id: raw.run_id, agent_instance_id: agent,
    bridge_id: typeof raw.bridge_id === 'string' ? raw.bridge_id.slice(0, 64) : '',
    status: raw.status, summary, summary_truncated: raw.summary_truncated === true,
    remote: raw.remote === true, started_unix_ms: ms(raw.started_unix_ms),
    finished_unix_ms: ms(raw.finished_unix_ms),
    exit_code: Number.isSafeInteger(raw.exit_code) ? raw.exit_code : null,
  };
}

// The outcome LiveToolActivity's row understands (success / failure / neutral).
export function agentRunOutcome(row: Pick<AgentRunRow, 'status' | 'exit_code'>): string {
  switch (row.status) {
    case 'exited': return row.exit_code === null ? 'finished' : row.exit_code === 0 ? 'exited' : 'failed';
    case 'killed': return 'killed';
    case 'timed_out': case 'failed': case 'failed_bridge_restart': return 'failed';
    default: return 'interrupted';
  }
}

const initialState: AgentRunActivityState = { byInstance: {} };

const agentRunActivitySlice = createSlice({
  name: 'agentRunActivity',
  initialState,
  reducers: {
    agentRunEventReceived: {
      reducer(state, action: PayloadAction<AgentRunEvent & { received_at_ms: number }>) {
        const ev = action.payload;
        const rows = (state.byInstance[ev.agent_instance_id] ||= {});
        const prior = rows[ev.run_id];
        if (ev.phase === 'started') {
          // A duplicate, or a start that arrives after its own exit, changes nothing.
          if (prior) return;
          rows[ev.run_id] = {
            run_id: ev.run_id, agent_instance_id: ev.agent_instance_id, bridge_id: ev.bridge_id,
            summary: ev.summary, summary_truncated: ev.summary_truncated, remote: ev.remote,
            status: 'running', started_at_ms: ev.started_unix_ms || ev.received_at_ms,
            finished_at_ms: 0, exit_code: null,
          };
        } else {
          // A re-sent exit report repeats the event; the first terminal state wins.
          if (prior && prior.status !== 'running') return;
          const finished = ev.finished_unix_ms || ev.received_at_ms;
          rows[ev.run_id] = {
            run_id: ev.run_id, agent_instance_id: ev.agent_instance_id,
            bridge_id: prior?.bridge_id || ev.bridge_id,
            summary: prior?.summary || ev.summary,
            summary_truncated: prior ? prior.summary_truncated : ev.summary_truncated,
            remote: prior?.remote ?? ev.remote, status: ev.status,
            started_at_ms: prior?.started_at_ms || ev.started_unix_ms || finished,
            finished_at_ms: finished, exit_code: ev.exit_code,
          };
        }
        // Bounded: forget stale running rows, then the oldest beyond the cap.
        for (const [id, row] of Object.entries(rows)) {
          if (row.status === 'running' && ev.received_at_ms - row.started_at_ms > AGENT_RUN_STALE_MS) delete rows[id];
        }
        const ordered = Object.values(rows).sort((a, b) =>
          Math.max(b.started_at_ms, b.finished_at_ms) - Math.max(a.started_at_ms, a.finished_at_ms));
        for (const row of ordered.slice(AGENT_RUN_ROWS_PER_INSTANCE)) delete rows[row.run_id];
      },
      prepare(ev: AgentRunEvent) {
        return { payload: { ...ev, received_at_ms: Date.now() } };
      },
    },
  },
});

export const { agentRunEventReceived } = agentRunActivitySlice.actions;
export default agentRunActivitySlice.reducer;
