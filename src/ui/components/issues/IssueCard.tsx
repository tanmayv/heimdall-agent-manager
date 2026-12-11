/** One issue in the Issues grid: votes first, then title, snippet and its facts. */
import { CollectionCard, CollectionCardMenu, CollectionCardTitle, Icon, StatusPill, type CollectionCardAction } from '@ui';
import type { Issue } from '../../api/endpoints/issues';
import { absoluteTime, issueSnippet, issueStatus, issueTitle, relativeTime, scopeLabel, statusLabel, statusTone } from './issueModel';
import { VaultText } from '../vault/VaultText';
import { useIssueNames } from './issueNames';

export interface IssueCardProps {
  issue: Issue;
  href: string;
  onOpen: (issue: Issue) => void;
  onVoteToggle?: (issue: Issue) => void;
  onEdit?: (issue: Issue) => void;
  onDelete?: (issue: Issue) => void;
  busy?: boolean;
}

export function issueId(issue: Issue): string {
  return String(issue?.issue_id || issue?.issueId || issue?.id || '');
}

export function IssueCard({ issue, href, onOpen, onVoteToggle, onEdit, onDelete, busy = false }: IssueCardProps) {
  const id = issueId(issue);
  const title = issueTitle(issue);
  const snippet = issueSnippet(issue);
  const status = issueStatus(issue);
  const scopeType = String(issue?.scope_type || issue?.scopeType || 'global');
  const targetId = String(issue?.target_id || issue?.targetId || '');
  const chainId = String(issue?.chain_id || issue?.chainId || '');
  const createdBy = String(issue?.created_by || issue?.createdBy || '');
  const names = useIssueNames(issue);
  const votes = Number(issue?.vote_count ?? issue?.voteCount ?? 0);
  const comments = Number(issue?.comment_count ?? issue?.commentCount ?? 0);
  const voted = Boolean(issue?.has_voted ?? issue?.hasVoted);
  const updatedAt = String(issue?.updated_at || issue?.updatedAt || issue?.created_at || issue?.createdAt || '');
  const actions: CollectionCardAction[] = [
    ...(onEdit ? [{ label: 'Edit', debugId: `issue-card-edit-${id}`, onClick: () => onEdit(issue) }] : []),
    ...(onDelete ? [{ label: 'Delete', danger: true, debugId: `issue-card-delete-${id}`, onClick: () => onDelete(issue) }] : []),
  ];

  return (
    <CollectionCard href={href} onOpen={() => onOpen(issue)} data-debug-id={`issue-card-${id}`} data-issue-card={id} className="flex-row gap-3.5 py-3.5">
      <button
        type="button"
        data-row-control
        disabled={busy || !onVoteToggle}
        aria-pressed={voted}
        onClick={() => onVoteToggle?.(issue)}
        aria-label={`${voted ? 'Remove your vote from' : 'Upvote'} ${title}. ${votes} ${votes === 1 ? 'vote' : 'votes'}`}
        title={voted ? 'Remove your vote' : 'Upvote this issue'}
        data-debug-id={`issue-vote-${id}`}
        className={[
          'flex h-12 w-11 shrink-0 flex-col items-center justify-center gap-0.5 rounded-[var(--radius-md)] border text-label font-semibold',
          'transition-colors focus-visible:shadow-focus focus-visible:outline-none disabled:cursor-default',
          voted ? 'border-accent/40 bg-accent-soft text-accent' : 'border-subtle bg-canvas text-muted hover:text-primary',
        ].join(' ')}
      >
        <Icon name="arrow-up" size="md" />
        <span data-debug-id={`issue-vote-count-${id}`}>{votes}</span>
      </button>
      <div className="flex min-w-0 flex-1 flex-col gap-1.5">
        <div className="flex min-w-0 items-start gap-2">
          <CollectionCardTitle className="flex-1"><VaultText value={title} as="span" /></CollectionCardTitle>
          <CollectionCardMenu label={`Actions for ${title}`} actions={actions} data-debug-id={`issue-card-menu-${id}`} />
        </div>
        <p data-debug-id={`issue-card-body-${id}`} className="m-0 truncate text-body-sm text-muted">
          {snippet ? <VaultText value={snippet} as="span" /> : <span className="italic text-faint">No description</span>}
        </p>
        <div className="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1 text-caption text-muted">
          <StatusPill tone={statusTone(status)}>{statusLabel(status)}</StatusPill>
          <span
            title={targetId || undefined}
            data-debug-id={`issue-card-scope-${id}`}
            className="min-w-0 max-w-full truncate rounded-[var(--radius-sm)] bg-neutral-soft px-1.5 py-0.5 text-caption text-primary"
          >
            {scopeLabel(scopeType)}{targetId ? `: ${names.target}` : ''}
          </span>
          {chainId ? (
            <a
              data-row-control
              href={`#/chains/${encodeURIComponent(chainId)}`}
              title={`Task chain ${chainId}`}
              data-debug-id={`issue-card-chain-${id}`}
              className="inline-flex shrink-0 items-center gap-1 text-muted hover:text-primary"
            >
              <Icon name="link" size="sm" />Chain
            </a>
          ) : null}
          <span className="inline-flex shrink-0 items-center gap-1" title={`${comments} ${comments === 1 ? 'comment' : 'comments'}`}>
            <Icon name="chat" size="sm" />{comments}
          </span>
          <span className="ml-auto shrink-0 whitespace-nowrap" title={[createdBy, absoluteTime(updatedAt)].filter(Boolean).join(' · ')} data-debug-id={`issue-card-time-${id}`}>
            {createdBy ? `${names.actor} · ` : ''}{relativeTime(updatedAt)}
          </span>
        </div>
      </div>
    </CollectionCard>
  );
}

export default IssueCard;
