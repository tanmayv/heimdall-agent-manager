import React, { useEffect, useState } from 'react';
import { Badge, Button, Link, Panel, ProgressBar, Text } from '@ui';
import { desktopCapabilities, type DesktopUpdateState } from '../../bridge/desktopBridge';

const reasons: Record<string, string> = {
  'package-managed': 'Update this installation using its package manager or official installer.',
  development: 'Development builds do not update themselves.',
  'read-only-install': 'Move Ninjy to a writable Applications folder or reinstall using the official installer.',
  'signing-unavailable': 'Automatic updates require a signed installation. Install the latest official signed release manually.',
  'unsupported-architecture': 'This architecture requires a manual update.',
  'missing-policy': 'This app predates authenticated automatic updates. Install the latest official release manually.',
  'invalid-policy': 'This installation cannot safely update itself. Reinstall the official release.',
  'invalid-feed': 'The packaged update configuration is invalid. Reinstall the official release.',
  'unsupported-distribution': 'Use the official installer to update this distribution.',
};

type UpdateOperation = 'check' | 'retry' | 'restartAndInstall';

export default function DesktopUpdatesPanel() {
  const capabilities = desktopCapabilities();
  const api = capabilities.desktopUpdates;
  const [state, setState] = useState<DesktopUpdateState | null>(null);
  const [message, setMessage] = useState('');
  // Which operation is running, so only its button shows a spinner.
  const [pending, setPending] = useState<UpdateOperation | null>(null);
  useEffect(() => {
    if (!api) return;
    let active = true;
    let events = 0;
    const accept = (next: DesktopUpdateState) => { if (active && next?.schemaVersion === 1) setState(next); };
    const unsubscribe = api.onState(next => { events++; accept(next); });
    const initial = events;
    void api.getState().then(next => { if (events === initial) accept(next); }).catch(() => { if (active) setMessage('Could not read the update status. Reopen Settings or use the app menu.'); });
    return () => { active = false; unsubscribe(); };
  }, [api]);
  async function run(operation: UpdateOperation) {
    if (!api || pending) return;
    setPending(operation); setMessage('');
    try {
      const result = await api[operation]();
      if ('error' in result && result.error) setMessage(result.error);
    } catch { setMessage('Could not update. Try again or use the official installer.'); }
    finally { setPending(null); }
  }
  const busy = pending !== null || ['checking', 'available', 'downloading', 'preparing-restart'].includes(state?.phase || '');
  // The settings modal owns the page title and description.
  return <Panel data-debug-id="desktop-updates-panel" className="space-y-3">
    <div className="flex flex-wrap items-baseline justify-between gap-2">
      <div className="min-w-0">
        <Text as="p" role="title">Desktop app</Text>
        {state?.currentVersion ? <Text as="p" role="body-sm" tone="muted" data-debug-id="desktop-updates-current-version">Version {state.currentVersion}</Text> : null}
      </div>
      <Badge>Stable channel</Badge>
    </div>
    <div role="status" aria-live="polite" data-debug-id="desktop-updates-status">
      <Text as="p" role="body">
        {message || (!capabilities.desktop ? 'You are using the browser. Update the installed desktop app separately.'
          : !api ? 'This app needs a manual upgrade before it can manage automatic updates.'
          : state?.phase === 'disabled' ? reasons[state.reason] || 'Use the official installer to update this installation.'
          : state?.message || 'Loading app update status…')}
      </Text>
    </div>
    {state?.lastCheckedAt && <Text as="p" role="body-sm" tone="muted">Last checked {new Date(state.lastCheckedAt).toLocaleString()}</Text>}
    {state?.phase === 'downloading' && <div data-debug-id="desktop-updates-progress"><ProgressBar label="Downloading Ninjy update" value={state.percent ?? undefined} /></div>}
    <Text as="p" role="body-sm" tone="muted">Updating replaces the app only. Your bridges and running agents keep going.</Text>
    {api && state?.supported && <div className="flex flex-wrap gap-2">
      {state.phase === 'downloaded' ? <>
        <Button variant="primary" data-debug-id="desktop-updates-restart" loading={pending === 'restartAndInstall'} disabled={busy} onClick={() => void run('restartAndInstall')}>Restart to update</Button>
        <Button variant="ghost" data-debug-id="desktop-updates-later" disabled={busy} onClick={() => setMessage('You can keep using Ninjy. Restart to update when you are ready.')}>Later</Button>
      </> : null}
      <Button variant="secondary" data-debug-id="desktop-updates-check" loading={pending === 'check'}disabled={busy || state.phase === 'downloaded'} onClick={() => void run('check')}>Check for updates</Button>
      {state.retryable && <Button variant="secondary" data-debug-id="desktop-updates-retry" loading={pending === 'retry'} disabled={busy} onClick={() => void run('retry')}>Try again</Button>}
    </div>}
    <Text as="p" role="body-sm">
      <Link variant="inline" data-debug-id="desktop-updates-release-link" href="https://github.com/tanmayv/heimdall-agent-manager/releases" target="_blank" rel="noreferrer">Official releases and manual installers</Link>
    </Text>
  </Panel>;
}
