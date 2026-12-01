/** What a person sees at an app's URL, as each kind of visitor. */
import { useEffect, useState, type FormEvent, type ReactNode } from 'react';
import { Badge, Button, Checkbox, EmptyState, FormField, Input, Panel, Text, type IconName } from '../../components/apps/ui';
import { Notice } from '../../components/apps/Notice';
import { latestSession, resolveVisit, VIEWER_LABEL } from './access';
import { useApps } from './context';
import { APPS_DOMAIN } from './seed';
import type { App, VisitPage } from './types';

function Frame({ address, children }: { address: string; children: ReactNode }) {
  return (
    <div className="mx-auto flex w-full max-w-4xl flex-col gap-3 p-4">
      <div className="flex min-w-0 items-center gap-2 rounded-[var(--radius-md)] border border-subtle bg-canvas px-3 py-2">
        <Badge>Mock address</Badge>
        <span className="min-w-0 flex-1 truncate font-mono text-code-sm text-muted">{address}</span>
      </div>
      {children}
    </div>
  );
}

const PAGES: Record<Exclude<VisitPage, 'opened'>, { icon: IconName; title: string; description: string }> = {
  'sign-in': { icon: 'lock', title: 'Sign in to continue', description: 'This app is shared with specific people. Sign in to Ninjy to see if you are one of them.' },
  'no-access': { icon: 'lock', title: 'You do not have access', description: 'Ask the person who runs this app to share it with your account.' },
  stopped: { icon: 'pause', title: 'This app is stopped', description: 'Visiting does not start it. Try again after the owner starts it.' },
  'link-expired': { icon: 'clock', title: 'This link has expired', description: 'Ask the person who sent it for a new link.' },
  'link-revoked': { icon: 'close', title: 'This link no longer works', description: 'The owner turned it off. Ask for a new link.' },
  'session-ended': { icon: 'info', title: 'Your session was ended', description: 'The owner closed it. You still have access and can open the app again.' },
  'no-page': { icon: 'terminal', title: 'Nothing to open', description: 'This is a script. It runs, exits and has no page.' },
};

const RECIPES = [
  { title: 'Barley soup', time: '45 min', with: 'barley, carrot, thyme' },
  { title: 'Squash curry', time: '35 min', with: 'squash, coconut, ginger' },
  { title: 'Apple crumble', time: '1 h', with: 'apple, oats, cinnamon' },
  { title: 'Flat bread', time: '25 min', with: 'flour, yoghurt, salt' },
];

function RecipeBoxPage() {
  const [query, setQuery] = useState('');
  const hits = RECIPES.filter((r) => `${r.title} ${r.with}`.toLowerCase().includes(query.trim().toLowerCase()));
  return (
    <Panel padding="lg">
      <div className="flex flex-col gap-4">
        <Text as="h1" role="display" className="m-0">Recipe Box</Text>
        <FormField label="Search by name or ingredient"><Input type="search" value={query} onChange={setQuery} width="full" /></FormField>
        {hits.length === 0 ? <Text tone="muted">No recipes match.</Text> : (
          <ul className="m-0 grid list-none grid-cols-1 gap-3 p-0 sm:grid-cols-2">
            {hits.map((r) => (
              <li key={r.title} className="rounded-[var(--radius-lg)] border border-subtle bg-surface p-4">
                <Text as="h2" role="title" className="m-0">{r.title}</Text>
                <Text as="p" role="body-sm" tone="muted" className="m-0">{r.time}, with {r.with}</Text>
              </li>
            ))}
          </ul>
        )}
      </div>
    </Panel>
  );
}

function TeamTasksPage({ app }: { app: App }) {
  const { state, dispatch, viewer } = useApps();
  const [title, setTitle] = useState('');
  const down = app.processes.some((p) => !p.exposed && p.state !== 'running');
  const who = viewer === 'owner' ? 'You' : viewer === 'signed-out' ? 'Guest' : VIEWER_LABEL[viewer];
  const add = (e: FormEvent) => {
    e.preventDefault();
    if (!title.trim()) return;
    dispatch({ type: 'task-add', title: title.trim(), who });
    setTitle('');
  };
  return (
    <Panel padding="lg">
      <div className="flex flex-col gap-4">
        <div className="flex flex-wrap items-baseline justify-between gap-2">
          <Text as="h1" role="display" className="m-0">Team Tasks</Text>
          <Text role="body-sm" tone="muted">{viewer === 'signed-out' ? 'Not signed in' : `Signed in as ${who}`}</Text>
        </div>
        {down ? <Notice tone="danger">Tasks could not be loaded. The server behind this page is not reachable.</Notice> : (
          <>
            <ul className="m-0 flex list-none flex-col divide-y divide-subtle p-0">
              {state.tasks.map((t) => (
                <li key={t.id} className="flex items-center justify-between gap-3 py-2">
                  <Checkbox checked={t.done} onChange={() => dispatch({ type: 'task-toggle', id: t.id })} label={<span className={t.done ? 'text-muted line-through' : ''}>{t.title}</span>} />
                  <Text role="body-sm" tone="muted">{t.who}</Text>
                </li>
              ))}
            </ul>
            <form onSubmit={add} className="flex items-end gap-2">
              <FormField label="New task" className="flex-1"><Input value={title} onChange={setTitle} width="full" /></FormField>
              <Button type="submit" variant="primary" disabled={!title.trim()}>Add</Button>
            </form>
          </>
        )}
      </div>
    </Panel>
  );
}

function leave(app: App, owner: boolean) {
  location.hash = owner ? `#/apps/${app.id}` : '#/apps';
}

export function VisitorPage({ appId, linkToken }: { appId: string; linkToken?: string }) {
  const { state, dispatch, viewer, viewAs } = useApps();
  const app = state.apps.find((a) => a.id === appId);
  const page: VisitPage = app ? resolveVisit(app, viewer, linkToken, state.now) : viewer === 'signed-out' ? 'sign-in' : 'no-access';
  useEffect(() => {
    if (page === 'opened') dispatch({ type: 'session-open', appId, viewer, linkToken });
  }, [page, appId, viewer, linkToken, dispatch]);

  const address = `https://${app?.urlLabel || appId}.${APPS_DOMAIN}/${linkToken ? '?k=…' : ''}`;
  const owner = viewer === 'owner';
  if (app && page === 'opened') {
    return (
      <Frame address={address}>
        <div data-debug-id="apps-visit-opened" className="flex flex-col gap-3">
          {app.id === 'recipe-box' ? <RecipeBoxPage /> : <TeamTasksPage app={app} />}
          <div>
            <Button variant="ghost" size="sm" onClick={() => { dispatch({ type: 'session-close', appId: app.id, viewer }); leave(app, owner); }}>Demo: close this page</Button>
          </div>
        </div>
      </Frame>
    );
  }
  const copy = owner && !app
    ? { icon: 'info' as const, title: 'This app was removed', description: 'It is no longer in your list, so its address opens nothing.' }
    : PAGES[page as Exclude<VisitPage, 'opened'>];
  const cutOff = app && page !== 'stopped' && page !== 'session-ended' && latestSession(app, viewer)?.ended === 'revoked';
  return (
    <Frame address={address}>
      <div data-debug-id={`apps-visit-${page}`} className="py-8">
        <EmptyState
          variant="page"
          icon={copy.icon}
          title={<Text as="h1" role="display" className="m-0">{copy.title}</Text>}
          description={copy.description}
        >
          {cutOff ? <Notice tone="info">Your open session ended because access was removed.</Notice> : null}
          <div className="flex flex-wrap justify-center gap-2">
            {page === 'sign-in' ? (
              <>
                <Button variant="primary" onClick={() => viewAs('asha', `#/visit/${appId}`)}>Demo: sign in as Asha</Button>
                <Button variant="secondary" onClick={() => viewAs('ben', `#/visit/${appId}`)}>Demo: sign in as Ben</Button>
              </>
            ) : null}
            {app && page === 'session-ended' ? <Button variant="primary" onClick={() => dispatch({ type: 'session-close', appId: app.id, viewer })}>Open again</Button> : null}
            {app && owner ? <Button variant="secondary" onClick={() => leave(app, true)}>{page === 'no-page' ? 'Go to the script' : 'Go to app details'}</Button> : null}
            {(owner && !app) || (!owner && viewer !== 'signed-out') ? <Button variant="ghost" onClick={() => { location.hash = '#/apps'; }}>Back to my apps</Button> : null}
          </div>
        </EmptyState>
      </div>
    </Frame>
  );
}
