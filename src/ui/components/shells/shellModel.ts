/**
 * shellModel — shared helpers for the surfaces that still show shell sessions: the
 * interactive terminal panes (ShellMainPane, ShellWorkbenchPane), the shell picker,
 * and dev preview tabs (PreviewWorkbenchPane, AuxNewTabLauncher).
 *
 * The /shells list and detail pages were removed; agent runs have no UI surface.
 */
import type { Tone } from '@ui';
import type { ShellSession, ShellSessionStatus } from '../../api/endpoints/shells';

/* ------------------------------------------------------------------ *
 * Status
 * ------------------------------------------------------------------ */

/** Mirrors `shell_session_is_terminal` (src/hub/domain/shell_session.odin:51). */
const TERMINAL_STATUSES: ReadonlySet<ShellSessionStatus> = new Set<ShellSessionStatus>([
  'exited',
  'killed',
  'failed',
]);

export function isTerminal(session: Pick<ShellSession, 'status'>): boolean {
  return TERMINAL_STATUSES.has(session.status);
}

export function statusLabel(status: ShellSessionStatus): string {
  switch (status) {
    case 'starting': return 'Starting';
    case 'running': return 'Running';
    case 'exited': return 'Exited';
    case 'killed': return 'Killed';
    case 'failed': return 'Failed';
    default: return status;
  }
}

export function statusTone(status: ShellSessionStatus): Tone {
  switch (status) {
    case 'running': return 'success';
    case 'starting': return 'warning';
    case 'killed':
    case 'failed': return 'danger';
    case 'exited':
    default: return 'neutral';
  }
}

/* ------------------------------------------------------------------ *
 * REQ-SHELL-6 §8 / REQ-SHELL-10 — the bridge-offline session state
 * ------------------------------------------------------------------ *
 * REQ-SHELL-10 deliberately did NOT add a sixth status value; a stored status would
 * have been a durable write triggered by a bare WS disconnect. Instead the API reports
 * two DERIVED booleans alongside the verbatim `status`:
 *
 *   status_unknown  the owning bridge is gone, so this row's status cannot be vouched
 *                   for until it returns. A TERMINAL session is never status_unknown —
 *                   a finished job's status is a fact about the past and needs no bridge
 *                   to confirm it.
 *   bridge_online   the raw fact the above derives from, so the UI can say WHY.
 *
 * They QUALIFY status and never replace it, so nothing below branches on a status enum
 * value that does not exist. §8 is explicit about what must not happen: this state may
 * be rendered neither as plain `running` (which asserts something we do not know to be
 * true) nor as `failed`/`killed` (which assert something we know to be false).
 */

/** What to actually show for a session's state, status_unknown included. */
export interface ShellStatusPresentation {
  label: string;
  tone: Tone;
  /** Hover text explaining the state; always says WHY when the status is unknown. */
  title: string;
  /** True when the bridge is gone and the stored status cannot be trusted. */
  unknown: boolean;
}

export function statusPresentation(session: ShellSession): ShellStatusPresentation {
  if (session.status_unknown) {
    return {
      // Its own word, not one of the five statuses. "Unknown" is the honest claim: we
      // are not asserting it died and not asserting it lives.
      label: 'Status unknown',
      // `warning`, not `danger`: danger would read as a failure, which is precisely the
      // thing we do not know.
      tone: 'warning',
      title:
        `The bridge hosting this session is offline, so its status cannot be confirmed. ` +
        `It was last known to be ${statusLabel(session.status).toLowerCase()}; that will be ` +
        `re-confirmed or corrected when the bridge reconnects.`,
      unknown: true,
    };
  }
  return {
    label: statusLabel(session.status),
    tone: statusTone(session.status),
    title: statusLabel(session.status),
    unknown: false,
  };
}

/**
 * REQ-SHELL-6 §5 — does this session SUPPORT live preview at all?
 *
 * This asks whether preview is a property of the session at all, which is what an
 * INDICATOR claims, not whether a preview can be opened right now: a server that
 * declares a port supports preview even while it is still starting, and saying so is
 * useful rather than misleading.
 *
 * Keyed on kind AND port. A server with no port is explicitly valid per the redesign
 * (the port is OPTIONAL), and §5 requires it to show NO indicator: a preview affordance
 * for a session with nothing to serve would be a dead control. `run` and `shell` never
 * support preview — a run has no port at all, and a shell is a terminal.
 */
export function supportsLivePreview(session: ShellSession): boolean {
  return session.kind === 'server' && session.server_port > 0;
}

/**
 * Why a restart failed, in words that tell the user whether to retry.
 *
 * The bridge resolves a restart against an IN-MEMORY session map
 * (`hub_runtime_client.odin:2414`); a bridge that has restarted since the session
 * died no longer holds it, replies `ok:false`, and the hub turns that into
 * "bridge failed to restart shell session" (`shell_session_service.odin:290`).
 * That is a permanent condition for this session, so the copy says so instead of
 * inviting a retry that cannot work. Anything else keeps the server's own words.
 */
export function restartFailureText(err: unknown): string {
  const raw = shellErrorText(err, '');
  if (/failed to restart shell session/i.test(raw)) {
    return "This session's bridge no longer has it, so it can't be restarted. Start a new shell instead.";
  }
  return raw || "Ninjy couldn't reach the bridge to restart this session.";
}

/* ------------------------------------------------------------------ *
 * Display helpers
 * ------------------------------------------------------------------ */

/** The row title. Unlike an action, a shell HAS a name field; `cmd` is the fallback. */
export function shellTitle(session: Pick<ShellSession, 'label' | 'cmd' | 'session_id'> | null | undefined): string {
  const label = String(session?.label || '').trim();
  if (label) return label;
  const cmd = String(session?.cmd || '').trim();
  if (cmd) return cmd;
  return String(session?.session_id || 'Untitled session');
}

/** Set the app's hash route. */
export function navigateTo(href: string): void {
  window.location.hash = href.startsWith('#') ? href.slice(1) : href;
}

/* ------------------------------------------------------------------ *
 * Errors
 * ------------------------------------------------------------------ */

export function shellErrorText(err: unknown, fallback = 'Something went wrong.'): string {
  if (!err) return fallback;
  const anyErr = err as any;
  const message = String(
    anyErr?.data?.error?.message || anyErr?.data?.error || anyErr?.error || anyErr?.message || '',
  ).trim();
  return message || fallback;
}
