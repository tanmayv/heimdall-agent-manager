import React from 'react';
import { useSelector } from 'react-redux';
import {
  Alert,
  Button,
  ButtonLink,
  CollectionCard,
  CollectionCardTitle,
  CollectionFilterGroup,
  CollectionFilterOption,
  CollectionGrid,
  CollectionPage,
  CollectionTile,
  Icon,
  IconButton,
  Menu,
  MenuItem,
  PageShell,
  Text,
  useCollectionView,
} from '@ui';
import { ApiError } from '../../api/cookieFetch';
import { getKnowledgeTopic, setKnowledgeTopicArchived, writeKnowledgeTopic, type KnowledgeTopic } from '../../api/endpoints/knowledgeTopics';
import { useListProjectsQuery } from '../../api/endpoints/projects';
import { selectActiveVaultKey } from '../../store/vaultSlice';
import { navigateTo } from '../../utils/appLocation';
import { getActiveVaultKey, type VaultKeyring } from '../../utils/vaultCrypto';
import KnowledgeEditor, { newKnowledgeTopic, topicTimestamp, type TopicProject } from './KnowledgeEditor';
import { filterTopics, knowledgeHref, shortAnswer, sourceKey, topicHealth, topicSources, type KnowledgeScope } from './knowledgeModel';
import { relativeTime } from './projectModel';
import { knowledgeError, useKnowledgeTopics } from './useKnowledgeTopics';

const scopes: KnowledgeScope[] = ['All', 'Project', 'Global'];
const topicTime = (topic: KnowledgeTopic) => topic.header.last_updated ? `Updated ${relativeTime(topic.header.last_updated)}` : 'Update time unknown';

type HealthFilter = '' | 'attention' | 'never-cited';

function matchesHealth(topic: KnowledgeTopic, health: HealthFilter) {
  if (health === 'attention') return Boolean(topic.health?.possibly_stale || topic.health?.malformed);
  if (health === 'never-cited') return Boolean(topic.health?.retrieved_never_cited);
  return true;
}

/** One topic as a document tile: the question and the start of its answer, then scope and freshness. */
function TopicCard({ topic, projectId, scopeLabel, ready, unavailable, disabled }: {
  topic: KnowledgeTopic;
  projectId?: string;
  scopeLabel: string;
  ready: boolean;
  unavailable: boolean;
  disabled: boolean;
}) {
  const sources = ready ? topicSources(topic).length : undefined;
  const sections = topic.sections.length;
  const health = topicHealth(topic);
  const answer = shortAnswer(topic) || (topic.locked || unavailable ? 'Answer unavailable' : ready ? 'No answer yet' : 'Loading answer…');
  const href = knowledgeHref(projectId, topic.topic_id);
  return <CollectionCard variant="tile" href={href} onOpen={disabled ? () => undefined : undefined}
    data-debug-id={`knowledge-card-${topic.topic_id}`} data-archived={topic.archived ? 'true' : undefined}>
    <CollectionTile>
      <Text as="p" role="heading" className="m-0 font-display [display:-webkit-box] [-webkit-box-orient:vertical] [-webkit-line-clamp:2] overflow-hidden">{topic.header.title}</Text>
      {sources !== undefined && <Text as="span" role="caption" tone="muted">
        {sections} {sections === 1 ? 'section' : 'sections'} · {sources} {sources === 1 ? 'source' : 'sources'}
      </Text>}
      <Text as="p" role="body-sm" tone="muted" className="m-0 font-display">{answer}</Text>
    </CollectionTile>
    <div className="flex min-w-0 flex-col gap-0.5 px-2">
      <span className="flex min-w-0 items-center gap-1.5">
        {topic.header.pinned && <Icon name="pin" title="Pinned" size="sm" className="shrink-0 text-accent" />}
        <CollectionCardTitle data-debug-id={`knowledge-open-${topic.topic_id}`} className="text-body font-medium">{topic.header.title}</CollectionCardTitle>
      </span>
      <div className="flex min-w-0 justify-between gap-3">
        <Text as="span" role="caption" tone="muted" truncate>
          {scopeLabel} · {topicTime(topic)}{sources !== undefined && ` · ${sources} ${sources === 1 ? 'source' : 'sources'}`}
        </Text>
        {health.label && <Text as="span" role="caption" tone={health.warning ? 'warning' : 'muted'} className="shrink-0 whitespace-nowrap font-medium">{health.label}</Text>}
      </div>
    </div>
  </CollectionCard>;
}

function TopicAnswer({ topic }: { topic: KnowledgeTopic }) {
  const foot = React.useRef<HTMLOListElement>(null);
  const sources = topicSources(topic);
  const numbers = new Map(sources.map((source, index) => [sourceKey(source), index + 1]));
  const marks = (refs: typeof sources, claim: string) =>
    [...new Set(refs.map((ref) => numbers.get(sourceKey(ref))!))].map((number) =>
      <button type="button" key={number} aria-label={`Go to source ${number}`}
        data-debug-id={`knowledge-source-mark-${claim}-${number}`}
        className="ml-1 inline-flex min-w-5 justify-center rounded-[var(--radius-sm)] bg-neutral-soft px-1 text-muted hover:text-primary focus-visible:shadow-focus focus-visible:outline-none"
        onClick={() => foot.current?.children.item(number - 1)?.querySelector('span')?.focus()}>
        <Text as="span" role="caption">{number}</Text>
      </button>);
  const lead = topic.sections[0]?.claims[0];

  return <>
    {!!topic.unreadableSections && <Alert tone="warning">Some sections could not be opened with this vault key.</Alert>}
    {lead ? <div className="grid gap-2 border-b border-subtle pb-5">
      {topic.sections[0].claims.length === 1 && <Text as="h3" role="overline" tone="muted">{topic.sections[0].title}</Text>}
      <Text role="reading" className="whitespace-pre-wrap break-words">{lead.text}{marks(lead.sources, 'lead')}</Text>
    </div> : <Text tone="muted">{topic.unreadableSections ? 'No readable answer.' : 'No answer yet.'}</Text>}
    {topic.sections.map((section, i) => {
      const bullets = i === 0 ? section.claims.slice(1) : section.claims;
      if (!bullets.length) return null;
      return <section key={i} className="grid gap-2">
        <Text as="h3" role="heading" className="break-words">{section.title}</Text>
        <ul className="grid list-disc gap-2 pl-5">
          {bullets.map((claim, j) => <li key={j}>
            <Text as="span" role="body" className="whitespace-pre-wrap break-words">{claim.text}{marks(claim.sources, `${i}-${j}`)}</Text>
          </li>)}
        </ul>
      </section>;
    })}
    {sources.length > 0 && <section className="grid gap-3 border-t border-subtle pt-4" aria-labelledby="knowledge-sources">
      <Text as="h3" id="knowledge-sources" role="overline" tone="muted">Sources</Text>
      <ol ref={foot} className="flex flex-wrap gap-2">
        {sources.map((source, i) => <li key={sourceKey(source)} className="max-w-full">
          <Text as="span" tabIndex={-1} role="code-sm" tone="muted"
            className="inline-flex max-w-full items-start gap-2 rounded-[var(--radius-sm)] bg-neutral-soft px-2 py-1 focus:shadow-focus focus:outline-none">
            <span>{i + 1}</span><span className="min-w-0 break-all">{source.kind} · {source.id}</span>
          </Text>
        </li>)}
      </ol>
    </section>}
  </>;
}

type PageProps = { projectId?: string; topicId?: string };

export default function KnowledgePage(props: PageProps) {
  const key = useSelector(selectActiveVaultKey);
  if (!key) return <div data-debug-id="knowledge-page" className="flex w-full min-w-0 flex-1 flex-col">
    <PageShell rhythm="banded" title="Knowledge">
      <Text tone="muted">Unlock the vault to view or edit knowledge topics.</Text>
    </PageShell>
  </div>;
  return <UnlockedKnowledge key={`${key.userId}:${key.vaultId}:${key.currentEpoch}`} vaultKey={key} {...props} />;
}

function UnlockedKnowledge({ projectId, topicId = '', vaultKey }: PageProps & { vaultKey: VaultKeyring }) {
  const projectQuery = useListProjectsQuery({ allPages: true });
  const projectRows: { project_id?: string; projectId?: string; name?: string }[] = projectQuery.data?.projects || [];
  const projects: TopicProject[] = projectRows.flatMap((project) => {
    const id = project.project_id || project.projectId;
    return id ? [{ id, label: project.name || 'Untitled project' }] : [];
  }).sort((a, b) => a.label.localeCompare(b.label));
  const projectName = projects.find(({ id }) => projectId === id)?.label || 'This project';
  const [scope, setScope] = React.useState<KnowledgeScope>(projectId ? 'Project' : 'All');
  const [query, setQuery] = React.useState('');
  const [showArchived, setShowArchived] = React.useState(false);
  const [health, setHealth] = React.useState<HealthFilter>('');
  const [pinnedOnly, setPinnedOnly] = React.useState(false);
  const [view, setView] = useCollectionView('knowledge');
  const [revision, setRevision] = React.useState(0);
  const [editorTopic, setEditorTopic] = React.useState<KnowledgeTopic>();
  const mode = editorTopic ? (editorTopic.topic_id ? 'edit' : 'new') : undefined;
  const [busy, setBusy] = React.useState(false);
  const [error, setError] = React.useState('');
  const [notice, setNotice] = React.useState('');
  const [detail, setDetail] = React.useState<{ id: string; revision: number; topic?: KnowledgeTopic; error?: string }>();
  const pane = React.useRef<HTMLElement>(null);
  const errorRegion = React.useRef<HTMLDivElement>(null);
  const projectIds = projectId ? [projectId] : ['', ...projects.map(({ id }) => id).sort()];
  const { rows, hydrated, unavailable, error: listError, loading } = useKnowledgeTopics(vaultKey, projectIds, revision, showArchived);
  const scoped = filterTopics(rows, scope, query);
  const archived = scoped.filter((row) => row.archived);
  const picked = rows.find((row) => row.topic_id === topicId);
  const viewingArchive = showArchived || !!picked?.archived;
  const visible = scoped.filter((row) => (!row.archived || viewingArchive) && matchesHealth(row, health) && (!pinnedOnly || row.header.pinned));
  const selected = topicId;
  const selectedRef = React.useRef(selected);
  selectedRef.current = selected;
  const header = rows.find((row) => row.topic_id === selected);
  const currentDetail = detail?.id === selected && detail.revision === revision ? detail : undefined;
  const entry = currentDetail?.topic || hydrated?.[selected] || header;
  const ready = Boolean(currentDetail?.topic || hydrated?.[selected]);
  const sourceCount = ready && entry ? topicSources(entry).length : undefined;

  React.useEffect(() => {
    if (!selected || header?.locked || (!topicId && !header)) return;
    const controller = new AbortController();
    const { signal } = controller;
    // Direct links and deliberate selections load immediately. The implicit
    // desktop preview shares the progressive loading of the list.
    if (topicId) {
      getKnowledgeTopic(selected, vaultKey, signal, true).then((topic) => {
        if (!signal.aborted) setDetail({ id: selected, revision, topic });
      }).catch((e) => {
        if (!signal.aborted) setDetail({ id: selected, revision, error: knowledgeError(e) });
      });
    }
    return () => controller.abort();
  }, [topicId, selected, header?.locked, revision, vaultKey]);

  React.useEffect(() => {
    setEditorTopic(undefined);
    setError('');
    setNotice('');
  }, [topicId]);
  React.useEffect(() => { pane.current?.scrollIntoView?.({ block: 'start' }); }, [selected, mode]);
  React.useEffect(() => { if (error) errorRegion.current?.focus(); }, [error]);
  React.useEffect(() => {
    if (showArchived) document.querySelector('[data-debug-id="knowledge-list"] [data-archived="true"]')?.scrollIntoView({ block: 'nearest' });
  }, [showArchived]);

  const performing = React.useRef(false);
  async function perform(action: () => Promise<void>) {
    if (performing.current) return;
    performing.current = true;
    setBusy(true);
    setError('');
    setNotice('');
    try { await action(); }
    catch (failure) { if (getActiveVaultKey() === vaultKey) setError(knowledgeError(failure)); }
    finally { performing.current = false; setBusy(false); }
  }

  function edit(topic: KnowledgeTopic) {
    void perform(async () => {
      // The reader is a snapshot. Capture the latest revision at the point
      // where editing begins, including after a rejected write and Cancel.
      const latest = await getKnowledgeTopic(topic.topic_id, vaultKey);
      if (getActiveVaultKey() !== vaultKey || selectedRef.current !== topic.topic_id) return;
      setDetail({ id: latest.topic_id, revision, topic: latest });
      setEditorTopic(latest);
    });
  }

  function save(topic: KnowledgeTopic, changed: boolean) {
    void perform(async () => {
      const action = !topic.topic_id ? 'create' : changed ? 'replace' : 'metadata';
      const result = await writeKnowledgeTopic({ action, topic }, vaultKey).catch((failure) => {
        if (topic.topic_id && failure instanceof ApiError && failure.status === 409) {
          throw new Error('This topic changed while you were editing. Your draft is still here. Copy any changes you want to keep, then cancel and reopen Edit to load the latest topic.');
        }
        throw failure;
      });
      if (getActiveVaultKey() !== vaultKey) return;
      if (!topic.topic_id) {
        setScope('All');
        setQuery('');
        if (result?.topic_id) {
          const targetProject = projectId && topic.project_id ? topic.project_id : projectId;
          navigateTo(knowledgeHref(targetProject, result.topic_id));
        }
      }
      setEditorTopic(undefined);
      setRevision((value) => value + 1);
    });
  }

  function toggleArchive(topic: KnowledgeTopic) {
    void perform(async () => {
      await setKnowledgeTopicArchived(topic, !topic.archived);
      if (getActiveVaultKey() !== vaultKey) return;
      if (!topic.archived) setShowArchived(true);
      if (!topicId) navigateTo(knowledgeHref(projectId, topic.topic_id));
      setRevision((value) => value + 1);
    });
  }

  const reading = !!topicId || !!mode;
  const scopeLabel = (topic: KnowledgeTopic) => topic.project_id ? projects.find(({ id }) => id === topic.project_id)?.label || 'Project' : 'Global';

  if (!reading) {
    const filterCount = (health ? 1 : 0) + (pinnedOnly ? 1 : 0) + (showArchived ? 1 : 0);
    const loadError = listError || (!projectId && projectQuery.isError ? 'Could not load the project list. Global topics are still available.' : '');
    return <div data-debug-id="knowledge-page" className="flex w-full min-w-0 flex-1 flex-col">
      <CollectionPage
        title="Knowledge"
        debugIdPrefix="knowledge"
        description={projectId ? `Answers for ${projectName} and global topics` : undefined}
        tabs={scopes.map((item) => ({ value: item, label: item, debugId: `knowledge-filter-${item.toLowerCase()}` }))}
        activeTab={scope}
        onTabChange={(next) => setScope(next as KnowledgeScope)}
        tabsLabel="Topic scope"
        searchQuery={query}
        onSearchChange={setQuery}
        searchPlaceholder="Search topics"
        searchDebugId="knowledge-search"
        filters={<>
          <CollectionFilterGroup label="Health">
            {([['', 'Any'], ['attention', 'Stale or broken'], ['never-cited', 'Never cited']] as const).map(([value, label]) =>
              <CollectionFilterOption key={value || 'any'} selected={health === value} onSelect={() => setHealth(value)}
                data-debug-id={`knowledge-filter-health-${value || 'any'}`}>{label}</CollectionFilterOption>)}
          </CollectionFilterGroup>
          <CollectionFilterGroup label="Show">
            <CollectionFilterOption selected={pinnedOnly} onSelect={() => setPinnedOnly(!pinnedOnly)} data-debug-id="knowledge-filter-pinned">Pinned only</CollectionFilterOption>
            <CollectionFilterOption selected={showArchived} onSelect={() => setShowArchived(!showArchived)} data-debug-id="knowledge-show-archived">
              Archived ({archived.length})
            </CollectionFilterOption>
          </CollectionFilterGroup>
        </>}
        activeFilterCount={filterCount}
        onClearFilters={() => { setHealth(''); setPinnedOnly(false); setShowArchived(false); }}
        view={view}
        onViewChange={setView}
        addLabel="New topic"
        addDisabled={busy}
        onAdd={() => { setEditorTopic(newKnowledgeTopic(projectId || '')); setError(''); setNotice(''); }}
        notice={<>
          {loadError && <Alert tone="danger">{loadError}</Alert>}
          {error && <div ref={errorRegion} tabIndex={-1}><Alert tone="danger">{error}</Alert></div>}
        </>}
      >
        {!visible.length ? <Text tone="muted" role="body-sm" data-debug-id="knowledge-empty">
          {loading ? 'Loading topics…' : query ? 'No topics match your search.' : 'No topics in this view.'}
        </Text> : <CollectionGrid columns="sm" view={view} loose label="Topics" data-debug-id="knowledge-list">
          {visible.map((topic) => <TopicCard key={topic.topic_id} topic={topic} projectId={projectId} scopeLabel={scopeLabel(topic)}
            disabled={busy} ready={!!hydrated?.[topic.topic_id]} unavailable={!!unavailable?.has(topic.topic_id)} />)}
        </CollectionGrid>}
      </CollectionPage>
    </div>;
  }

  return <div data-debug-id="knowledge-page" className="flex w-full min-w-0 flex-1 flex-col">
    <section ref={pane} aria-label="Topic reader" data-debug-id="knowledge-reader"
      className="mx-auto grid w-full max-w-3xl gap-5 px-4 py-5 sm:px-6 md:px-8 md:py-10">
      <div>
        <ButtonLink size="sm" variant="ghost" href={knowledgeHref(projectId)} leading={<Icon name="arrow-left" size="sm" />}
          data-debug-id="knowledge-back" aria-disabled={busy || undefined}
          onClick={(e) => { if (busy) e.preventDefault(); else if (mode) setEditorTopic(undefined); }}>Knowledge</ButtonLink>
      </div>
      {error && <div ref={errorRegion} tabIndex={-1}><Alert tone="danger">{error}</Alert></div>}
      {notice && <Text as="div" role="caption" aria-live="polite" tone="muted">{notice}</Text>}
      {editorTopic ? <KnowledgeEditor key={editorTopic.topic_id || 'new'}
        topic={editorTopic} projects={projects} busy={busy}
        onCancel={() => { setEditorTopic(undefined); setError(''); }} onSave={save} />
      : entry ? <>
        <header className="grid min-w-0 gap-3">
          <div className="flex min-w-0 flex-wrap items-start justify-between gap-2">
            <Text as="h1" role="display" className="min-w-0 break-words">{entry.header.title}</Text>
            <div className="flex shrink-0 items-center gap-2">
              {entry.archived ? <Button size="sm" variant="secondary" disabled={busy || loading} onClick={() => toggleArchive(entry)}
                data-debug-id={`knowledge-unarchive-${entry.topic_id}`}>Unarchive</Button> : <>
                <Button size="sm" variant="secondary" disabled={busy || loading || !ready || !!entry.locked} onClick={() => edit(entry)}
                  data-debug-id="knowledge-edit">Edit</Button>
                <Menu label="Topic actions" align="end" trigger={<IconButton icon="more-horizontal" label="Topic actions"
                  variant="ghost" disabled={busy || loading} data-debug-id="knowledge-actions" />}>
                  <MenuItem disabled={!!entry.locked || !ready} data-debug-id={`knowledge-toggle-pin-${entry.topic_id}`} onClick={() => void perform(async () => {
                    await writeKnowledgeTopic({ action: 'pin', topic: { ...entry, header: { ...entry.header, pinned: !entry.header.pinned, last_updated: topicTimestamp() } } }, vaultKey);
                    if (getActiveVaultKey() === vaultKey) setRevision((value) => value + 1);
                  })}>{entry.header.pinned ? 'Unpin' : 'Pin'}</MenuItem>
                  <MenuItem data-debug-id={`knowledge-archive-${entry.topic_id}`} onClick={() => toggleArchive(entry)}>Archive</MenuItem>
                  <MenuItem data-debug-id="knowledge-copy-link" onClick={() => void perform(async () => {
                    const url = new URL(knowledgeHref(projectId, entry.topic_id), window.location.href);
                    await navigator.clipboard.writeText(url.href);
                    setNotice('Link copied.');
                  })}>Copy link</MenuItem>
                </Menu>
              </>}
            </div>
          </div>
          <Text role="label" tone="muted">
            {scopeLabel(entry)} · {topicTime(entry)}
            {entry.header.last_verified && ` · Verified ${relativeTime(entry.header.last_verified)}`}
            {sourceCount !== undefined && ` · ${sourceCount} ${sourceCount === 1 ? 'source' : 'sources'}`}
            {entry.header.pinned && ' · Pinned'}{topicHealth(entry).label && ` · ${topicHealth(entry).label}`}
          </Text>
        </header>
        {currentDetail?.error && !ready ? <Alert tone="danger">{currentDetail.error}</Alert>
          : entry.locked ? <Text tone="muted">The vault key for this topic is unavailable.</Text>
          : ready ? <TopicAnswer topic={entry} />
          : <Text tone="muted">{unavailable?.has(selected) ? 'Could not open the answer. Reload the page to try again.' : 'Loading answer…'}</Text>}
      </> : <Text tone="muted">{currentDetail?.error || (loading ? 'Loading topic…' : 'This topic was not found.')}</Text>}
    </section>
  </div>;
}
