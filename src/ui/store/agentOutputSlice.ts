import { createSlice, type PayloadAction } from '@reduxjs/toolkit';

// G12: agent output is streamed, not stored. ACP assistant text (and any other
// streamed output the Hub relays as `agent_output` events) lives ONLY in this
// slice: never in an RTK Query cache, the Hub's chat tables or browser storage.
// A reload starts empty, and that is accepted. The chat transcript shows only
// messages (user input and the agent's explicit `chat send` replies); this
// slice feeds the muted "working" blocks under the last message.
//
// Only output after the agent's last sent message matters. ACP agents reply
// with `chat send`, a tool call inside their turn, so a reply always lands
// while its turn is live: the reply drops finished turns, and in the live turn
// it hides what streamed before it (text segments and the thoughts so far).
// Plans are current state and stay. Late segments of a dropped turn (a retried
// or reordered bridge POST) are ignored.

export const AGENT_OUTPUT_TURNS_PER_CONVERSATION = 12;
export const AGENT_OUTPUT_SEGMENTS_PER_TURN = 64;
export const AGENT_OUTPUT_DROPPED_TURNS_PER_CONVERSATION = 32;
export const AGENT_OUTPUT_REPLIES_PER_CONVERSATION = 64;

export type AgentOutputSegment = {
  messageId: string;
  // 'text' (assistant text) today; the field leaves room for thoughts/plans.
  kind: string;
  // Position within the turn: the bridge suffixes later segments `:s<N>`.
  index: number;
  revision: number;
  status: 'pending' | 'complete' | 'failed';
  stopReason: string;
  // Sealed for the owner vault; decrypted only while rendering.
  body: string;
  // Revision current when the agent last replied during this turn (0: none).
  // Text segments seen before a reply stay hidden; a thought shows only once
  // it changes, and then without `replyBody`, the part streamed before.
  replyRevision: number;
  replyBody: string;
};

export type AgentOutputTurn = {
  turnKey: string;
  agentInstanceId: string;
  startedAt: number;
  finished: boolean;
  failed: boolean;
  segments: AgentOutputSegment[];
};

export type AgentOutputState = {
  byConversation: Record<string, AgentOutputTurn[]>;
  // Turn keys a reply dropped, newest last, so late segments cannot return them.
  droppedByConversation: Record<string, string[]>;
  // Agent replies already applied, newest last: each clears once, whether its
  // event or the refetched page (a reply missed while disconnected) comes first.
  repliesByConversation: Record<string, string[]>;
};

const initialState: AgentOutputState = { byConversation: {}, droppedByConversation: {}, repliesByConversation: {} };

export type AgentOutputSegmentPayload = {
  conversationId: string;
  agentInstanceId: string;
  turnId: string;
  messageId: string;
  kind?: string;
  revision: number;
  status: string;
  stopReason?: string;
  body: string;
  receivedAt?: number;
};

const SEGMENT_SUFFIX = /:s(\d+)$/;

export function agentOutputTurnKey(turnId: string): string {
  return String(turnId || '').replace(SEGMENT_SUFFIX, '');
}

function segmentIndex(turnId: string): number {
  const match = SEGMENT_SUFFIX.exec(String(turnId || ''));
  return match ? Number(match[1]) : 0;
}

function normalizeStatus(status: string): AgentOutputSegment['status'] {
  return status === 'complete' || status === 'failed' ? status : 'pending';
}

// A turn ends with a failed segment, or with a complete segment that carries
// the prompt's stop reason. A complete segment without one only closed at a
// tool boundary inside the turn. A newer turn also ends every earlier one.
function segmentEndsTurn(segment: AgentOutputSegment): boolean {
  return segment.status === 'failed' || (segment.status === 'complete' && segment.stopReason !== '');
}

// Whether a segment has output to show after the agent's last reply.
export function agentOutputSegmentVisible(segment: AgentOutputSegment): boolean {
  if (!segment.body) return false;
  if (segment.kind === 'plan') return true;
  if (segment.kind === 'thought') return segment.revision > segment.replyRevision;
  return segment.replyRevision === 0;
}

export function agentOutputTurnVisible(turn: AgentOutputTurn): boolean {
  return turn.segments.some(agentOutputSegmentVisible);
}

// Records a reply; false when it was already applied.
function noteReply(state: AgentOutputState, conversationId: string, messageId: string): boolean {
  const all = state.repliesByConversation || (state.repliesByConversation = {});
  const seen = all[conversationId] || [];
  if (seen.includes(messageId)) return false;
  all[conversationId] = [...seen, messageId].slice(-AGENT_OUTPUT_REPLIES_PER_CONVERSATION);
  return true;
}

// Drops finished turns and hides what the live turn streamed so far.
function clearBeforeReply(state: AgentOutputState, conversationId: string) {
  const turns = state.byConversation[conversationId];
  if (!turns) return;
  const dropped = turns.filter((turn) => turn.finished).map((turn) => turn.turnKey);
  if (dropped.length) {
    const byConversation = state.droppedByConversation || (state.droppedByConversation = {});
    const remembered = [...(byConversation[conversationId] || []), ...dropped];
    byConversation[conversationId] = remembered.slice(-AGENT_OUTPUT_DROPPED_TURNS_PER_CONVERSATION);
  }
  const live = turns.filter((turn) => !turn.finished);
  for (const turn of live) {
    for (const segment of turn.segments) {
      if (segment.kind === 'plan') continue;
      segment.replyRevision = segment.revision;
      segment.replyBody = segment.kind === 'thought' ? segment.body : '';
    }
  }
  if (live.length) state.byConversation[conversationId] = live;
  else delete state.byConversation[conversationId];
}

const agentOutputSlice = createSlice({
  name: 'agentOutput',
  initialState,
  reducers: {
    agentOutputSegmentReceived(state, action: PayloadAction<AgentOutputSegmentPayload>) {
      const p = action.payload;
      const conversationId = String(p?.conversationId || '');
      const messageId = String(p?.messageId || '');
      const turnKey = agentOutputTurnKey(p?.turnId);
      const revision = Number(p?.revision) || 0;
      if (!conversationId || !messageId || !turnKey || revision < 1) return;
      if (state.droppedByConversation?.[conversationId]?.includes(turnKey)) return;
      const turns = state.byConversation[conversationId] || (state.byConversation[conversationId] = []);
      let turn = turns.find((entry) => entry.turnKey === turnKey);
      const status = normalizeStatus(String(p.status || ''));
      const stopReason = String(p.stopReason || '');
      if (!turn) {
        // A newer turn ends the earlier ones, but a turn first seen already
        // finished is a late delivery (the outbox can reorder), not a start.
        const first = { status, stopReason } as AgentOutputSegment;
        if (!segmentEndsTurn(first)) for (const older of turns) older.finished = true;
        turn = { turnKey, agentInstanceId: String(p.agentInstanceId || ''), startedAt: Number(p.receivedAt) || Date.now(), finished: false, failed: false, segments: [] };
        turns.push(turn);
        if (turns.length > AGENT_OUTPUT_TURNS_PER_CONVERSATION) turns.splice(0, turns.length - AGENT_OUTPUT_TURNS_PER_CONVERSATION);
      }
      const next: AgentOutputSegment = {
        messageId,
        kind: String(p.kind || 'text'),
        index: segmentIndex(p.turnId),
        revision,
        status,
        stopReason,
        body: String(p.body || ''),
        replyRevision: 0,
        replyBody: '',
      };
      const at = turn.segments.findIndex((segment) => segment.messageId === messageId);
      if (at >= 0) {
        const current = turn.segments[at];
        // Snapshots replace the whole body. Older revisions and a terminal
        // segment reopening as pending are stale retries.
        if (revision <= current.revision || (current.status !== 'pending' && next.status === 'pending')) return;
        next.replyRevision = current.replyRevision;
        next.replyBody = current.replyBody;
        turn.segments[at] = next;
      } else {
        turn.segments.push(next);
        turn.segments.sort((a, b) => a.index - b.index);
        if (turn.segments.length > AGENT_OUTPUT_SEGMENTS_PER_TURN) turn.segments.splice(0, turn.segments.length - AGENT_OUTPUT_SEGMENTS_PER_TURN);
      }
      if (segmentEndsTurn(next)) {
        turn.finished = true;
        turn.failed = next.status === 'failed';
      }
    },
    // The agent sent a message: earlier finished turns no longer matter, and
    // the live turn's output so far is hidden.
    agentReplyReceived(state, action: PayloadAction<{ conversationId: string; messageId?: string }>) {
      const conversationId = String(action.payload?.conversationId || '');
      if (action.payload?.messageId && !noteReply(state, conversationId, action.payload.messageId)) return;
      clearBeforeReply(state, conversationId);
    },
    // The newest page was (re)fetched. Its newest reply clears when it is new
    // here; a conversation's first page is only the baseline.
    agentRepliesLoaded(state, action: PayloadAction<{ conversationId: string; newestReplyId: string }>) {
      const conversationId = String(action.payload?.conversationId || '');
      const messageId = String(action.payload?.newestReplyId || '');
      if (!conversationId || !messageId) return;
      const baseline = !state.repliesByConversation?.[conversationId];
      if (noteReply(state, conversationId, messageId) && !baseline) clearBeforeReply(state, conversationId);
    },
    agentOutputCleared(state, action: PayloadAction<{ conversationId?: string } | undefined>) {
      const conversationId = String(action.payload?.conversationId || '');
      if (conversationId) {
        delete state.byConversation[conversationId];
        if (state.droppedByConversation) delete state.droppedByConversation[conversationId];
        if (state.repliesByConversation) delete state.repliesByConversation[conversationId];
      } else {
        state.byConversation = {};
        state.droppedByConversation = {};
        state.repliesByConversation = {};
      }
    },
  },
});

// The newest message the agent sent the user on a page, as the Hub lists it:
// newest first. System and configuration rows are not replies.
export function newestAgentReplyId(rows: readonly any[]): string {
  for (const row of rows) {
    if (String(row?.direction || '') !== 'agent_to_user') continue;
    const type = String(row?.message_type || row?.messageType || 'text');
    if (type === 'system' || type === 'configuration_change') continue;
    const id = String(row?.message_id || row?.messageId || row?.id || '');
    if (id) return id;
  }
  return '';
}

export const { agentOutputSegmentReceived, agentReplyReceived, agentRepliesLoaded, agentOutputCleared } = agentOutputSlice.actions;
export default agentOutputSlice.reducer;

const NO_TURNS: AgentOutputTurn[] = [];
export function selectAgentOutputTurns(state: any, conversationId: string | null | undefined): AgentOutputTurn[] {
  if (!conversationId) return NO_TURNS;
  return (state?.agentOutput as AgentOutputState | undefined)?.byConversation?.[conversationId] ?? NO_TURNS;
}

// A turn is streaming: the activity tail shows "Responding…".
export function hasLiveAgentOutput(turns: readonly AgentOutputTurn[]): boolean {
  return turns.some((turn) => !turn.finished);
}

// Maps a raw Hub `agent_output` / `assistant_segment` event to the payload.
export function agentOutputPayloadFromEvent(raw: any, receivedAt = Date.now()): AgentOutputSegmentPayload | null {
  if (raw?.type !== 'agent_output' || raw?.event !== 'assistant_segment') return null;
  const conversationId = String(raw.conversation_id || '');
  const messageId = String(raw.message_id || '');
  const turnId = String(raw.turn_id || '');
  if (!conversationId || !messageId || !turnId) return null;
  return {
    conversationId,
    agentInstanceId: String(raw.agent_instance_id || ''),
    turnId,
    messageId,
    kind: String(raw.kind || 'text'),
    revision: Number(raw.revision) || 0,
    status: String(raw.message_status || ''),
    stopReason: String(raw.stop_reason || ''),
    body: String(raw.body || ''),
    receivedAt,
  };
}
