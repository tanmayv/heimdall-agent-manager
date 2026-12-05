import React from 'react';
import { useSelector } from 'react-redux';
import { Alert, Button, ButtonLink, Icon, IconButton, Input, Menu, MenuItem, Text } from '@ui';
import { ApiError } from '../../api/cookieFetch';
import { getKnowledgeTopic, setKnowledgeTopicArchived, writeKnowledgeTopic, type KnowledgeTopic } from '../../api/endpoints/knowledgeTopics';
import { useListProjectsQuery } from '../../api/endpoints/projects';
import { selectActiveVaultKey } from '../../store/vaultSlice';
import { navigateTo } from '../../utils/appLocation';
import { getActiveVaultKey, type VaultKeyring } from '../../utils/vaultCrypto';
import KnowledgeEditor, { newKnowledgeTopic, topicTimestamp, type TopicProject } from './KnowledgeEditor';
import { filterTopics, knowledgeHref, shortAnswer, sourceKey, topicSources, type KnowledgeScope } from './knowledgeModel';
import { relativeTime } from './projectModel';
import { knowledgeError, useKnowledgeTopics } from './useKnowledgeTopics';

const scopes: KnowledgeScope[] = ['All', 'Project', 'Global'];
const topicTime = (topic: KnowledgeTopic) => topic.header.last_updated ? `Updated ${relativeTime(topic.header.last_updated)}` : 'Update time unknown';

function topicHealth(topic: KnowledgeTopic) {
  return [
    topic.archived && 'Archived',
    topic.locked && 'Locked',
    topic.health?.possibly_stale && 'Stale',
    topic.health?.retrieved_never_cited && 'Never cited',
  ].filter(Boolean).join(' · ');
}

function TopicRow({ topic, projectId, selected, ready, unavailable, disabled }: {
  topic: KnowledgeTopic;
  projectId?: string;
  selected: boolean;
  ready: boolean;
  unavailable: boolean;
  disabled: boolean;
}) {
  const count = ready ? topicSources(topic).length : undefined;
  const health = topicHealth(topic);
  return <li className="min-w-0" data-archived={topic.archived || undefined}>
    <a href={knowledgeHref(projectId, topic.topic_id)} aria-current={selected ? 'true' : undefined} aria-disabled={disabled || undefined}
      data-debug-id={`knowledge-open-${topic.topic_id}`} onClick={(event) => { if (disabled) event.preventDefault(); }}
      className={`group block min-w-0 rounded-[var(--radius-md)] border px-3 py-2.5 text-left focus-visible:shadow-focus focus-visible:outline-none ${selected ? 'border-strong bg-neutral-soft' : 'border-transparent hover:bg-surface'}`}>
      <div className="flex items-start gap-2">
        <Text as="span" role="heading" className="min-w-0 flex-1 break-words">{topic.header.title}</Text>
        {topic.header.pinned && <Icon name="pin" title="Pinned" size="sm" className="mt-1 shrink-0 text-muted" />}
      </div>
      <Text as="div" role="body-sm" tone="muted" truncate>
        {shortAnswer(topic) || (topic.locked || unavailable ? 'Answer unavailable' : ready ? 'No answer yet' : 'Loading answer…')}
      </Text>
      <Text as="div" role="caption" tone="muted" className="mt-1">
        {topicTime(topic)}{count !== undefined && ` · ${count} ${count === 1 ? 'source' : 'sources'}`}
        {health && <Text as="span" role="caption" tone={topic.health?.possibly_stale ? 'warning' : 'muted'}> · {health}</Text>}
      </Text>
    </a>
  </li>;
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
  if (!key) return <div data-debug-id="knowledge-page" className="p-4 sm:p-6">
    <Text as="h1" role="display">Knowledge</Text>
    <Text tone="muted" className="mt-3">Unlock the vault to view or edit knowledge topics.</Text>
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
  const [revision, setRevision] = React.useState(0);
  const [editorTopic, setEditorTopic] = React.useState<KnowledgeTopic>();
  const mode = editorTopic ? (editorTopic.topic_id ? 'edit' : 'new') : undefined;
  const [busy, setBusy] = React.useState(false);
  const [error, setError] = React.useState('');
  const [notice, setNotice] = React.useState('');
  const [detail, setDetail] = React.useState<{ id: string; revision: number; topic?: KnowledgeTopic; error?: string }>();
  const pane = React.useRef<HTMLElement>(null);
  const errorRegion = React.useRef<HTMLDivElement>(null);
  const listScroll = React.useRef<HTMLDivElement>(null);
  const projectIds = projectId ? [projectId] : ['', ...projects.map(({ id }) => id).sort()];
  const { rows, hydrated, unavailable, error: listError, loading } = useKnowledgeTopics(vaultKey, projectIds, false, revision, showArchived);
  const scoped = filterTopics(rows, scope, query);
  const archived = scoped.filter((row) => row.archived);
  const picked = rows.find((row) => row.topic_id === topicId);
  const viewingArchive = showArchived || !!picked?.archived;
  const visible = scoped.filter((row) => !row.archived || viewingArchive);
  const selected = topicId || visible[0]?.topic_id || '';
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
  React.useEffect(() => { pane.current?.scrollTo({ top: 0 }); }, [selected, mode]);
  React.useEffect(() => { if (error) errorRegion.current?.focus(); }, [error]);
  React.useEffect(() => {
    if (showArchived) listScroll.current?.querySelector('[data-archived="true"]')?.scrollIntoView({ block: 'nearest' });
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

  const mobileReader = !!topicId || !!mode;
  return <div data-debug-id="knowledge-page" className="flex h-full min-h-0 min-w-0 flex-col">
    <header className={`shrink-0 items-center justify-between gap-3 px-4 pb-3 pt-2 sm:px-5 ${mobileReader ? 'hidden md:flex' : 'flex'}`}>
      <div className="min-w-0">
        <Text as="h1" role="display">Knowledge</Text>
        <Text role="body-sm" tone="muted" truncate>{projectId ? `Answers for ${projectName} and global topics` : 'Current answers and their sources'}</Text>
      </div>
      <Button variant="primary" size="sm" leading={<Icon name="plus" size="sm" />} className="shrink-0"
        disabled={busy} data-debug-id="knowledge-new" onClick={() => { setEditorTopic(newKnowledgeTopic(projectId || '')); setError(''); setNotice(''); }}>New topic</Button>
    </header>
    <div className="flex min-h-0 flex-1 overflow-hidden border-t border-subtle">
      <section aria-label="Topic list" data-debug-id="knowledge-list"
        className={`min-h-0 min-w-0 w-full flex-col overflow-hidden bg-surface-raised md:w-[300px] md:shrink-0 md:border-r md:border-subtle ${mobileReader ? 'hidden md:flex' : 'flex'}`}>
        <div className="grid shrink-0 gap-3 border-b border-subtle px-4 py-3">
          <Input type="search" width="full" size="sm" aria-label="Search topics" placeholder="Search topics" data-debug-id="knowledge-search"
            leading={<Icon name="search" size="sm" />} value={query} onChange={setQuery} />
          <div aria-label="Topic scope" className="flex flex-wrap gap-1.5">
            {scopes.map((item) => <Button key={item} size="sm" variant={scope === item ? 'secondary' : 'ghost'}
              aria-pressed={scope === item} data-debug-id={`knowledge-filter-${item.toLowerCase()}`} onClick={() => setScope(item)}>{item}</Button>)}
          </div>
        </div>
        <div ref={listScroll} data-debug-id="knowledge-list-scroll" className="min-h-0 flex-1 overflow-y-auto">
          {(listError || (!projectId && projectQuery.isError)) && <div className="p-3">
            <Alert tone="danger">{listError || 'Could not load the project list. Global topics are still available.'}</Alert>
          </div>}
          {!visible.length && <Text tone="muted" role="body-sm" className="p-4">
            {loading ? 'Loading topics…' : query ? 'No topics match your search.' : 'No topics in this view.'}
          </Text>}
          <ul className="grid gap-1 p-2">
            {visible.map((topic) => <TopicRow key={topic.topic_id} topic={topic} projectId={projectId} selected={selected === topic.topic_id && !mode}
              disabled={busy} ready={!!hydrated?.[topic.topic_id]} unavailable={!!unavailable?.has(topic.topic_id)} />)}
          </ul>
        </div>
        <div className="shrink-0 border-t border-subtle p-2">
          <Button variant="ghost" size="sm" width="full" aria-pressed={viewingArchive} data-debug-id="knowledge-show-archived"
            leading={<Icon name={viewingArchive ? 'chevron-up' : 'chevron-down'} size="sm" />}
            onClick={() => {
              if (viewingArchive && picked?.archived) navigateTo(knowledgeHref(projectId));
              setShowArchived(!viewingArchive);
            }}>{viewingArchive ? 'Hide archived' : `Show archived (${archived.length})`}</Button>
        </div>
      </section>
      <section ref={pane} aria-label="Topic reader" data-debug-id="knowledge-reader"
        className={`min-h-0 min-w-0 flex-1 overflow-y-auto bg-canvas ${mobileReader ? 'block' : 'hidden md:block'}`}>
        <div className="mx-auto grid max-w-3xl gap-5 px-4 py-5 sm:px-6 md:px-8 md:py-7">
          {mobileReader && <div className="md:hidden">
            <ButtonLink size="sm" variant="ghost" href={knowledgeHref(projectId)} leading={<Icon name="arrow-left" size="sm" />}
              data-debug-id="knowledge-back" aria-disabled={busy || undefined}
              onClick={(e) => { if (busy) e.preventDefault(); else if (mode) setEditorTopic(undefined); }}>Topics</ButtonLink>
          </div>}
          {error && <div ref={errorRegion} tabIndex={-1}><Alert tone="danger">{error}</Alert></div>}
          {notice && <Text as="div" role="caption" aria-live="polite" tone="muted">{notice}</Text>}
          {editorTopic ? <KnowledgeEditor key={editorTopic.topic_id || 'new'}
            topic={editorTopic} projects={projects} busy={busy}
            onCancel={() => { setEditorTopic(undefined); setError(''); }} onSave={save} />
          : entry ? <>
            <header className="grid min-w-0 gap-3">
              <div className="flex min-w-0 flex-wrap items-start justify-between gap-2">
                <Text as="h2" role="display" className="min-w-0 break-words">{entry.header.title}</Text>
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
                {entry.project_id ? projects.find(({ id }) => id === entry.project_id)?.label || 'Project' : 'Global'} · {topicTime(entry)}
                {entry.header.last_verified && ` · Verified ${relativeTime(entry.header.last_verified)}`}
                {sourceCount !== undefined && ` · ${sourceCount} ${sourceCount === 1 ? 'source' : 'sources'}`}
                {entry.header.pinned && ' · Pinned'}{topicHealth(entry) && ` · ${topicHealth(entry)}`}
              </Text>
            </header>
            {currentDetail?.error && !ready ? <Alert tone="danger">{currentDetail.error}</Alert>
              : entry.locked ? <Text tone="muted">The vault key for this topic is unavailable.</Text>
              : ready ? <TopicAnswer topic={entry} />
              : <Text tone="muted">{unavailable?.has(selected) ? 'Could not open the answer. Select the topic to try again.' : 'Loading answer…'}</Text>}
          </> : <Text tone="muted">{currentDetail?.error || (selected || loading ? 'Loading topic…' : 'Select a topic or add a new question.')}</Text>}
        </div>
      </section>
    </div>
  </div>;
}
