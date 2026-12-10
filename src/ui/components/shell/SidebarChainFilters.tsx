import { useCallback, useEffect, useId, useLayoutEffect, useRef, useState, type RefObject } from 'react';
import { createPortal } from 'react-dom';
import { Button, Checkbox, Drawer, IconButton, Radio, Text } from '@ui';
import type { SidebarChainQuery } from '../../api/endpoints/tasks';
import { useListProjectsQuery, type Project } from '../../api/endpoints/projects';
import { VaultText } from '../vault/VaultText';

const GROUP_MODES = [
  ['none', 'None'], ['project', 'Project'], ['pending', 'Pending work'], ['active_agents', 'Active agents'],
] as const;
const FILTERS = [
  ['open', 'Open chains'], ['pending', 'Has pending work'], ['active_agents', 'Has active agents'],
] as const;
const MAX_PROJECT_FILTERS = 200; // WD-1 request bound
export const DEFAULT_CHAIN_QUERY: SidebarChainQuery = { mode: 'none', filters: [], projects: [] };

export function sidebarChainPreferencesKey(userId: string) {
  return 'sidebar-chain-preferences:' + userId;
}

export function readSidebarChainPreferences(userId: string): SidebarChainQuery {
  if (!userId) return DEFAULT_CHAIN_QUERY;
  try {
    const raw = JSON.parse(localStorage.getItem(sidebarChainPreferencesKey(userId)) ?? 'null');
    if (!raw) return DEFAULT_CHAIN_QUERY;
    const projects: string[] = Array.isArray(raw.projects)
      ? raw.projects.filter((id: unknown): id is string => typeof id === 'string' && !!id && !id.includes(',')) : [];
    return {
      mode: GROUP_MODES.find(([value]) => raw.mode === value)?.[0] ?? 'none',
      filters: FILTERS.map(([value]) => value).filter(value => Array.isArray(raw.filters) && raw.filters.includes(value)),
      projects: [...new Set(projects)].sort().slice(0, MAX_PROJECT_FILTERS),
    };
  } catch {
    return DEFAULT_CHAIN_QUERY;
  }
}

const TITLE = 'Group and filter chains';
const OPTION = 'min-h-7 rounded-md px-1.5 hover:bg-neutral-soft max-md:min-h-11';
const LEGEND = 'mb-1 text-xs font-semibold text-muted';

type FilterProps = {
  query: SidebarChainQuery;
  onChange: (query: SidebarChainQuery) => void;
  onClose: () => void;
};

function FilterFields({ query, onChange, onClose }: FilterProps) {
  const radioName = useId();
  const projectList = useListProjectsQuery({ allPages: true });
  const projects: Project[] = projectList.currentData?.projects ?? [];
  const knownIds = new Set(projects.map(project => project.project_id));
  const choices = [
    ...projects.map(project => ({ id: project.project_id, name: project.name })),
    ...query.projects.filter(id => !knownIds.has(id)).map(id => ({ id, name: id })),
  ];
  return (
    <div className="grid gap-2">
      <fieldset className="grid">
        <legend className={LEGEND}>Group by</legend>
        {GROUP_MODES.map(([mode, label]) => (
          <Radio key={mode} name={radioName} value={mode} label={label} size="sm" className={OPTION}
            checked={query.mode === mode} onChange={() => onChange({ ...query, mode })} />
        ))}
      </fieldset>
      <fieldset className="grid">
        <legend className={LEGEND}>Filter by</legend>
        {FILTERS.map(([value, label]) => (
          <Checkbox key={value} label={label} size="sm" className={OPTION} checked={query.filters.includes(value)}
            onChange={checked => onChange({
              ...query, filters: FILTERS.map(([key]) => key).filter(key => key === value ? checked : query.filters.includes(key)),
            })} />
        ))}
      </fieldset>
      <fieldset className="grid">
        <legend className={LEGEND}>Projects</legend>
        {projectList.isError ? (
          <Button size="sm" variant="ghost" onClick={() => void projectList.refetch()}>Retry loading projects</Button>
        ) : projectList.isLoading ? (
          <p role="status" className="px-1.5 py-1 text-xs text-muted">Loading projects…</p>
        ) : choices.length === 0 ? <p className="px-1.5 py-1 text-xs text-muted">No projects yet.</p> : null}
        {choices.map(({ id, name }) => {
          const checked = query.projects.includes(id);
          return (
            <Checkbox key={id} label={<VaultText value={name} fallback={id} />} size="sm" className={OPTION} checked={checked}
              disabled={!checked && query.projects.length >= MAX_PROJECT_FILTERS}
              onChange={selected => onChange({
                ...query, projects: selected ? [...query.projects, id].sort() : query.projects.filter(value => value !== id),
              })} />
          );
        })}
        {query.projects.length >= MAX_PROJECT_FILTERS ? <p className="text-xs text-muted">Up to 200 projects can be selected.</p> : null}
      </fieldset>
      <div className="mt-1 flex justify-end gap-2">
        <Button size="sm" variant="ghost" className="max-md:min-h-11" disabled={query.mode === 'none' && !query.filters.length && !query.projects.length}
          onClick={() => onChange(DEFAULT_CHAIN_QUERY)}>Reset</Button>
        <Button size="sm" variant="primary" className="max-md:min-h-11" onClick={onClose}>Done</Button>
      </div>
    </div>
  );
}

/** The sidebar clips descendants at its scroller. Portal the desktop surface
 * and anchor it to the trigger, keeping the form inside the viewport.
 */
function DesktopFilters({ trigger, onClose, ...fields }: FilterProps & { trigger: RefObject<HTMLButtonElement | null> }) {
  const panel = useRef<HTMLDivElement>(null);
  const title = useId();
  useLayoutEffect(() => {
    const place = () => {
      const anchor = trigger.current?.getBoundingClientRect();
      const node = panel.current;
      if (!anchor || !node) return;
      const width = Math.min(295, window.innerWidth - 24);
      const height = Math.min(node.scrollHeight + 2, window.innerHeight - 24);
      node.style.left = Math.max(12, Math.min(anchor.right - width, window.innerWidth - width - 12)) + 'px';
      node.style.top = Math.max(12, Math.min(anchor.bottom + 4, window.innerHeight - height - 12)) + 'px';
    };
    place();
    const resize = typeof ResizeObserver === 'undefined' ? null : new ResizeObserver(place);
    if (panel.current) resize?.observe(panel.current);
    window.addEventListener('resize', place);
    window.addEventListener('scroll', place, true);
    return () => {
      resize?.disconnect();
      window.removeEventListener('resize', place);
      window.removeEventListener('scroll', place, true);
    };
  }, [trigger]);

  useEffect(() => {
    panel.current?.focus();
    const dismiss = (event: PointerEvent) => {
      if (event.target instanceof Node && !panel.current?.contains(event.target) && !trigger.current?.contains(event.target)) onClose();
    };
    document.addEventListener('pointerdown', dismiss);
    return () => document.removeEventListener('pointerdown', dismiss);
  }, [onClose, trigger]);

  const dismissWithFocus = () => { onClose(); trigger.current?.focus(); };
  return createPortal(
    <div ref={panel} role="dialog" aria-labelledby={title} tabIndex={-1}
      onKeyDown={event => {
        if (event.key === 'Escape') {
          event.preventDefault();
          event.stopPropagation();
          dismissWithFocus();
        }
      }}
      onBlur={event => {
        if (event.relatedTarget && !event.currentTarget.contains(event.relatedTarget) && event.relatedTarget !== trigger.current) onClose();
      }}
      className="fixed z-dropdown max-h-[calc(100dvh-1.5rem)] w-[min(295px,calc(100vw-1.5rem))] overflow-y-auto rounded-xl border border-subtle bg-surface-overlay p-3 text-primary shadow-overlay outline-none">
      <Text as="h2" id={title} role="heading" className="mb-2 [font-family:var(--font-display)]">{TITLE}</Text>
      <FilterFields {...fields} onClose={dismissWithFocus} />
    </div>, document.body,
  );
}

export function SidebarChainFilters({
  active, mobile, query, onChange,
}: Omit<FilterProps, 'onClose'> & { active: boolean; mobile: boolean }) {
  const [open, setOpen] = useState(false);
  const trigger = useRef<HTMLButtonElement>(null);
  const count = query.filters.length + query.projects.length;
  const shown = active && open;
  useEffect(() => { if (!active) setOpen(false); }, [active]);
  const close = useCallback(() => setOpen(false), []);
  return (
    <div className="relative">
      <IconButton ref={trigger} icon="filter" size={mobile ? 'md' : 'sm'}
        label={count ? TITLE + ' (' + count + (count === 1 ? ' active filter)' : ' active filters)') : TITLE}
        aria-haspopup="dialog" aria-expanded={shown} onClick={() => setOpen(value => !value)}
        className={count || query.mode !== 'none' ? 'text-accent' : 'text-muted'} />
      {count > 0 ? (
        <span aria-hidden="true" className="pointer-events-none absolute right-0 top-0 min-w-4 rounded-full bg-accent px-0.5 text-center text-[10px] font-semibold text-accent-fg">{count}</span>
      ) : null}
      {mobile ? (
        <Drawer open={shown} onOpenChange={setOpen}
          title={<Text as="span" role="heading" className="[font-family:var(--font-display)]">{TITLE}</Text>} side="bottom" variant="sheet" returnFocusRef={trigger}>
          <Drawer.Body className="!px-4 !pb-4 !pt-0"><FilterFields query={query} onChange={onChange} onClose={close} /></Drawer.Body>
        </Drawer>
      ) : shown ? <DesktopFilters trigger={trigger} query={query} onChange={onChange} onClose={close} /> : null}
    </div>
  );
}
