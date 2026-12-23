/**
 * The strip above an external agent's chat (docs/plans/external-agents.md 6.3).
 * An external agent works from outside Heimdall: this shows where (its kind and
 * the provider conversation, opened in a new tab), when it last checked in, and
 * lets the owner edit the link or detach the session. Heimdall never starts,
 * stops or types to it, so the composer's runtime control is absent and what
 * the owner sends waits in its inbox until it pulls.
 */
import React, { useCallback, useEffect, useState } from 'react';
import { useSelector } from 'react-redux';
import { Badge, Button, Input } from '@ui';
import { selectActiveVaultKey } from '../../store/vaultSlice';
import { apiErrorText } from '../../api/cookieFetch';
import {
  detachExternalAgent,
  externalKindLabel,
  externalLastSeenText,
  externalLinkEditError,
  externalRefusalText,
  fetchExternalAgent,
  saveExternalAgentLink,
  type ExternalAgentView,
} from '../../api/externalAgent';

export interface ExternalAgentPanelProps {
  instanceId: string;
  /** Prefix for data-debug-id values (the pane's context, e.g. "conversation"). */
  debugPrefix?: string;
}

const DETACH_REASON_TEXT: Record<string, string> = {
  user: 'detached by you',
  client: 'the session detached itself',
  takeover: 'taken over by another agent',
  connection_revoked: 'its connection was revoked',
};

export function ExternalAgentPanel({ instanceId, debugPrefix = 'conversation' }: ExternalAgentPanelProps) {
  const activeKey = useSelector(selectActiveVaultKey);
  const [view, setView] = useState<ExternalAgentView | null>(null);
  const [loadError, setLoadError] = useState('');
  const [editing, setEditing] = useState(false);
  const [label, setLabel] = useState('');
  const [url, setUrl] = useState('');
  const [busy, setBusy] = useState(false);
  const [actionError, setActionError] = useState('');
  const [confirmDetach, setConfirmDetach] = useState(false);
  const id = (role: string) => `${debugPrefix}-external-${role}`;

  const load = useCallback(async () => {
    try {
      setView(await fetchExternalAgent(instanceId));
      setLoadError('');
    } catch (error) {
      setLoadError(apiErrorText(error, 'Could not load this external agent.'));
    }
  }, [instanceId]);
  // Reload when the device unlocks: the label and link open with its keyring.
  useEffect(() => { void load(); }, [load, activeKey]);

  const startEdit = () => {
    setLabel(view?.label || '');
    setUrl(view?.conversation_url || '');
    setActionError('');
    setEditing(true);
  };
  const save = async (event: React.FormEvent) => {
    event.preventDefault();
    if (!view) return;
    const problem = externalLinkEditError(label, url);
    if (problem) { setActionError(problem); return; }
    setBusy(true);
    try {
      setView(await saveExternalAgentLink(instanceId, view.revision, label, url, activeKey));
      setEditing(false);
      setActionError('');
    } catch (error) {
      setActionError(externalRefusalText(error) || apiErrorText(error, 'Could not save the link.'));
      if (/revision_conflict/i.test(String((error as any)?.code || (error as any)?.message || ''))) void load();
    } finally {
      setBusy(false);
    }
  };
  const detach = async () => {
    if (!view) return;
    setBusy(true);
    try {
      setView(await detachExternalAgent(instanceId, view.revision));
      setConfirmDetach(false);
      setActionError('');
    } catch (error) {
      setActionError(externalRefusalText(error) || apiErrorText(error, 'Could not detach this session.'));
    } finally {
      setBusy(false);
    }
  };

  if (loadError && !view) {
    return (
      <div data-debug-id={id('panel')} role="status" className="mb-2 rounded-xl border border-subtle bg-surface-raised px-3 py-2 text-xs text-secondary">
        {loadError}{' '}
        <button type="button" data-debug-id={id('retry-btn')} className="underline" onClick={() => void load()}>Try again</button>
      </div>
    );
  }
  if (!view) return null;
  const attached = view.state === 'attached';
  const lastSeen = externalLastSeenText(view.last_seen_at);
  return (
    <div data-debug-id={id('panel')} data-state={view.state}
      className="mb-2 rounded-xl border border-info/30 bg-info-soft px-3 py-2 text-xs text-secondary">
      <div className="flex flex-wrap items-center gap-2">
        <Badge tone="info" data-debug-id={id('badge')}>External</Badge>
        <span className="font-medium text-primary" data-debug-id={id('label')}>{view.label || externalKindLabel(view.kind)}</span>
        <span>{externalKindLabel(view.kind)}</span>
        {lastSeen && <span data-debug-id={id('last-seen')}>· {lastSeen}</span>}
        {!attached && (
          <span data-debug-id={id('detached')} className="text-muted">
            · Detached ({DETACH_REASON_TEXT[view.detached_reason] || 'detached'})
          </span>
        )}
        <div className="ml-auto flex flex-wrap items-center gap-1">
          {view.conversation_url ? (
            <a data-debug-id={id('open-link')} href={view.conversation_url} target="_blank" rel="noopener noreferrer"
              className="rounded-md px-2 py-1 font-medium text-info hover:bg-surface-raised">
              Open conversation
            </a>
          ) : (
            <span data-debug-id={id('link-locked')} className="text-muted">
              {activeKey ? 'No usable link' : 'Unlock this device to open the link'}
            </span>
          )}
          {attached && !editing && (
            <Button size="sm" variant="ghost" data-debug-id={id('edit-btn')} disabled={busy} onClick={startEdit}>Edit link</Button>
          )}
          {attached && !confirmDetach && (
            <Button size="sm" variant="ghost" data-debug-id={id('detach-btn')} disabled={busy} onClick={() => setConfirmDetach(true)}>Detach</Button>
          )}
          {attached && confirmDetach && (
            <>
              <Button size="sm" variant="danger" data-debug-id={id('detach-confirm-btn')} disabled={busy} onClick={() => void detach()}>Detach session</Button>
              <Button size="sm" variant="ghost" data-debug-id={id('detach-cancel-btn')} disabled={busy} onClick={() => setConfirmDetach(false)}>Keep</Button>
            </>
          )}
        </div>
      </div>
      {attached && (
        <p className="mt-1" data-debug-id={id('pull-note')}>
          This agent works outside Heimdall. What you send waits in its inbox until it checks in.
        </p>
      )}
      {editing && (
        <form className="mt-2 flex flex-col gap-2 sm:flex-row sm:items-end" onSubmit={save} data-debug-id={id('edit-form')}>
          <label className="flex flex-1 flex-col gap-1">
            <span>Name</span>
            <Input value={label} onChange={setLabel} maxLength={200} data-debug-id={id('label-input')} aria-label="Session name" />
          </label>
          <label className="flex flex-[2] flex-col gap-1">
            <span>Conversation link</span>
            <Input type="url" value={url} onChange={setUrl} maxLength={2048} placeholder="https://claude.ai/code/..." data-debug-id={id('url-input')} aria-label="Conversation link" />
          </label>
          <div className="flex gap-1">
            <Button size="sm" variant="primary" type="submit" data-debug-id={id('save-btn')} loading={busy} disabled={busy}>Save</Button>
            <Button size="sm" variant="ghost" type="button" data-debug-id={id('cancel-btn')} disabled={busy} onClick={() => { setEditing(false); setActionError(''); }}>Cancel</Button>
          </div>
        </form>
      )}
      {actionError && <p role="alert" className="mt-1 text-danger" data-debug-id={id('error')}>{actionError}</p>}
    </div>
  );
}

export default ExternalAgentPanel;
