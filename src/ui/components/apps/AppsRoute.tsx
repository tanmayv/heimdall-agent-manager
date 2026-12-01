/** `/apps` and `/apps/<id or slug>[/<tab>]`. Nothing is mounted or fetched unless the experiment is on. */
import { AppDetailPage } from './AppDetailPage';
import { appsUnavailableMessage } from './appsExperiment';
import { AppsListPage } from './AppsListPage';
import { APPS_ROUTE, parseAppRoute } from './appsModel';
import { EXPERIMENTAL_SETTINGS_HREF } from '../chat/projectVcsExperiment';
import { Link, Panel, Text } from './ui';
import './apps.css';
import { useAppsAccess } from './useApps';

export default function AppsRoute({ path }: { path: string }) {
  const access = useAppsAccess();
  if (access !== 'enabled') {
    return (
      <Panel role="status" data-debug-id={`apps-unavailable-${access}`} className="apps-scope w-full">
        <div className="flex flex-col items-start gap-2">
          <Text tone="muted">{appsUnavailableMessage(access)}</Text>
          {access === 'loading' ? null : <Link href={EXPERIMENTAL_SETTINGS_HREF} data-debug-id="apps-unavailable-settings-link">Open Experimental settings</Link>}
        </div>
      </Panel>
    );
  }
  if (path === APPS_ROUTE || path === `${APPS_ROUTE}/`) return <AppsListPage />;
  const { ref, tab } = parseAppRoute(path);
  return <AppDetailPage key={ref} appRef={ref} tab={tab} />;
}
