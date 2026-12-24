/**
 * External agents (docs/plans/external-agents.md 6.3): an agent that works a
 * chain from outside Heimdall (a Claude cloud session, any MCP client). Heimdall
 * never starts, stops or types to it; it pulls its inbox. Mirrors
 * src/contracts/external_agent.odin.
 *
 *   GET   /agent-instances/{id}/external
 *   PATCH /agent-instances/{id}/external          { expected_revision, label, conversation_url }
 *   POST  /agent-instances/{id}/external/detach   { expected_revision }
 *   POST  /agent-instances/{id}/external/join-code -> ExternalJoinCode (section 11.2)
 *
 * label and conversation_url arrive as stored: a vault envelope this device
 * opens, or plaintext. An edit is sealed here before it is sent.
 */
import { cookieJsonFetch, cookieMutation } from './cookieFetch';
import { decryptVaultLabel, encryptVaultText, getActiveVaultKey } from '../utils/vaultContent';
import type { VaultKeyring } from '../utils/vaultKeyring';

export interface ExternalAgentWire {
  agent_instance_id: string;
  agent_id: string;
  chain_id: string;
  conversation_id: string;
  kind: string;
  state: 'attached' | 'detached' | string;
  detached_reason: string;
  label: string;
  conversation_url: string;
  revision: number;
  last_seen_at: string;
  updated_at: string;
  connection_bound: boolean;
}

/** The view after this device opened the sealed label and link. */
export interface ExternalAgentView extends ExternalAgentWire {
  /** The link is not a usable https URL (still sealed, or the device is locked). */
  linkUnavailable: boolean;
}

export const EXTERNAL_RUNTIME_STATUS = 'external';
export const EXTERNAL_LABEL_MAX = 200;
export const EXTERNAL_URL_MAX = 2048;
export const EXTERNAL_LOCKED_MESSAGE = 'Unlock this device first. The link is sealed here before it is saved.';

const KIND_LABEL: Record<string, string> = {
  claude_cloud: 'Claude cloud session',
  mcp_client: 'MCP client',
};

export function isExternalRuntimeStatus(status: unknown): boolean {
  return String(status || '').toLowerCase() === EXTERNAL_RUNTIME_STATUS;
}

export function externalKindLabel(kind: string): string {
  return KIND_LABEL[kind] || 'External agent';
}

/** Same rule as the Hub (domain.external_url_valid): https, a host, no spaces or credentials. */
export function externalLinkValid(url: string): boolean {
  const text = String(url || '');
  if (!text || text.length > EXTERNAL_URL_MAX || /[\s"<>\\`\u007f]/.test(text) || !text.startsWith("https://")) return false;
  try {
    const parsed = new URL(text);
    return parsed.protocol === 'https:' && Boolean(parsed.hostname) && !parsed.username && !parsed.password;
  } catch {
    return false;
  }
}

export function externalLabelValid(label: string): boolean {
  const text = String(label || '');
  return Boolean(text.trim()) && text.length <= EXTERNAL_LABEL_MAX && !/[\u0000-\u001f\u007f]/.test(text);
}

/** Why an edit cannot be saved, or '' when it can. */
export function externalLinkEditError(label: string, url: string): string {
  if (!externalLabelValid(label)) return `Give the session a name (up to ${EXTERNAL_LABEL_MAX} characters).`;
  if (!externalLinkValid(url)) return 'The link must be an https address, for example https://claude.ai/code/...';
  return '';
}

/** "Pulled 3 minutes ago" for an external agent's last call; '' when it never called. */
export function externalLastSeenText(lastSeenAt: string, now = Date.now()): string {
  const at = Date.parse(lastSeenAt || '');
  if (!Number.isFinite(at)) return '';
  const seconds = Math.max(0, Math.round((now - at) / 1000));
  if (seconds < 60) return 'Checked in just now';
  const minutes = Math.round(seconds / 60);
  if (minutes < 60) return `Checked in ${minutes} minute${minutes === 1 ? '' : 's'} ago`;
  const hours = Math.round(minutes / 60);
  if (hours < 48) return `Checked in ${hours} hour${hours === 1 ? '' : 's'} ago`;
  const days = Math.round(hours / 24);
  return `Checked in ${days} days ago`;
}

/** The refusal a runtime action gets for an external agent, in words. */
export function externalRefusalText(error: unknown): string {
  const text = String((error as any)?.code || (error as any)?.message || error || '');
  if (/external_holds_task|still holds a task/i.test(`${text} ${(error as any)?.message || ''}`)) return 'This session still holds a task. Ask it to finish the task, or cancel the task, then detach it.';
  if (/external_runtime|external agent/i.test(text)) return 'This agent works outside Heimdall. It reads its messages when it next checks in; it cannot be started, stopped or typed to from here.';
  if (/external_detached/i.test(text)) return 'This external session was detached. Attach a new session to continue.';
  if (/revision_conflict/i.test(text)) return 'The link changed somewhere else. Reload it and try again.';
  return '';
}

export async function openExternalAgent(wire: ExternalAgentWire, keyring?: VaultKeyring | null): Promise<ExternalAgentView> {
  const key = keyring === undefined ? getActiveVaultKey() : keyring;
  let label = wire.label;
  let url = wire.conversation_url;
  try { label = await decryptVaultLabel(wire.label, key); } catch { label = ''; }
  try { url = await decryptVaultLabel(wire.conversation_url, key); } catch { url = ''; }
  const linkUnavailable = !externalLinkValid(url);
  return { ...wire, label, conversation_url: linkUnavailable ? '' : url, linkUnavailable };
}

const path = (instanceId: string) => `/agent-instances/${encodeURIComponent(instanceId)}/external`;

export async function fetchExternalAgent(instanceId: string): Promise<ExternalAgentView> {
  return openExternalAgent(await cookieJsonFetch(path(instanceId)) as ExternalAgentWire);
}

export async function saveExternalAgentLink(instanceId: string, expectedRevision: number, label: string, url: string, keyring?: VaultKeyring | null): Promise<ExternalAgentView> {
  const problem = externalLinkEditError(label, url);
  if (problem) throw new Error(problem);
  const key = keyring === undefined ? getActiveVaultKey() : keyring;
  if (!key) throw new Error(EXTERNAL_LOCKED_MESSAGE);
  const body = {
    expected_revision: expectedRevision,
    label: await encryptVaultText(label.trim(), key),
    conversation_url: await encryptVaultText(url, key),
  };
  return openExternalAgent(await cookieMutation(path(instanceId), 'PATCH', body) as ExternalAgentWire, key);
}

export async function detachExternalAgent(instanceId: string, expectedRevision: number): Promise<ExternalAgentView> {
  return openExternalAgent(await cookieMutation(`${path(instanceId)}/detach`, 'POST', { expected_revision: expectedRevision }) as ExternalAgentWire);
}

/**
 * A one-time join code (docs/plans/external-agents.md 11.2). The agent's own
 * environment runs `ham-ctl join` with it once to get its seat; a new code
 * replaces the earlier seat. Shown once: the Hub keeps only a digest.
 */
export interface ExternalJoinCode {
  agent_instance_id: string;
  seat_id: string;
  join_code: string;
  expires_at: string;
}

const JOIN_CODE_PATTERN = /^hjc_[A-Za-z0-9_]+\.[A-Za-z0-9_-]+$/;

export async function createExternalJoinCode(instanceId: string): Promise<ExternalJoinCode> {
  const out = await cookieMutation(`${path(instanceId)}/join-code`, 'POST', {}) as ExternalJoinCode;
  if (!out || !JOIN_CODE_PATTERN.test(String(out.join_code || ''))) throw new Error('The Hub answered without a join code.');
  return out;
}

/** The Hub's base URL as ham-ctl needs it, or '' when this page is not served over http(s). */
export function externalHubBase(href: string, apiPath: string): string {
  try {
    const url = new URL(apiPath, href);
    if (url.protocol !== 'https:' && url.protocol !== 'http:') return '';
    const suffix = '/api/v1/health';
    const prefix = url.pathname.endsWith(suffix) ? url.pathname.slice(0, -suffix.length) : '';
    return `${url.origin}${prefix}`;
  } catch {
    return '';
  }
}

/**
 * The command the agent runs. The code is single-use and expires in 15 minutes,
 * so it may land in shell history without lasting harm. The hub URL is quoted
 * for the shell.
 */
export function externalJoinCommand(hubBase: string, joinCode: string): string {
  if (!JOIN_CODE_PATTERN.test(joinCode)) return '';
  const hub = hubBase || '<hub-url>';
  return `HEIMDALL_JOIN_CODE='${joinCode}' ham-ctl join --hub ${shellQuote(hub)}`;
}

function shellQuote(value: string): string {
  return `'${value.replace(/'/g, `'\\''`)}'`;
}
