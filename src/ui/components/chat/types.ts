import { containsVaultArmored, isVaultArmored } from '../../utils/vaultContent.ts';
import type { AcpDelivery } from './acpDelivery.ts';

export type ChannelQuote = { status: 'available' | 'unavailable'; message_id?: string; sealed_body?: string };

export type ChatMessage = {
  key: string;
  messageId: string;
  body: string;
  isUser: boolean;
  createdUnixMs: number;
  deliveredUnixMs: number;
  readUnixMs: number;
  deliveryFailedUnixMs: number;
  deliveryError: string;
  sending: boolean;
  authorLabel: string;
  artifactIds?: string[];
  messageType?: string;
  messageStatus?: string;
  metadata?: any;
  channel?: { provider: string; status: string };
  channelQuote?: ChannelQuote;
  isLatestMessage?: boolean;
  optionsRevision?: number;
  questionAnswer?: { answer_message_id: string; answered_at: string } | null;
  /** ACP user rows only (docs/acp-send-now.md); absent for PTY, agent and legacy rows. */
  acpDelivery?: AcpDelivery | null;
  /** 'sandbox' when a sandboxed agent wrote it (hub-stamped); '' otherwise. */
  origin?: '' | 'sandbox';
  /** The other project, when this is a message between two project coordinators. */
  peer?: CoordinatorPeer | null;
};

export type CoordinatorPeer = { projectId: string; projectName: string; agentInstanceId: string; sent: boolean };
export const COORDINATOR_MESSAGE_TYPE = 'coordinator_message';

export function coordinatorPeer(raw: any): CoordinatorPeer | null {
  if (!raw?.project_id) return null;
  return { projectId: String(raw.project_id), projectName: String(raw.project_name || ''), agentInstanceId: String(raw.agent_instance_id || ''), sent: raw.sent === true };
}

export function messageOptionsEligible(message: {
  isLatestMessage?: boolean; optionsRevision?: number; questionAnswer?: unknown;
}, revision: number): boolean {
  return message.isLatestMessage === true && message.optionsRevision === revision && !message.questionAnswer;
}

/** cdl_chat_scroll_fix §2.4.2: the latest message's options were stamped before the
 *  current revision (a newest-page fetch is in flight, or a message event expired them).
 *  They stay laid out but inert until the fetched data says whether they are still
 *  eligible, so the list does not collapse and regrow under the reader. */
export function messageOptionsPending(message: {
  isLatestMessage?: boolean; optionsRevision?: number; questionAnswer?: unknown;
}, revision: number): boolean {
  return message.isLatestMessage === true && !message.questionAnswer
    && typeof message.optionsRevision === 'number' && message.optionsRevision < revision;
}

export type ChatTimestamp = { label: string; iso: string };
export type ChatDeliveryStatus = { glyph: string; label: string; tone: string };

export type ChatComposerMention = {
  type: 'agent' | 'task' | 'task-chain' | 'memory' | 'project' | 'artifact';
  id: string;
};

export function extractMessageOptions(message: { metadata?: any; metadata_json?: string }): string[] {
  let meta = message.metadata;
  if (typeof meta === 'string') {
    try {
      meta = JSON.parse(meta);
    } catch {
      meta = null;
    }
  }
  if (!meta && message.metadata_json) {
    try {
      meta = JSON.parse(message.metadata_json);
    } catch {
      meta = null;
    }
  }
  if (meta && Array.isArray(meta.options)) {
    return meta.options.map((opt: any) => String(opt)).filter((opt: string) => opt.trim() !== '');
  }
  return [];
}

/**
 * Quick-reply options to render for a message. While its body is still vault ciphertext
 * (no active key), the options are hidden too: they are not part of the encrypted body,
 * so showing them would print plaintext beside an "Encrypted content" placeholder.
 * Armored options are likewise hidden until they can be read.
 */
export function visibleMessageOptions(
  message: { body?: string; metadata?: any; metadata_json?: string },
  hasVaultKey: boolean,
): string[] {
  if (hasVaultKey) return extractMessageOptions(message);
  const body = message.body || '';
  if (isVaultArmored(body) || containsVaultArmored(body)) return [];
  return extractMessageOptions(message).filter((opt) => !containsVaultArmored(opt));
}

export function extractMessageActionIds(message: { metadata?: any; metadata_json?: string }): string[] {
  let meta = message.metadata;
  if (typeof meta === 'string') {
    try {
      meta = JSON.parse(meta);
    } catch {
      meta = null;
    }
  }
  if (!meta && message.metadata_json) {
    try {
      meta = JSON.parse(message.metadata_json);
    } catch {
      meta = null;
    }
  }
  if (!meta) return [];
  // Automation runs use action_id for the scheduled/event action, not an
  // approval card. Only explicit card collections may accompany a run.
  const isActionRun = Boolean(meta.run_id || meta.runId || meta.event_type || meta.eventType);
  if (isActionRun && !meta.action_ids && !meta.actions) return [];
  const raw = meta.action_ids ?? meta.actions ?? meta.actionId ?? meta.action_id;
  if (Array.isArray(raw)) {
    return raw.map((a: any) => String(a).trim()).filter((s: string) => s !== '');
  }
  if (typeof raw === 'string' && raw.trim()) {
    return [raw.trim()];
  }
  return [];
}

