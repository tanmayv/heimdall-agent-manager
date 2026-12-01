/**
 * DEV-ONLY Apps & Scripts mock (REQ-MOCK-1..6), served by Vite at `apps-demo.html`.
 * ---------------------------------------------------------------------------
 * A clickable mock of the Apps UI with three simulated examples: Recipe Box (frontend
 * only), Team Tasks (frontend, backend and database on two machines) and Photo Resize
 * (a script). There is no backend: state is in memory, every action is simulated, and a
 * reload starts over. appsDemoGuard.ts refuses all network calls.
 *
 * BUILD for a Heimdall preview (Vite dev mode does not work under a path prefix):
 *   npm run build:apps-demo      -> dist-apps-demo/index.html, relative asset URLs
 *   then serve that folder with any static server.
 *
 * Routes are hashes: #/apps, #/apps/<id>/<tab>, #/visit/<id>?link=<token>, #/sampler.
 * "View as" switches between the owner, Asha, Ben and a signed-out visitor; each viewer
 * keeps their own page, as if on their own device.
 *
 * URL presets (query string, before the hash):
 *   ?theme=light|dark
 *   ?view=owner|asha|ben|signed-out
 *   ?app=<id>&state=stopped|starting|running|degraded|failed|stopping
 *                       default app team-tasks; starting and stopping are held still
 *   ?visit=opened|sign-in|no-access|stopped|link-expired|link-revoked
 *   ?empty=1            empty Apps list
 *   ?share=<id>         open with that app's Share dialog
 * The same states are under "Demo controls".
 *
 * Not shipped: vite.config.js has no `rollupOptions.input`, so `vite build` emits only
 * index.html; tailwind.config.js also keeps these files' classes out of its CSS. The
 * real pages are in src/ui/components/apps; this mock only borrows their small parts.
 */
import './appsDemoGuard';
import { StrictMode, useCallback, useEffect, useMemo, useReducer, useRef, useState } from 'react';
import ReactDOM from 'react-dom/client';
import { Button, Menu, Select, Text } from '../components/apps/ui';
import { AppDetailPage, AppsListPage, AppsProvider, SamplerPage, ShareDialog, VisitorPage } from './appsMock';
import { VIEWER_LABEL } from './appsMock/access';
import { seedState } from './appsMock/seed';
import { reduce, visitTarget, type SimulatedVisit } from './appsMock/store';
import type { App, AppsState, AppStatus, ViewerId } from './appsMock/types';
import { applyThemeToDocument } from '../store/themeSlice';
import { getTheme } from '../theme/registry';
import { installAppViewportHeightSync } from '../utils/appViewportHeight';
import '../styles.css';

const DARK_THEME_ID = 'default-dark';
const LIGHT_THEME_ID = 'catppuccin-latte';
const TICK_MS = 300;
const STATUSES: AppStatus[] = ['stopped', 'starting', 'running', 'degraded', 'failed', 'stopping'];
const VISITS: Array<[SimulatedVisit, string]> = [
  ['opened', 'App open (Asha)'],
  ['sign-in', 'Sign-in required'],
  ['no-access', 'No access (Ben)'],
  ['stopped', 'App stopped (Asha)'],
  ['link-expired', 'Link expired'],
  ['link-revoked', 'Link revoked'],
];

const PRESETS = new URLSearchParams(location.search);

function initialState(): AppsState {
  let state = seedState(Date.now());
  const status = PRESETS.get('state') as AppStatus | null;
  if (status && STATUSES.includes(status)) state = reduce(state, { type: 'force-status', appId: PRESETS.get('app') ?? 'team-tasks', status });
  const visit = VISITS.find(([id]) => id === PRESETS.get('visit'))?.[0];
  if (visit) state = reduce(state, { type: 'simulate-visit', page: visit });
  if (PRESETS.get('empty') === '1') state = reduce(state, { type: 'empty', empty: true });
  return state;
}

function initialPlace(): { viewer: ViewerId; hash: string } {
  const visit = VISITS.find(([id]) => id === PRESETS.get('visit'))?.[0];
  if (visit) return visitTarget(visit);
  const view = PRESETS.get('view') as ViewerId | null;
  const app = PRESETS.get('app') ?? (PRESETS.has('state') ? 'team-tasks' : null);
  return {
    viewer: view && view in VIEWER_LABEL ? view : 'owner',
    hash: location.hash || (app ? `#/apps/${app}` : '#/apps'),
  };
}

interface Route { page: string; id?: string; tab?: string; link?: string }

function parseHash(hash: string): Route {
  const [path, query] = hash.replace(/^#\/?/, '').split('?');
  const [page = 'apps', id, tab] = path.split('/');
  return { page, id, tab, link: new URLSearchParams(query).get('link') ?? undefined };
}

function useHash(): string {
  const [hash, setHash] = useState(location.hash);
  useEffect(() => {
    const sync = () => setHash(location.hash);
    window.addEventListener('hashchange', sync);
    return () => window.removeEventListener('hashchange', sync);
  }, []);
  return hash;
}

function AppsDemo({ place }: { place: { viewer: ViewerId; hash: string } }) {
  const [state, dispatch] = useReducer(reduce, undefined, initialState);
  const [viewer, setViewer] = useState(place.viewer);
  const [shareId, setShareId] = useState<string | null>(PRESETS.get('share'));
  const [toastText, setToastText] = useState('');
  const [appearance, setAppearance] = useState(() => getTheme(document.documentElement.dataset.theme).appearance);
  const hash = useHash();
  const route = parseHash(hash);
  const places = useRef<Partial<Record<ViewerId, string>>>({});
  const scroller = useRef<HTMLElement>(null);

  useEffect(() => {
    const id = setInterval(() => dispatch({ type: 'tick', now: Date.now() }), TICK_MS);
    return () => clearInterval(id);
  }, []);
  useEffect(() => {
    if (!toastText) return undefined;
    const id = setTimeout(() => setToastText(''), 3_500);
    return () => clearTimeout(id);
  }, [toastText]);
  const screen = `${viewer}/${route.page}/${route.id ?? ''}`;
  useEffect(() => { scroller.current?.scrollTo?.(0, 0); }, [screen]);

  const viewAs = useCallback((next: ViewerId, to?: string) => {
    places.current[viewer] = location.hash;
    setViewer(next);
    setShareId(null);
    location.hash = to ?? places.current[next] ?? '#/apps';
  }, [viewer]);
  const openShare = useCallback((app: App) => setShareId(app.id), []);

  const context = useMemo(
    () => ({ state, dispatch, viewer, viewAs, toast: setToastText, openShare }),
    [state, viewer, viewAs, openShare],
  );

  const app = state.apps.find((a) => a.id === route.id);
  const shareApp = viewer === 'owner' ? state.apps.find((a) => a.id === shareId) : undefined;
  const simulated = state.apps.find((a) => a.kind === 'app' && a.id === route.id) ?? state.apps.find((a) => a.id === 'team-tasks');
  const dark = appearance === 'dark';

  // Detail pages are the owner's. Anyone else is shown their own list, never the page.
  let page = <AppsListPage />;
  if (route.page === 'visit') page = <VisitorPage key={`${viewer}-${route.id}`} appId={route.id ?? ''} linkToken={route.link} />;
  else if (route.page === 'sampler' && viewer === 'owner') page = <SamplerPage />;
  else if (route.page === 'apps' && app && viewer === 'owner' && !state.showEmpty) page = <AppDetailPage key={app.id} app={app} tab={route.tab} />;

  return (
    <AppsProvider value={context}>
      <div className="flex h-full min-h-0 flex-col bg-surface text-primary">
        <header className="flex flex-wrap items-center gap-2 border-b border-subtle bg-canvas px-4 py-2" data-debug-id="apps-demo-bar">
          <Text role="overline" tone="muted">Mock</Text>
          <Select
            aria-label="View as"
            size="sm"
            value={viewer}
            onChange={(v) => viewAs(v as ViewerId)}
            options={(Object.keys(VIEWER_LABEL) as ViewerId[]).map((id) => ({ value: id, label: VIEWER_LABEL[id], text: VIEWER_LABEL[id] }))}
            data-debug-id="apps-demo-view-as"
          />
          <div className="ml-auto flex items-center gap-2">
            {state.paused ? <Button size="sm" variant="secondary" onClick={() => dispatch({ type: 'pause', paused: false })}>Resume</Button> : null}
            <Menu
              align="end"
              label="Demo controls"
              width={280}
              trigger={<Button size="sm" variant="ghost" data-debug-id="apps-demo-controls">Demo controls</Button>}
            >
              <div className="max-h-[70vh] overflow-y-auto">
                {simulated ? (
                  <>
                    <Menu.Label>{simulated.name} is</Menu.Label>
                    {STATUSES.map((status) => (
                      <Menu.RadioItem key={status} checked={simulated.status === status} onClick={() => dispatch({ type: 'force-status', appId: simulated.id, status })}>
                        {status[0].toUpperCase() + status.slice(1)}
                      </Menu.RadioItem>
                    ))}
                    <Menu.CheckboxItem checked={Boolean(simulated.failNextStart)} onClick={() => dispatch({ type: 'fail-next-start', appId: simulated.id, fail: !simulated.failNextStart })}>Fail the next start</Menu.CheckboxItem>
                    <Menu.Separator />
                  </>
                ) : null}
                <Menu.Label>Machines</Menu.Label>
                {state.machines.map((m) => (
                  <Menu.CheckboxItem key={m.name} checked={m.online} onClick={() => dispatch({ type: 'machine', name: m.name, online: !m.online })}>{m.name} online</Menu.CheckboxItem>
                ))}
                <Menu.Separator />
                <Menu.Label>Visitor pages</Menu.Label>
                {VISITS.map(([id, label]) => (
                  <Menu.Item key={id} onClick={() => { dispatch({ type: 'simulate-visit', page: id }); const to = visitTarget(id); viewAs(to.viewer, to.hash); }}>{label}</Menu.Item>
                ))}
                <Menu.Separator />
                <Menu.CheckboxItem checked={state.showEmpty} onClick={() => dispatch({ type: 'empty', empty: !state.showEmpty })}>Empty Apps list</Menu.CheckboxItem>
                <Menu.CheckboxItem checked={state.paused} onClick={() => dispatch({ type: 'pause', paused: !state.paused })}>Hold still</Menu.CheckboxItem>
                <Menu.Item onClick={() => viewAs('owner', '#/sampler')}>Field sampler</Menu.Item>
                <Menu.Item onClick={() => { dispatch({ type: 'reset' }); places.current = {}; viewAs('owner', '#/apps'); }}>Reset everything</Menu.Item>
              </div>
            </Menu>
            <Button
              size="sm"
              variant="ghost"
              data-debug-id="apps-demo-theme"
              onClick={() => {
                // Not persisted: this page must not change the app's saved theme.
                applyThemeToDocument(dark ? LIGHT_THEME_ID : DARK_THEME_ID);
                setAppearance(dark ? 'light' : 'dark');
              }}
            >
              {dark ? 'Light' : 'Dark'}
            </Button>
          </div>
        </header>
        <main ref={scroller} className="min-h-0 flex-1 overflow-y-auto overflow-x-hidden">{page}</main>
      </div>
      <div role="status" aria-live="polite" className="pointer-events-none fixed inset-x-0 bottom-4 z-toast flex justify-center px-4" data-debug-id="apps-demo-toast">
        {toastText ? <span className="rounded-[var(--radius-lg)] border border-subtle bg-surface-raised px-4 py-2 text-body-sm text-primary shadow-overlay">{toastText}</span> : null}
      </div>
      {shareApp ? <ShareDialog key={shareApp.id} app={shareApp} onClose={() => setShareId(null)} /> : null}
    </AppsProvider>
  );
}

const presetTheme = PRESETS.get('theme');
applyThemeToDocument(presetTheme === 'light' ? LIGHT_THEME_ID : DARK_THEME_ID);
installAppViewportHeightSync(window as never);
const place = initialPlace();
if (location.hash !== place.hash) history.replaceState(null, '', place.hash);

ReactDOM.createRoot(document.getElementById('root')!).render(
  <StrictMode><AppsDemo place={place} /></StrictMode>,
);
