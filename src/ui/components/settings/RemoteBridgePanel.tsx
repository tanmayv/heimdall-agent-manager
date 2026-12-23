// Settings > Cloud bridge (C6.2; plan docs/plans/c6-settings-onboarding-increments.md
// §3.2-§3.4, §3.7). Status, Enable (the browser ceremony in utils/remoteBridgeCeremony.ts),
// Disable, the Cloudflare exposure copy, and the Claude sign-in (an API key or a
// `claude setup-token` token, sealed in this browser; utils/remoteBridgeCredential.ts).
//
// RemoteBridgePanelView is pure (props in, callbacks out) so every state can be tested
// and captured; RemoteBridgePanel wires it to the hub, the Worker and the vault.
// Neither ever renders the pairing code, the enrol ticket or a saved credential.
//
// Milestone 2 (not here): re-enable / Set up again as their own flows, two-tab takeover,
// the resumable revoke prompt, Stop now, limits and usage, subscription sign-in.

import React, { useCallback, useEffect, useRef, useState } from 'react';
import { Alert, Button, ButtonLink, Icon, Input, Panel, Radio, Spinner, StatusPill, Text } from '@ui';
import type { Tone } from '@ui/types';
import {
  deleteProviderCredential, disableRemoteBridge, enableRemoteBridge, fetchRemoteBridgeStatus,
  type ProviderCredentialKind, type RemoteBridgeState, type RemoteBridgeStatus,
} from '../../api/endpoints/remoteBridge';
import { apiUrl } from '../../api/cookieFetch';
import { REMOTE_HUB_ORIGIN, REMOTE_WORKER_ORIGIN } from '../../utils/remoteWorkerOrigin';
import {
  CEREMONY_FAILURE_COPY, CeremonyError, hubRefusalCopy, runEnableCeremony, type CeremonyStep,
} from '../../utils/remoteBridgeCeremony';
import { CredentialInputError, saveClaudeCredential } from '../../utils/remoteBridgeCredential';
import { pairHubOrigin } from '../../utils/vaultPairing';
import { getActiveVaultKey } from '../../utils/vaultCrypto';
import { approveRemoteBridgeEnrollment, drawRemoteBridgePairing } from '../devices/remoteBridgeApproval';

/** P-cloud3 §4.2, plan §3.7: what a cloud bridge exposes, in plain words. */
export const CLOUD_EXPOSURE_COPY: readonly string[] = [
  'The bridge runs in our Cloudflare account and unlocks without your browser.',
  'A dump of Cloudflare storage alone, or of the hub database alone, cannot open your vault.',
  "Code we run inside our Cloudflare account could; the same is true of the web app's code today.",
  'Turning it off cuts it off at once.',
];

export const DISABLE_DELETES: readonly string[] = [
  'the cloud container and its saved working state',
  "this bridge's access to your hub and vault",
  'your saved Claude sign-in',
];

const STATE_PILL: Record<RemoteBridgeState, { tone: Tone; label: string }> = {
  disabled: { tone: 'neutral', label: 'Off' },
  sleeping: { tone: 'neutral', label: 'On · sleeping' },
  starting: { tone: 'pending', label: 'Starting' },
  connected: { tone: 'success', label: 'Connected' },
  draining: { tone: 'info', label: 'Stopping' },
  needs_reenroll: { tone: 'warning', label: 'Needs setting up again' },
};

const STATE_LINE: Record<RemoteBridgeState, string> = {
  disabled: 'Turn it on to run agents in the cloud while this computer is off.',
  sleeping: 'It starts by itself when a task needs it, and sleeps again when idle.',
  starting: 'It is starting and will connect in a few seconds.',
  connected: 'It is running and connected to your hub.',
  draining: 'It is finishing its work and saving before it sleeps.',
  needs_reenroll: 'It lost its saved state and cannot unlock. Turn it off, then on again.',
};

/** Where a plan upgrade happens (domain.plan_limit_error's upgrade_path). */
export const UPGRADE_HREF = '#/settings/account';

/** The Hobbyist gate: a free account, before and after it had a cloud bridge. */
export const PLAN_COPY = {
  off: { title: 'The cloud bridge is part of the Hobbyist plan', body: 'Upgrade to run agents in the cloud while this computer is off.' },
  on: {
    title: 'Your plan no longer includes the cloud bridge',
    body: 'It keeps its saved state but will not start. Upgrade to the Hobbyist plan to use it again, or turn it off to delete it.',
  },
} as const;

const STEPS: ReadonlyArray<{ step: Exclude<CeremonyStep, 'done'>; label: string }> = [
  { step: 'ticket', label: 'Getting a one-time ticket from your hub' },
  { step: 'starting', label: 'Starting your cloud bridge' },
  { step: 'approving', label: 'Approving it on this device and handing it the vault key' },
];

export const CREDENTIAL_KIND_LABEL: Record<ProviderCredentialKind, string> = {
  api_key: 'API key',
  oauth_token: 'Token from claude setup-token',
};

export interface CeremonyView {
  step: CeremonyStep;
  progress: string;
}

export interface FailureView {
  tone: 'danger' | 'warning';
  title: string;
  body: string;
}

export interface CredentialDraft {
  kind: ProviderCredentialKind;
  value: string;
  error: string;
  /** Show the form even though a credential is saved (Replace). */
  replacing: boolean;
}

// The subscription token comes first (user decision, E8): with an API key Claude Code
// stops at a "Detected a custom API key" prompt.
export const EMPTY_CREDENTIAL_DRAFT: CredentialDraft = { kind: 'oauth_token', value: '', error: '', replacing: false };

export interface RemoteBridgePanelViewProps {
  workerOrigin: string;
  status: RemoteBridgeStatus | null;
  loadError: string;
  ceremony: CeremonyView | null;
  failure: FailureView | null;
  confirmDisable: boolean;
  busy: '' | 'disable' | 'credential';
  draft: CredentialDraft;
  notice: string;
  onEnable(): void;
  onCancel(): void;
  onAskDisable(ask: boolean): void;
  onDisable(): void;
  onDismissFailure(): void;
  onDraft(change: Partial<CredentialDraft>): void;
  onSaveCredential(): void;
  onRemoveCredential(): void;
}

function formatWhen(iso: string): string {
  const t = Date.parse(iso);
  if (!Number.isFinite(t)) return '';
  return new Date(t).toLocaleString(undefined, { year: 'numeric', month: 'short', day: 'numeric', hour: '2-digit', minute: '2-digit' });
}

function CeremonySteps({ ceremony }: { ceremony: CeremonyView }) {
  const at = STEPS.findIndex((s) => s.step === ceremony.step);
  return <ol className="space-y-2" data-debug-id="settings-remote-bridge-steps">
    {STEPS.map((s, i) => {
      const done = ceremony.step === 'done' || i < at;
      const current = i === at;
      return <li key={s.step} className="flex items-start gap-2" data-debug-id={`settings-remote-bridge-step-${s.step}`} data-state={done ? 'done' : current ? 'current' : 'todo'}>
        <span className="mt-0.5 flex h-4 w-4 items-center justify-center">
          {done ? <Icon name="check" size="sm" className="text-success" /> : current ? <Spinner size="sm" label={s.label} /> : <Icon name="dot" size="sm" className="text-faint" />}
        </span>
        <span className="space-y-0.5">
          <Text as="span" role="body" tone={done || current ? 'primary' : 'muted'}>{s.label}</Text>
          {current && ceremony.progress ? <Text as="p" role="body-sm" tone="muted" data-debug-id="settings-remote-bridge-progress">{ceremony.progress}</Text> : null}
        </span>
      </li>;
    })}
  </ol>;
}

function CredentialSection(props: RemoteBridgePanelViewProps & { status: RemoteBridgeStatus }) {
  const { status, draft, busy } = props;
  const saved = status.credential;
  const showForm = !saved || draft.replacing;
  return <Panel className="space-y-3" data-debug-id="settings-remote-bridge-claude">
    <Text as="h3" role="title">Claude sign-in</Text>
    <Text as="p" role="body-sm" tone="muted">
      Cloud bridges run Claude only. Paste the token that <Text as="span" role="code">claude setup-token</Text> prints on your computer, or an Anthropic API key. It is sealed in this browser with your vault key before it leaves; your hub stores only the sealed copy, and only your cloud bridge can open it.
    </Text>
    {saved ? <div className="flex flex-wrap items-center gap-3" data-debug-id="settings-remote-bridge-claude-saved">
      <StatusPill tone="success">Saved</StatusPill>
      <Text as="span" role="body">{CREDENTIAL_KIND_LABEL[saved.kind]}</Text>
      {formatWhen(saved.updatedAt) ? <Text as="span" role="body-sm" tone="muted">updated {formatWhen(saved.updatedAt)}</Text> : null}
      {!draft.replacing ? <span className="flex gap-2">
        <Button size="sm" variant="secondary" onClick={() => props.onDraft({ replacing: true, value: '', error: '' })} data-debug-id="settings-remote-bridge-claude-replace">Replace</Button>
        <Button size="sm" variant="danger" loading={busy === 'credential'} onClick={props.onRemoveCredential} data-debug-id="settings-remote-bridge-claude-remove">Remove</Button>
      </span> : null}
    </div> : null}
    {showForm ? <form className="space-y-3" data-debug-id="settings-remote-bridge-claude-form" onSubmit={(e) => { e.preventDefault(); props.onSaveCredential(); }}>
      <div className="flex flex-wrap gap-4" role="radiogroup" aria-label="Kind of sign-in">
        {(['oauth_token', 'api_key'] as const).map((k) => <Radio key={k} name="remote-bridge-claude-kind" checked={draft.kind === k} onChange={() => props.onDraft({ kind: k, error: '' })} label={CREDENTIAL_KIND_LABEL[k]} data-debug-id={`settings-remote-bridge-claude-kind-${k}`} />)}
      </div>
      <Input
        type="password" width="full" value={draft.value} autoComplete="off" spellCheck={false}
        placeholder={draft.kind === 'api_key' ? 'sk-ant-api…' : 'sk-ant-oat…'} aria-label={CREDENTIAL_KIND_LABEL[draft.kind]}
        invalid={Boolean(draft.error)} onChange={(v) => props.onDraft({ value: v, error: '' })}
        data-debug-id="settings-remote-bridge-claude-input"
      />
      {draft.error ? <Text as="p" role="body-sm" tone="danger" data-debug-id="settings-remote-bridge-claude-error">{draft.error}</Text> : null}
      <div className="flex gap-2">
        <Button type="submit" variant="primary" size="sm" loading={busy === 'credential'} disabled={!draft.value.trim()} data-debug-id="settings-remote-bridge-claude-save">Seal and save</Button>
        {draft.replacing ? <Button size="sm" variant="ghost" onClick={() => props.onDraft({ replacing: false, value: '', error: '' })}>Keep the saved one</Button> : null}
      </div>
    </form> : null}
  </Panel>;
}

export function RemoteBridgePanelView(props: RemoteBridgePanelViewProps) {
  const { status, ceremony, failure, workerOrigin } = props;
  const enrolling = ceremony !== null && ceremony.step !== 'done';
  const pill = enrolling ? { tone: 'pending' as Tone, label: 'Turning on' } : status ? STATE_PILL[status.state] : null;
  const planBlocked = Boolean(status && !status.planAllowed);
  const canEnable = Boolean(workerOrigin && status?.workerConfigured && status.recoveryOk && status.state === 'disabled' && !status.destroyPending && !enrolling && !planBlocked);
  const isOn = Boolean(status && status.state !== 'disabled');
  const offered = Boolean(workerOrigin && status?.workerConfigured);
  return <section className="space-y-6" data-debug-id="settings-remote-bridge">
    <div className="space-y-2">
      <Text as="h2" role="heading">Cloud bridge</Text>
      <Text as="p" role="body-sm" tone="muted">
        A bridge that runs in the cloud, so your agents keep working while this computer is off. It sleeps when idle and starts when a task needs it.
      </Text>
    </div>

    {failure ? <Alert tone={failure.tone} title={failure.title} onDismiss={props.onDismissFailure} data-debug-id="settings-remote-bridge-failure">{failure.body}</Alert> : null}
    {props.notice ? <Alert tone="success" data-debug-id="settings-remote-bridge-notice">{props.notice}</Alert> : null}
    {props.loadError ? <Alert tone="danger" title="Could not load your cloud bridge" data-debug-id="settings-remote-bridge-load-error">{props.loadError}</Alert> : null}

    {!workerOrigin ? <Panel data-debug-id="settings-remote-bridge-no-worker">
      <Text as="p" role="body-sm">{CEREMONY_FAILURE_COPY.no_worker.body} Cloud bridges are available in apps built with a cloud bridge service.</Text>
    </Panel> : null}
    {workerOrigin && status && !status.workerConfigured ? <Panel data-debug-id="settings-remote-bridge-unconfigured">
      <Text as="p" role="body-sm">Cloud bridges are not set up on this hub yet. The hub's operator connects a cloud bridge service (see deploy/cloudflare/README.md).</Text>
    </Panel> : null}

    {status ? <Panel className="space-y-4" data-debug-id="settings-remote-bridge-status" data-state={enrolling ? 'enrolling' : status.state}>
      <div className="flex flex-wrap items-center justify-between gap-3">
        <div className="flex items-center gap-3">
          <Icon name="globe" size="md" className="text-muted" />
          <Text as="h3" role="title">{status.label || 'Cloud bridge'}</Text>
          {pill ? <StatusPill tone={pill.tone} data-debug-id="settings-remote-bridge-pill">{pill.label}</StatusPill> : null}
        </div>
        <div className="flex gap-2">
          {enrolling ? <Button variant="secondary" onClick={props.onCancel} data-debug-id="settings-remote-bridge-cancel">Cancel</Button> : null}
          {!enrolling && status.state === 'disabled' && offered && planBlocked
            ? <ButtonLink variant="primary" href={UPGRADE_HREF} data-debug-id="settings-remote-bridge-upgrade">Upgrade to Hobbyist</ButtonLink> : null}
          {!enrolling && status.state === 'disabled' && offered && !planBlocked
            ? <Button variant="primary" disabled={!canEnable} onClick={props.onEnable} data-debug-id="settings-remote-bridge-enable">Turn on</Button> : null}
          {!enrolling && isOn && planBlocked
            ? <ButtonLink variant="primary" href={UPGRADE_HREF} data-debug-id="settings-remote-bridge-upgrade">Upgrade to Hobbyist</ButtonLink> : null}
          {!enrolling && isOn && !props.confirmDisable
            ? <Button variant="danger" onClick={() => props.onAskDisable(true)} data-debug-id="settings-remote-bridge-disable">Turn off</Button> : null}
        </div>
      </div>
      {!enrolling && !(planBlocked && status.state === 'disabled') ? <Text as="p" role="body-sm" tone="muted">{STATE_LINE[status.state]}</Text> : null}
      {/* Alert forwards only data-debug-id, so the wrapper carries the state. */}
      {planBlocked && offered && !enrolling ? <div data-debug-id="settings-remote-bridge-plan" data-state={isOn ? 'on' : 'off'}><Alert
        tone={isOn ? 'warning' : 'info'} title={isOn ? PLAN_COPY.on.title : PLAN_COPY.off.title}
      >{isOn ? PLAN_COPY.on.body : PLAN_COPY.off.body}</Alert></div> : null}
      {status.bridgeId && !enrolling ? <div className="flex items-center gap-3" data-debug-id="settings-remote-bridge-id">
        <Text as="span" role="label" tone="muted">Bridge</Text><Text as="span" role="code-sm">{status.bridgeId}</Text>
      </div> : null}
      {status.failureKind ? <Alert tone="warning" title="The last start failed">It will try again when a task needs it.</Alert> : null}
      {status.destroyPending ? <Alert tone="warning" title="Turning off: removing the container" data-debug-id="settings-remote-bridge-destroy-pending">Your hub keeps asking the cloud bridge service to remove it. It is already cut off from your hub and vault.</Alert> : null}
      {status.state === 'disabled' && !status.recoveryOk && offered && !enrolling && !planBlocked
        ? <Alert tone="warning" title={hubRefusalCopy('recovery_required').title} data-debug-id="settings-remote-bridge-recovery">{hubRefusalCopy('recovery_required').body}</Alert> : null}
      {enrolling && ceremony ? <CeremonySteps ceremony={ceremony} /> : null}
      {props.confirmDisable ? <div className="space-y-3 rounded-[var(--radius-md)] border border-subtle p-3" role="alertdialog" aria-label="Turn off the cloud bridge" data-debug-id="settings-remote-bridge-disable-confirm">
        <Text as="p" role="title">Turn off your cloud bridge?</Text>
        <Text as="p" role="body-sm">This deletes:</Text>
        <ul className="list-disc space-y-1 pl-5">{DISABLE_DELETES.map((d) => <li key={d}><Text as="span" role="body-sm">{d}</Text></li>)}</ul>
        <Text as="p" role="body-sm" tone="muted">Tasks waiting for it stay waiting. You can turn it on again later; it keeps the same bridge.</Text>
        <div className="flex gap-2">
          <Button variant="danger" loading={props.busy === 'disable'} onClick={props.onDisable} data-debug-id="settings-remote-bridge-disable-confirm-button">Turn off and delete</Button>
          <Button variant="ghost" onClick={() => props.onAskDisable(false)}>Keep it on</Button>
        </div>
      </div> : null}
    </Panel> : !props.loadError ? <Spinner label="Loading your cloud bridge…" /> : null}

    {status && isOn && !enrolling ? <CredentialSection {...props} status={status} /> : null}

    <Panel className="space-y-2" data-debug-id="settings-remote-bridge-exposure">
      <Text as="h3" role="title">What a cloud bridge can see</Text>
      <ul className="list-disc space-y-1 pl-5">{CLOUD_EXPOSURE_COPY.map((line) => <li key={line}><Text as="span" role="body-sm">{line}</Text></li>)}</ul>
      {workerOrigin ? <Text as="p" role="body-sm" tone="muted">Cloud bridge service: <Text as="span" role="code-sm" data-debug-id="settings-remote-bridge-worker-origin">{workerOrigin}</Text></Text> : null}
    </Panel>
  </section>;
}

/** The hub origin this browser's API calls reach, as a pairing binds it. */
export function currentHubOrigin(pinned: string = REMOTE_HUB_ORIGIN): string {
  return pairHubOrigin(pinned || new URL(apiUrl('/api/v1'), window.location.href).href);
}

export interface RemoteBridgePanelProps {
  /** The signed-in owner's user id (for the credential AAD). */
  ownerUserId: string;
  workerOrigin?: string;
}

/** Settings > Cloud bridge. */
export default function RemoteBridgePanel({ ownerUserId, workerOrigin = REMOTE_WORKER_ORIGIN }: RemoteBridgePanelProps) {
  const [status, setStatus] = useState<RemoteBridgeStatus | null>(null);
  const [loadError, setLoadError] = useState('');
  const [ceremony, setCeremony] = useState<CeremonyView | null>(null);
  const [failure, setFailure] = useState<FailureView | null>(null);
  const [confirmDisable, setConfirmDisable] = useState(false);
  const [busy, setBusy] = useState<'' | 'disable' | 'credential'>('');
  const [draft, setDraft] = useState<CredentialDraft>(EMPTY_CREDENTIAL_DRAFT);
  const [notice, setNotice] = useState('');
  const abortRef = useRef<AbortController | null>(null);

  const load = useCallback(async () => {
    try {
      setStatus(await fetchRemoteBridgeStatus());
      setLoadError('');
    } catch {
      setLoadError('Reload the page to try again.');
    }
  }, []);

  useEffect(() => {
    void load();
    return () => abortRef.current?.abort();
  }, [load]);

  // A bridge that is starting or stopping settles by itself: follow it.
  useEffect(() => {
    if (!status || ceremony || (status.state !== 'starting' && status.state !== 'draining')) return undefined;
    const t = setTimeout(() => { void load(); }, 5000);
    return () => clearTimeout(t);
  }, [status, ceremony, load]);

  async function enable() {
    setFailure(null);
    setNotice('');
    const abort = new AbortController();
    abortRef.current = abort;
    setCeremony({ step: 'ticket', progress: '' });
    try {
      await runEnableCeremony({
        workerOrigin, hubOrigin: currentHubOrigin(), label: 'Cloud bridge', signal: abort.signal,
        enable: enableRemoteBridge,
        cancel: disableRemoteBridge,
        drawPairing: drawRemoteBridgePairing,
        approve: (pairing, label, target, signal) =>
          approveRemoteBridgeEnrollment(pairing, label, (progress) => setCeremony((c) => (c ? { ...c, progress } : c)), signal, target),
        onStep: (step) => setCeremony({ step, progress: '' }),
      });
      setNotice('Your cloud bridge is on.');
    } catch (err) {
      if (err instanceof CeremonyError) {
        const copy = err.kind === 'hub_refused' ? hubRefusalCopy(err.reason) : CEREMONY_FAILURE_COPY[err.kind];
        setFailure({ tone: err.kind === 'cancelled' || err.kind === 'busy' ? 'warning' : 'danger', ...copy });
      } else {
        setFailure({ tone: 'danger', ...CEREMONY_FAILURE_COPY.bad_request });
      }
    } finally {
      abortRef.current = null;
      setCeremony(null);
      await load();
    }
  }

  async function disable() {
    setBusy('disable');
    setFailure(null);
    setNotice('');
    try {
      setStatus(await disableRemoteBridge());
      setConfirmDisable(false);
      setDraft(EMPTY_CREDENTIAL_DRAFT);
      setNotice('Your cloud bridge is off. Its container, access and Claude sign-in are deleted.');
    } catch {
      setFailure({ tone: 'danger', title: 'Could not turn off your cloud bridge', body: 'Try again.' });
    } finally {
      setBusy('');
    }
  }

  async function saveCredential() {
    const keyring = getActiveVaultKey();
    if (!keyring || !ownerUserId) {
      setDraft((d) => ({ ...d, error: 'Unlock your vault on this device first.' }));
      return;
    }
    setBusy('credential');
    const value = draft.value;
    // The plaintext leaves the form at once; it is sealed and sent, never kept.
    setDraft((d) => ({ ...d, value: '' }));
    try {
      await saveClaudeCredential({ secret: value, kind: draft.kind, ownerUserId, keyring });
      setDraft({ kind: draft.kind, value: '', error: '', replacing: false });
      await load();
    } catch (err) {
      setDraft((d) => ({ ...d, error: err instanceof CredentialInputError ? err.message : 'Could not save it. Try again.' }));
    } finally {
      setBusy('');
    }
  }

  async function removeCredential() {
    setBusy('credential');
    try {
      await deleteProviderCredential();
      await load();
    } catch {
      setDraft((d) => ({ ...d, error: 'Could not remove it. Try again.' }));
    } finally {
      setBusy('');
    }
  }

  return <RemoteBridgePanelView
    workerOrigin={workerOrigin} status={status} loadError={loadError} ceremony={ceremony} failure={failure}
    confirmDisable={confirmDisable} busy={busy} draft={draft} notice={notice}
    onEnable={() => { void enable(); }}
    onCancel={() => abortRef.current?.abort()}
    onAskDisable={setConfirmDisable}
    onDisable={() => { void disable(); }}
    onDismissFailure={() => setFailure(null)}
    onDraft={(change) => setDraft((d) => ({ ...d, ...change }))}
    onSaveCredential={() => { void saveCredential(); }}
    onRemoveCredential={() => { void removeCredential(); }}
  />;
}
