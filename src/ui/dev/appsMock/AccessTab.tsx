/** Share & access: who can open it, who has it open now, and what happened. */
import { Button, EmptyState, Panel, StatusPill, Text } from '../../components/apps/ui';
import { linkState, SHARE_MODE_LABEL } from './access';
import { ago } from './bits';
import { useApps } from './context';
import type { App } from './types';

export function AccessTab({ app }: { app: App }) {
  const { state, dispatch, openShare } = useApps();
  if (app.kind === 'script') {
    return <EmptyState icon="lock" title="Scripts cannot be shared" description="Sharing lets someone open an app. A script has no page to open, so it stays private to you in this version." />;
  }
  const open = app.sessions.filter((s) => !s.ended);
  const links = app.share.links.filter((l) => linkState(l, state.now) === 'active');
  const { mode } = app.share;
  return (
    <div className="flex flex-col gap-4">
      <Panel title="Who has access" actions={<Button variant="secondary" size="sm" onClick={() => openShare(app)}>Change sharing</Button>}>
        <ul className="m-0 flex list-none flex-col divide-y divide-subtle p-0">
          <li className="flex flex-wrap items-center justify-between gap-2 pb-3">
            <Text role="body">You, the owner</Text>
            <Text role="body-sm" tone="muted">{SHARE_MODE_LABEL[mode]}</Text>
          </li>
          {mode === 'public' ? <li className="py-3"><Text role="body">Anyone with the address</Text></li> : null}
          {mode === 'link' ? (
            <li className="py-3"><Text role="body">{links.length === 1 ? '1 active link' : `${links.length} active links`}</Text></li>
          ) : null}
          {app.share.grants.map((g) => (
            <li key={g.id} className="flex flex-wrap items-center justify-between gap-2 py-3 last:pb-0" data-debug-id={`apps-access-${g.userId ?? g.id}`}>
              <div className="min-w-0 flex-1 basis-40">
                <Text as="p" role="body" className="m-0 break-all">{g.label}</Text>
                <Text as="p" role="body-sm" tone="muted" className="m-0">
                  {mode === 'private' ? 'Paused while the app is private. ' : ''}
                  {g.userId ? (g.lastOpenedAt ? `Last opened ${ago(g.lastOpenedAt, state.now)}` : 'Never opened') : 'Invited, not signed in yet'}
                </Text>
              </div>
              <Button variant="danger" size="sm" onClick={() => dispatch({ type: 'ungrant', appId: app.id, grantId: g.id })} aria-label={`Revoke access for ${g.label}`}>Revoke</Button>
            </li>
          ))}
        </ul>
      </Panel>
      <Panel title="Open sessions">
        {open.length === 0 ? <Text role="body-sm" tone="muted">Nobody has it open.</Text> : (
          <ul className="m-0 flex list-none flex-col divide-y divide-subtle p-0">
            {open.map((s) => (
              <li key={s.id} className="flex flex-wrap items-center justify-between gap-2 py-3 first:pt-0 last:pb-0" data-debug-id={`apps-session-${s.viewer}`}>
                <div className="flex min-w-0 flex-1 basis-40 flex-wrap items-center gap-2">
                  <Text role="body">{s.label}</Text>
                  <StatusPill tone="success">Open</StatusPill>
                  <Text role="body-sm" tone="muted">since {ago(s.openedAt, state.now)}{s.linkToken ? ', by link' : ''}</Text>
                </div>
                <Button variant="secondary" size="sm" onClick={() => dispatch({ type: 'session-end', appId: app.id, sessionId: s.id })} aria-label={`End session of ${s.label}`}>End session</Button>
              </li>
            ))}
          </ul>
        )}
        <Text as="p" role="body-sm" tone="muted" className="mb-0 mt-3">Revoking access ends that person&apos;s session. Ending a session alone does not stop them from opening the app again.</Text>
      </Panel>
      <Panel title="Activity">
        {app.activity.length === 0 ? <Text role="body-sm" tone="muted">Nothing yet.</Text> : (
          <ul className="m-0 flex list-none flex-col gap-2 p-0">
            {app.activity.map((a) => (
              <li key={a.id} className="flex flex-wrap justify-between gap-x-3 text-body">
                <span>{a.who} {a.what}</span>
                <span className="text-body-sm text-muted">{ago(a.at, state.now)}</span>
              </li>
            ))}
          </ul>
        )}
      </Panel>
    </div>
  );
}
