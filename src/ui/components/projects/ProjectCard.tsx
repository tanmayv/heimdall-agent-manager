/**
 * One project in the Projects grid.
 *
 * The list endpoint sends name, description, repo URL, VCS kind, default path,
 * state, type and `updated_at` (machine paths come only from the detail
 * endpoint), so the card shows exactly those: a monogram and name, the folder,
 * two lines of description, chips for VCS / repo / state, and the update time.
 */
import {
  Badge,
  CollectionCard,
  CollectionCardFooter,
  CollectionCardMenu,
  CollectionCardTitle,
  StatusPill,
  type CollectionCardAction,
} from '@ui';
import { VaultText } from '../vault/VaultText';
import type { ProjectRecord } from '../../api/endpoints/projects';
import {
  VERB_LABEL,
  absoluteTime,
  projectSnippet,
  projectState,
  projectTitle,
  relativeTime,
  shortPath,
  stateLabel,
  stateTone,
  verbsForState,
  vcsLabel,
  type ProjectVerb,
} from './projectModel';

/** `github.com/acme/app` from any repo URL form; empty when it doesn't parse. */
export function repoShortName(url: string): string {
  const raw = String(url || '').trim();
  if (!raw) return '';
  const scp = /^[^@\s]+@([^:\s]+):(.+)$/.exec(raw);
  const text = scp ? `${scp[1]}/${scp[2]}` : raw.replace(/^[a-z+]+:\/\//i, '').replace(/^[^@/]+@/, '');
  return text.replace(/\.git$/, '').replace(/\/+$/, '');
}

export interface ProjectCardProps {
  row: ProjectRecord;
  href: string;
  onOpen: (row: ProjectRecord) => void;
  /** Omit for rows that offer no verbs (search hits). */
  onVerb?: (row: ProjectRecord, verb: ProjectVerb) => void;
  busy?: boolean;
}

export function ProjectCard({ row, href, onOpen, onVerb, busy = false }: ProjectCardProps) {
  const id = row.projectId;
  const state = projectState(row);
  const title = projectTitle(row);
  const snippet = projectSnippet(row);
  const vcs = String(row.vcsKind || '').trim();
  const isFig = row.project_type === 'fig';
  const repo = repoShortName(row.repoUrl);
  const location = isFig && row.workspace_name
    ? `${row.workspace_name}${row.relative_path ? ` · google3/${row.relative_path}` : ' · google3'}`
    : row.defaultPath;
  const monogram = (row.name || title || '?').trim().charAt(0).toUpperCase() || '?';

  const actions: CollectionCardAction[] = onVerb
    ? verbsForState(state).map((verb) => ({
        label: VERB_LABEL[verb],
        danger: verb === 'archive',
        disabled: busy,
        debugId: `project-row-${verb}-menu-${id}`,
        onClick: () => onVerb(row, verb),
      }))
    : [];

  return (
    <CollectionCard
      href={href}
      onOpen={() => onOpen(row)}
      data-debug-id={`project-row-${id}`}
      data-project-row={id}
      aria-busy={busy || undefined}
    >
      <div className="flex min-w-0 items-start gap-3">
        <span
          aria-hidden="true"
          className="flex h-9 w-9 shrink-0 items-center justify-center rounded-[var(--radius-md)] bg-accent-soft font-display text-body text-accent"
        >
          {monogram}
        </span>
        <div className="flex min-w-0 flex-1 flex-col gap-0.5">
          <CollectionCardTitle>
            <VaultText value={row.name || title} fallback={id} as="span" />
          </CollectionCardTitle>
          {location ? (
            <span
              title={location}
              data-debug-id={`project-row-${isFig ? 'workspace' : 'path'}-${id}`}
              className={`min-w-0 truncate font-mono text-caption ${isFig ? 'text-warning' : 'text-muted'}`}
            >
              {isFig ? location : shortPath(location, 48)}
            </span>
          ) : null}
        </div>
        {actions.length ? (
          <span data-row-control className="shrink-0">
            <CollectionCardMenu label={`Actions for ${title}`} actions={actions} data-debug-id={`resource-card-menu-${id}`} />
          </span>
        ) : null}
      </div>

      <p
        data-debug-id={`project-row-body-${id}`}
        className="m-0 min-h-[calc(2*var(--text-body-sm-size)*var(--text-body-sm-leading))] overflow-hidden text-body-sm text-muted [display:-webkit-box] [-webkit-box-orient:vertical] [-webkit-line-clamp:2]"
      >
        {snippet && snippet.trim() ? <VaultText value={snippet} as="span" /> : <span className="italic text-faint">No description</span>}
      </p>

      <div className="flex min-w-0 flex-wrap items-center gap-1.5">
        {vcs ? <Badge data-debug-id={`project-row-vcs-${id}`}>{vcsLabel(vcs)}</Badge> : null}
        {isFig ? (
          <Badge tone="warning" data-debug-id={`project-row-fig-badge-${id}`}>Fig (CitC)</Badge>
        ) : null}
        {repo ? (
          <span title={row.repoUrl} className="min-w-0 max-w-full truncate font-mono text-caption text-muted">{repo}</span>
        ) : null}
        {state === 'archived' ? (
          <StatusPill tone={stateTone(state)} data-debug-id={`project-row-state-${id}`}>{stateLabel(state)}</StatusPill>
        ) : null}
      </div>

      {row.updatedAt ? (
        <CollectionCardFooter className="text-caption">
          <span>Updated</span>
          <span data-debug-id={`project-row-time-${id}`} title={absoluteTime(row.updatedAt)} className="shrink-0 whitespace-nowrap">
            {relativeTime(row.updatedAt)}
          </span>
        </CollectionCardFooter>
      ) : null}
    </CollectionCard>
  );
}

export default ProjectCard;
