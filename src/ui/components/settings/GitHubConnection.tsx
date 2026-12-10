import React, { useCallback, useEffect, useState } from 'react';
import { Alert, Button, Panel, Text } from '@ui';
import {
  fetchGitHubStatus, gitHubConnectResult, startGitHubConnect, unlinkGitHubInstallation,
  type GitHubConnectResult, type GitHubStatus,
} from '../../api/endpoints/forge';
import { isElectronRuntime } from '../../services/notificationService';

const RESULT_TEXT: Record<GitHubConnectResult, { tone: 'success' | 'warning' | 'danger'; title: string; body: string }> = {
  connected: { tone: 'success', title: 'GitHub connected', body: 'Pull requests from task branches now update their chains.' },
  none: { tone: 'warning', title: 'No installation found', body: 'You signed in, but the app is not installed on any account you can see. Install it on your repos.' },
  failed: { tone: 'danger', title: 'Could not connect GitHub', body: 'GitHub did not confirm the connection. Try again.' },
  signin: { tone: 'warning', title: 'Sign in first', body: 'The browser GitHub returned to is not signed in to Ninjy. Sign in there, then connect again.' },
};

/** Settings > Integrations: connect GitHub so PR state follows GitHub, with no polling. */
export function GitHubConnection({ navigate }: { navigate?: (url: string) => void } = {}) {
  const [status, setStatus] = useState<GitHubStatus | null>(null);
  const [busy, setBusy] = useState('');
  const [error, setError] = useState('');
  const [result, setResult] = useState<GitHubConnectResult | null>(() => (typeof window === 'undefined' ? null : gitHubConnectResult(window.location.hash)));

  const load = useCallback(async () => {
    try { setStatus(await fetchGitHubStatus()); } catch { setStatus(null); }
  }, []);

  useEffect(() => {
    void load();
    // Back from GitHub in another window (desktop app): refresh on focus.
    const onFocus = () => { void load(); };
    window.addEventListener('focus', onFocus);
    return () => window.removeEventListener('focus', onFocus);
  }, [load]);

  useEffect(() => {
    // Drop ?github= from the address once read, so a reload doesn't show it again.
    if (!result || typeof window === 'undefined') return;
    const hash = window.location.hash;
    const q = hash.indexOf('?');
    if (q >= 0) window.history.replaceState(null, '', window.location.pathname + window.location.search + hash.slice(0, q));
  }, [result]);

  async function connect(mode: 'authorize' | 'install') {
    setBusy(mode); setError(''); setResult(null);
    try {
      const url = await startGitHubConnect(mode);
      // The desktop app finishes in the browser; the web app comes back here.
      if (navigate) navigate(url);
      else if (isElectronRuntime()) window.open(url, '_blank', 'noopener');
      else window.location.assign(url);
    } catch {
      setError('Could not start connecting GitHub. Try again.');
    } finally {
      setBusy('');
    }
  }

  async function unlink(id: number) {
    setBusy(`unlink-${id}`); setError('');
    try { await unlinkGitHubInstallation(id); await load(); }
    catch { setError('Could not disconnect. Try again.'); }
    finally { setBusy(''); }
  }

  if (!status) return null;
  const message = result ? RESULT_TEXT[result] : null;
  return <section className="space-y-3" data-debug-id="settings-github">
    <Text as="h2" role="heading">GitHub</Text>
    <Text as="p" role="body-sm">
      Connect GitHub so pull requests from task branches join their chains, and a merged pull request lands its tasks. GitHub tells Ninjy when a pull request changes; nothing polls it.
    </Text>
    {message ? <Alert tone={message.tone} title={message.title} data-debug-id="settings-github-result">{message.body}</Alert> : null}
    {!status.configured ? (
      <Panel data-debug-id="settings-github-unconfigured">
        <Text as="p" role="body-sm">GitHub is not set up on this hub yet. The hub's operator registers a GitHub App and sets its keys (see SELF_HOSTING.md, "GitHub connection").</Text>
      </Panel>
    ) : (
      <>
        {status.installations.map(inst => (
          <Panel key={inst.installationId} className="space-y-2" data-debug-id={`settings-github-installation-${inst.installationId}`}>
            <Text as="p" role="label">{inst.accountLogin || `Installation ${inst.installationId}`}</Text>
            <Text as="p" role="body-sm">
              {inst.accountType === 'Organization' ? 'Organization' : 'Personal account'} · {inst.repositorySelection === 'all' ? 'all repositories' : 'selected repositories'}
            </Text>
            <div className="flex flex-wrap gap-2">
              {inst.manageUrl ? (
                <Button data-debug-id={`settings-github-manage-${inst.installationId}`} variant="secondary"
                  onClick={() => window.open(inst.manageUrl, '_blank', 'noopener')}>Choose repositories</Button>
              ) : null}
              <Button data-debug-id={`settings-github-disconnect-${inst.installationId}`} variant="danger"
                loading={busy === `unlink-${inst.installationId}`} disabled={!!busy} onClick={() => unlink(inst.installationId)}>Disconnect</Button>
            </div>
          </Panel>
        ))}
        {!status.installations.length ? <Text as="p" role="body-sm" data-debug-id="settings-github-empty">Not connected.</Text> : null}
        <div className="flex flex-wrap gap-2">
          <Button data-debug-id="settings-github-connect" variant="primary" loading={busy === 'authorize'} disabled={!!busy}
            onClick={() => connect('authorize')}>{status.installations.length ? 'Refresh from GitHub' : 'Connect GitHub'}</Button>
          <Button data-debug-id="settings-github-install" variant="secondary" loading={busy === 'install'} disabled={!!busy}
            onClick={() => connect('install')}>Install on more repositories</Button>
        </div>
      </>
    )}
    {error ? <Alert tone="danger" title="GitHub unavailable" data-debug-id="settings-github-error">{error}</Alert> : null}
  </section>;
}
