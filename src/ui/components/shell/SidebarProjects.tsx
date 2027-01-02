import { useEffect, useMemo, useState } from 'react';
import { useDispatch } from 'react-redux';
import { Icon, IconButton } from '@ui';
import { heimdallApi } from '../../api/heimdallApi';
import { useListProjectsQuery, type Project } from '../../api/endpoints/projects';
import { fetchChainIndicators } from '../../api/endpoints/chainIndicators';
import { subscribeChainListChange } from '../../api/chainActivityEvents';
import type { SidebarChainQuery } from '../../api/endpoints/tasks';
import { buildRouteHash } from '../../utils/appLocation';
import { navigateToHash } from '../../utils/conversationUrl';
import { chainConversationRoute } from '../../utils/paneTarget';
import { useAuthUser } from '../auth/AuthUserContext';
import { VaultText } from '../vault/VaultText';
import { NewProjectModal } from '../projects/NewProjectModal';
import { startProjectCoordinator } from '../projects/newProject';
import { useChainGroups } from '../projects/useChainGroups';
import { newProjectCoordinatorSearch, projectStatus, sidebarProjects, type ProjectChainRow } from '../projects/projectChains';

const OPEN_BY_PROJECT: SidebarChainQuery = { mode: 'project', filters: ['open'], projects: [] };
/** Projects without a coordinator shown before "Show N more". */
export const QUIET_PROJECT_LIMIT = 4;

export interface SidebarProjectsProps {
  currentPath: string;
  mobile?: boolean;
  onNavigate?: () => void;
}

/** The sidebar's projects, from the cache every other project list shares. */
export function useSidebarProjects(): Project[] {
  const { data } = useListProjectsQuery({ allPages: true });
  return useMemo(() => sidebarProjects(data?.projects || []), [data?.projects]);
}

/**
 * The projects in the navigation rail: pick one to talk to its coordinator. A
 * project without one opens the launcher set to start it.
 */
export function SidebarProjects({ currentPath, mobile = false, onNavigate }: SidebarProjectsProps) {
  const dispatch = useDispatch<any>();
  const accountId = useAuthUser()?.user_id ?? '';
  const projects = useSidebarProjects();
  const [showAll, setShowAll] = useState(false);
  const [creating, setCreating] = useState(false);
  const { groups, indicatorsOf, status } = useChainGroups(OPEN_BY_PROJECT, { enabled: projects.length > 0, perGroup: 20, accountId });
  const byProject = useMemo(() => new Map(groups.map(group => [group.key.slice('project:'.length), group])), [groups]);

  // A home chain that ended, or got another coordinator, changes its project.
  const homeIds = useMemo(() => projects.map(p => p.coordinator_chain_id || '').filter(Boolean), [projects]);
  const homeKey = homeIds.join(',');
  useEffect(() => subscribeChainListChange(chainId => {
    if (homeKey.split(',').includes(chainId)) dispatch(heimdallApi.util.invalidateTags([{ type: 'Projects', id: 'LIST' }]));
  }), [dispatch, homeKey]);

  // The coordinator's unread sits on the home chain, which can be older than the
  // listed page: ask for those once.
  const [homeUnread, setHomeUnread] = useState(() => new Map<string, number>());
  const unlisted = status === 'ready'
    ? homeIds.filter(id => !groups.some(group => group.items.some(chain => chain.chainId === id))).join(',') : '';
  useEffect(() => {
    if (!unlisted) return;
    const controller = new AbortController();
    void fetchChainIndicators(unlisted.split(','), controller.signal)
      .then(rows => { if (!controller.signal.aborted) setHomeUnread(new Map(rows.map(row => [row.chainId, row.unread]))); })
      .catch(() => undefined);
    return () => controller.abort();
  }, [unlisted]);

  if (!projects.length) return null;
  const open = (event: React.MouseEvent<HTMLAnchorElement>, hash: string) => {
    if (event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    event.preventDefault();
    navigateToHash(hash);
    onNavigate?.();
  };
  const led = projects.filter(p => p.coordinator_chain_id).length;
  const limit = led + QUIET_PROJECT_LIMIT;
  const shown = showAll ? projects : projects.slice(0, limit);
  return (
    <section aria-label="Projects" data-debug-id="sidebar-projects" className="mt-3 min-w-0 border-t border-subtle pt-2">
      <div className="flex min-h-8 items-center justify-between gap-2 px-1.5">
        <h2 className="text-[11px] font-medium text-muted">Projects</h2>
        <IconButton icon="plus" size={mobile ? 'md' : 'sm'} label="New project" data-debug-id="sidebar-project-new" className="text-muted"
          onClick={() => setCreating(true)} />
      </div>
      <NewProjectModal open={creating} onOpenChange={setCreating} onCreated={start => {
        setCreating(false);
        startProjectCoordinator(start);
        onNavigate?.();
      }} />
      <ul aria-label="Projects" className="space-y-px">
        {shown.map(project => {
          const id = project.project_id;
          const home = project.coordinator_chain_id || '';
          const group = byProject.get(id);
          const rows: ProjectChainRow[] = (group?.items ?? []).map(chain => ({ chain, indicators: indicatorsOf(chain) }));
          const line = projectStatus(project, rows, group && group.total > group.items.length ? group.summary?.needsYou : 0);
          const unread = home ? rows.find(row => row.chain.chainId === home)?.indicators?.unread ?? homeUnread.get(home) ?? 0 : 0;
          const route = home ? chainConversationRoute(home) : '/new';
          const hash = buildRouteHash(route, home ? '' : newProjectCoordinatorSearch(id));
          const current = Boolean(home) && (currentPath === route
            || currentPath === `/conversations/${encodeURIComponent(project.coordinator_agent_instance_id || '')}`);
          return (
            <li key={id}>
              <a href={hash} onClick={event => open(event, hash)} data-debug-id={`sidebar-project-row-${id}`}
                aria-current={current ? 'page' : undefined}
                title={home ? 'Open the project coordinator' : 'Start a coordinator for this project'}
                className={`flex min-h-11 min-w-0 items-center gap-2 rounded-lg px-1.5 py-1 hover:bg-neutral-soft focus-visible:outline focus-visible:outline-2 focus-visible:-outline-offset-2 focus-visible:outline-accent ${current ? 'bg-neutral-soft' : ''}`}>
                <span className="min-w-0 flex-1">
                  <span data-debug-id={`sidebar-project-name-${id}`}
                    className={`block truncate text-[13px] leading-[18px] text-primary ${current || unread ? 'font-semibold' : ''}`}>
                    <VaultText value={project.name} fallback={id} />
                  </span>
                  <span data-debug-id={`sidebar-project-status-${id}`} className={`block truncate text-[11px] leading-4 ${line.tone}`}>{line.text}</span>
                </span>
                {unread ? (
                  <span data-debug-id={`sidebar-project-unread-${id}`} aria-label={`${unread} unread`}
                    className="inline-flex h-4 min-w-4 shrink-0 items-center justify-center rounded-full bg-accent px-1 text-[11px] font-medium leading-none text-accent-fg tabular-nums">
                    {unread > 99 ? '99+' : unread}
                  </span>
                ) : null}
              </a>
            </li>
          );
        })}
      </ul>
      {projects.length > limit ? (
        <button type="button" data-debug-id="sidebar-projects-toggle" aria-expanded={showAll} onClick={() => setShowAll(value => !value)}
          className="flex min-h-11 w-full items-center gap-1 rounded-lg px-1.5 text-left text-[11px] text-muted hover:bg-neutral-soft hover:text-primary md:min-h-7">
          <Icon name={showAll ? 'chevron-up' : 'chevron-down'} size={12} />
          {showAll ? 'Show fewer projects' : `Show ${projects.length - limit} more`}
        </button>
      ) : null}
    </section>
  );
}
