import { useEffect, useMemo, useState } from 'react';
import {
  Alert,
  Button,
  CollectionFilterGroup,
  CollectionFilterOption,
  CollectionGrid,
  CollectionPage,
  EmptyState,
  PageShell,
  useCollectionView,
} from '@ui';
import type { Issue } from '../../api/endpoints/issues';
import {
  useDeleteIssueMutation,
  useListIssuesQuery,
  useUnvoteIssueMutation,
  useVoteIssueMutation,
} from '../../api/endpoints/issues';
import { getRoutePathname } from '../../utils/appLocation';
import { IssueDetail } from './IssueDetail';
import { IssueCard, issueId } from './IssueCard';
import { useDecryptedIssues } from '../vault/VaultText';
import {
  SCOPE_OPTIONS,
  issueEditHref,
  issueNewHref,
  issuesListHref,
  issueTitle,
  issueViewHref,
  listCrumbs,
  navigateTo,
} from './issueModel';

const STATUS_TABS = [
  { value: '', label: 'All' },
  { value: 'new', label: 'New' },
  { value: 'fixed', label: 'Fixed' },
  { value: 'obsolete', label: 'Obsolete' },
];

type IssueSort = 'updated' | 'votes' | 'comments';
const SORTS: { value: IssueSort; label: string }[] = [
  { value: 'updated', label: 'Last updated' },
  { value: 'votes', label: 'Most votes' },
  { value: 'comments', label: 'Most comments' },
];

function sortIssues(issues: Issue[], sort: IssueSort): Issue[] {
  if (sort === 'updated') return issues;
  const key = (issue: Issue) => sort === 'votes'
    ? Number(issue?.vote_count ?? issue?.voteCount ?? 0)
    : Number(issue?.comment_count ?? issue?.commentCount ?? 0);
  return [...issues].sort((a, b) => key(b) - key(a));
}

export interface IssueListPageProps {
  selectedIssueId?: string;
}

export function IssueListPage({ selectedIssueId }: IssueListPageProps) {
  const routePath = getRoutePathname();
  const pathIssueId =
    routePath.startsWith('/issues/') && !routePath.endsWith('/new') && !routePath.endsWith('/edit')
      ? decodeURIComponent(routePath.slice('/issues/'.length))
      : '';
  const selectedId = selectedIssueId || pathIssueId;

  const [statusFilter, setStatusFilter] = useState('');
  const [scopeFilter, setScopeFilter] = useState('');
  const [sort, setSort] = useState<IssueSort>('updated');
  const [searchQuery, setSearchQuery] = useState('');
  const [view, setView] = useCollectionView('issues');
  const [voteBusy, setVoteBusy] = useState('');

  const { data, isLoading, error } = useListIssuesQuery({
    status: statusFilter || undefined,
    scope: scopeFilter || undefined,
    q: searchQuery.trim() || undefined,
    limit: 100,
  }, { skip: Boolean(selectedId) });

  const rawIssues: Issue[] = useMemo(() => data?.items || [], [data]);
  const decrypted = useDecryptedIssues(rawIssues);
  const issues = useMemo(() => sortIssues(decrypted, sort), [decrypted, sort]);

  const [voteIssue] = useVoteIssueMutation();
  const [unvoteIssue] = useUnvoteIssueMutation();
  const [deleteIssue] = useDeleteIssueMutation();

  useEffect(() => { if (!selectedId) window.scrollTo?.(0, 0); }, [selectedId]);

  const handleVoteToggle = async (issue: Issue) => {
    const id = issueId(issue);
    setVoteBusy(id);
    try {
      if (issue.has_voted ?? issue.hasVoted) await unvoteIssue({ issueId: id }).unwrap();
      else await voteIssue({ issueId: id }).unwrap();
    } catch (err) {
      console.error('Vote toggle error', err);
    } finally {
      setVoteBusy('');
    }
  };

  const handleEdit = (issue: Issue) => navigateTo(issueEditHref(issueId(issue)));

  const handleDelete = async (issue: Issue) => {
    if (!window.confirm(`Delete issue "${issueTitle(issue)}"?`)) return;
    try {
      await deleteIssue({ issueId: issueId(issue) }).unwrap();
    } catch (err: any) {
      alert(String(err?.data?.message || err?.message || 'Failed to delete issue'));
    }
  };

  if (selectedId) {
    return (
      <PageShell
        title="Issue"
        breadcrumbs={[{ label: 'Issues', href: issuesListHref() }, { label: 'Issue' }]}
        width="content"
        rhythm="banded"
      >
        <div data-debug-id="issues-detail-pane" className="min-h-0">
          <IssueDetail
            issueId={selectedId}
            onBack={() => navigateTo(issuesListHref())}
            onEdit={handleEdit}
            onDelete={() => navigateTo(issuesListHref())}
          />
        </div>
      </PageShell>
    );
  }

  const filtersSet = Number(Boolean(scopeFilter)) + Number(sort !== 'updated');
  const filtering = Boolean(searchQuery || statusFilter || scopeFilter);

  return (
    <CollectionPage
      title="Issues"
      debugIdPrefix="issues"
      breadcrumbs={listCrumbs()}
      tabs={STATUS_TABS.map((tab) => ({ ...tab, debugId: `issues-filter-status-${tab.value || 'all'}` }))}
      activeTab={statusFilter}
      onTabChange={setStatusFilter}
      searchQuery={searchQuery}
      onSearchChange={setSearchQuery}
      searchPlaceholder="Search issues"
      activeFilterCount={filtersSet}
      onClearFilters={() => { setScopeFilter(''); setSort('updated'); }}
      filters={
        <>
          <CollectionFilterGroup label="Scope">
            {SCOPE_OPTIONS.map((option) => (
              <CollectionFilterOption
                key={option.value}
                selected={scopeFilter === option.value}
                onSelect={() => setScopeFilter(scopeFilter === option.value ? '' : option.value)}
                data-debug-id={`issues-scope-filter-${option.value}`}
              >
                {option.label}
              </CollectionFilterOption>
            ))}
          </CollectionFilterGroup>
          <CollectionFilterGroup label="Sort">
            {SORTS.map((option) => (
              <CollectionFilterOption
                key={option.value}
                selected={sort === option.value}
                onSelect={() => setSort(option.value)}
                data-debug-id={`issues-sort-${option.value}`}
              >
                {option.label}
              </CollectionFilterOption>
            ))}
          </CollectionFilterGroup>
        </>
      }
      view={view}
      onViewChange={setView}
      addLabel="New issue"
      onAdd={() => navigateTo(issueNewHref())}
      loading={isLoading}
    >
      {error ? (
        <Alert tone="danger" title="Issues could not be loaded">
          {String((error as any)?.error || (error as any)?.data?.message || error)}
        </Alert>
      ) : issues.length === 0 ? (
        <EmptyState
          icon="alert"
          title={filtering ? 'No issues match' : 'No issues yet'}
          description={filtering ? 'Try another tab, search or filter.' : 'Issues that you or your agents report show up here.'}
          action={filtering ? undefined : (
            <Button variant="secondary" size="sm" onClick={() => navigateTo(issueNewHref())} data-debug-id="issues-empty-new">
              Report an issue
            </Button>
          )}
        />
      ) : (
        <CollectionGrid columns="xl" view={view} label="Issues" data-debug-id="issues-list-column">
          {issues.map((issue) => {
            const id = issueId(issue);
            return (
              <IssueCard
                key={id}
                issue={issue}
                href={issueViewHref(id)}
                onOpen={() => navigateTo(issueViewHref(id))}
                onVoteToggle={handleVoteToggle}
                onEdit={handleEdit}
                onDelete={handleDelete}
                busy={voteBusy === id}
              />
            );
          })}
        </CollectionGrid>
      )}
    </CollectionPage>
  );
}

export default IssueListPage;
