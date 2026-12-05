import React from 'react';
import { useSelector } from 'react-redux';
import { Alert, Button, Checkbox, PageShell, Text } from '@ui';
import { selectActiveVaultKey } from '../../store/vaultSlice';
import { buildRouteHash } from '../../utils/appLocation';
import { useProjectDetail } from './ProjectDetail';
import { projectTitle } from './projectModel';
import {
  claimSourceKinds, getKnowledgeTopic, listKnowledgeTopics, setKnowledgeTopicArchived, writeKnowledgeTopic,
  type ClaimSource, type KnowledgeTopic, type TopicSection,
} from '../../api/endpoints/knowledgeTopics';


const field = 'w-full rounded border border-current/20 bg-transparent px-2 py-1';
const now = () => new Date().toISOString().replace(/\.\d{3}Z$/, 'Z');
const message = (e: unknown) => e instanceof Error ? e.message : 'Could not access knowledge topics.';
const fresh = (project: string): KnowledgeTopic => ({
  topic_id: '', project_id: project, template_id: '', revision: 0, sections: [],
  header: { key: '', title: '', pinned: false, last_updated: '', last_verified: '' },
});

export function knowledgeHref(project: string) {
  return buildRouteHash(`/projects/${encodeURIComponent(project)}/knowledge`, '');
}

export default function KnowledgePage({ projectId }: { projectId: string }) {
  const { record } = useProjectDetail(projectId);
  const key = useSelector(selectActiveVaultKey);
  const [rows, setRows] = React.useState<KnowledgeTopic[]>([]);
  const [draft, setDraft] = React.useState<KnowledgeTopic>();
  const [originalSections, setOriginalSections] = React.useState<TopicSection[]>([]);
  const [error, setError] = React.useState('');
  const [busy, setBusy] = React.useState(false);
  const [loading, setLoading] = React.useState(true);
  const [revision, setRevision] = React.useState(0);
  const [showArchived, setShowArchived] = React.useState(false);
  const activeKey = React.useRef(key);
  activeKey.current = key;

  React.useEffect(() => {
    const abort = new AbortController();
    setRows([]);
    setDraft(undefined);
    setError('');
    if (!key) { setLoading(false); return () => abort.abort(); }
    setLoading(true);
    listKnowledgeTopics(projectId, key, abort.signal, showArchived).then((data) => {
      if (!abort.signal.aborted) setRows(data);
    }).catch((e) => {
      if (!abort.signal.aborted) setError(message(e));
    }).finally(() => {
      if (!abort.signal.aborted) setLoading(false);
    });
    return () => abort.abort();
  }, [key, projectId, revision, showArchived]);

  const perform = async (fn: () => Promise<void>) => {
    setBusy(true);
    setError('');
    try { await fn(); } catch (e) { if (activeKey.current === key) setError(message(e)); }
    finally { setBusy(false); }
  };
  const patchSection = (n: number, op: (section: TopicSection) => TopicSection) => {
    setDraft((d) => d && ({ ...d, sections: d.sections.map((s, i) => i === n ? op(s) : s) }));
  };
  const save = () => {
    if (!draft || !key) return;
    void perform(async () => {
      const stamp = now();
      const topic = {
        ...draft,
        header: { ...draft.header, last_updated: stamp },
        sections: draft.sections.map((s) => ({ ...s, last_updated: stamp })),
      };
      if (topic.sections.some((s) => !s.title.trim() || !s.claims.length || s.claims.some((c) => !c.text.trim() ||
          c.sources.some((ref) => !claimSourceKinds.includes(ref.kind) || !ref.id)))) {
        throw new Error('Every section needs a title and at least one claim. Use a supported kind and an ID for each source.');
      }
      if (draft.topic_id) {
        const changed = JSON.stringify(draft.sections) !== JSON.stringify(originalSections);
        await writeKnowledgeTopic({ action: changed ? 'replace' : 'metadata', topic }, key);
      } else {
        await writeKnowledgeTopic({ action: 'create', topic }, key);
      }
      if (activeKey.current === key) setRevision((r) => r + 1);
    });
  };
  const project = record ? projectTitle(record) : 'Project';
  const sorted = rows.filter((row) => showArchived || !row.archived).sort((a, b) =>
    Number(Boolean(a.archived)) - Number(Boolean(b.archived)) ||
    Number(b.header.pinned) - Number(a.header.pinned) || a.header.title.localeCompare(b.header.title));

  return <PageShell rhythm="banded" width="content" title="Knowledge"
    description={`Current answers and their sources for ${project}, plus global topics.`}
    actions={<>
      <a href={buildRouteHash(`/projects/${encodeURIComponent(projectId)}`, '')} data-debug-id="knowledge-back">Back to project</a>
      <Button disabled={!key || busy || loading} data-debug-id="knowledge-new" onClick={() => setDraft(fresh(projectId))}>New topic</Button>
    </>}>
    {!key ? <Text>Unlock the vault to view or edit knowledge topics.</Text> : <>
      {error && <Alert tone="danger">{error}</Alert>}
      {loading && <Text>Loading topics…</Text>}
      {draft ? <form className="grid gap-3" onSubmit={(e) => { e.preventDefault(); save(); }}>
        {draft.topic_id && <Text tone="muted">Updated {draft.header.last_updated || 'unknown'} · Verified {draft.header.last_verified || 'not yet'}</Text>}
        {draft.health?.possibly_stale && <Text tone="muted">Possibly stale. A referenced file changed after the last verification.</Text>}
        {Boolean(draft.unreadableSections) && <Alert tone="danger">Some sections could not be opened. You can edit topic metadata, but replacing the answer is disabled until every section can be opened.</Alert>}
        <label>Question <input required className={field} data-debug-id="knowledge-question" value={draft.header.title}
          onChange={(e) => setDraft({ ...draft, header: { ...draft.header, title: e.target.value } })} /></label>
        <label>Key <input required className={field} data-debug-id="knowledge-key" value={draft.header.key} readOnly={Boolean(draft.topic_id)}
          onChange={(e) => setDraft({ ...draft, header: { ...draft.header, key: e.target.value } })} /></label>
        <label>Scope <select className={field} disabled={Boolean(draft.topic_id)} data-debug-id="knowledge-scope" value={draft.project_id ? 'project' : 'global'}
          onChange={(e) => setDraft({ ...draft, project_id: e.target.value === 'project' ? projectId : '' })}>
          <option value="project">This project</option><option value="global">Global</option>
        </select></label>
        <label>Role template ID (optional) <input className={field} data-debug-id="knowledge-template" value={draft.template_id}
          readOnly={Boolean(draft.topic_id)} placeholder="tmpl_worker" onChange={(e) => setDraft({ ...draft, template_id: e.target.value.trim() })} /></label>
        <label><input type="checkbox" data-debug-id="knowledge-pin" checked={draft.header.pinned}
          onChange={(e) => setDraft({ ...draft, header: { ...draft.header, pinned: e.target.checked } })} /> Always show this topic</label>
        {draft.sections.map((section, i) => <fieldset key={i} className="grid gap-2 rounded border border-current/20 p-3">
          <legend>Section {i + 1}</legend>
          <label>Section title <input required className={field} data-debug-id={`knowledge-section-title-${i}`} value={section.title}
            onChange={(e) => patchSection(i, (s) => ({ ...s, title: e.target.value }))} /></label>
          {section.claims.map((claim, j) => <div key={j} className="grid gap-2">
            <label>Claim <textarea required className={field} data-debug-id={`knowledge-claim-${i}-${j}`} value={claim.text}
              onChange={(e) => patchSection(i, (s) => ({ ...s, claims: s.claims.map((c, k) => k === j ? { ...c, text: e.target.value } : c) }))} /></label>
            {claim.sources.map((source, k) => {
              const setSource = (value: ClaimSource) => patchSection(i, (s) => ({
                ...s, claims: s.claims.map((c, n) => n === j
                  ? { ...c, sources: c.sources.map((r, p) => p === k ? value : r) } : c),
              }));
              return <div key={k} className="flex flex-wrap items-end gap-2">
                <label>Source type <select className={field} data-debug-id={`knowledge-source-kind-${i}-${j}-${k}`}
                  value={source.kind} onChange={(e) => setSource({ ...source, kind: e.target.value as ClaimSource['kind'] })}>
                  {claimSourceKinds.map((kind) => <option key={kind} value={kind}>{kind.replaceAll('_', ' ')}</option>)}
                </select></label>
                <label>Source ID <input required className={field} data-debug-id={`knowledge-source-id-${i}-${j}-${k}`}
                  value={source.id} onChange={(e) => setSource({ ...source, id: e.target.value.trim() })} /></label>
                <Button type="button" variant="secondary" data-debug-id={`knowledge-remove-source-${i}-${j}-${k}`}
                  onClick={() => patchSection(i, (s) => ({ ...s, claims: s.claims.map((c, n) => n === j
                    ? { ...c, sources: c.sources.filter((_, p) => p !== k) } : c) }))}>Remove source</Button>
              </div>;
            })}
            <Button type="button" variant="secondary" data-debug-id={`knowledge-add-source-${i}-${j}`}
              onClick={() => patchSection(i, (s) => ({ ...s, claims: s.claims.map((c, n) => n === j
                ? { ...c, sources: [...c.sources, { kind: 'task', id: '' }] } : c) }))}>Add source</Button>
            <Button type="button" variant="secondary" data-debug-id={`knowledge-remove-claim-${i}-${j}`}
              onClick={() => patchSection(i, (s) => ({ ...s, claims: s.claims.filter((_, k) => k !== j) }))}>Remove claim</Button>
          </div>)}
          <Button type="button" variant="secondary" data-debug-id={`knowledge-add-claim-${i}`}
            onClick={() => patchSection(i, (s) => ({ ...s, claims: [...s.claims, { text: '', sources: [] }] }))}>Add claim</Button>
          <Button type="button" variant="secondary" data-debug-id={`knowledge-remove-section-${i}`}
            onClick={() => setDraft({ ...draft, sections: draft.sections.filter((_, k) => k !== i) })}>Remove section</Button>
        </fieldset>)}
        <div className="flex flex-wrap gap-2">
          <Button type="button" variant="secondary" data-debug-id="knowledge-add-section"
            onClick={() => setDraft({ ...draft, sections: [...draft.sections, { title: '', last_updated: '', claims: [{ text: '', sources: [] }] }] })}>Add section</Button>
          <Button type="button" variant="secondary" data-debug-id="knowledge-verify"
            onClick={() => setDraft({ ...draft, header: { ...draft.header, last_verified: now() } })}>Mark verified</Button>
          <Button type="submit" disabled={busy} data-debug-id="knowledge-save">Save topic</Button>
          <Button type="button" variant="secondary" disabled={busy} data-debug-id="knowledge-cancel" onClick={() => setDraft(undefined)}>Cancel</Button>
        </div>
        {draft.sections.length === 0 && <Text tone="muted">You can save the question now and add an answer later.</Text>}
      </form> : <div className="grid gap-3">
        <Checkbox size="sm" label="Show archived" checked={showArchived} onChange={setShowArchived} disabled={busy}
          data-debug-id="knowledge-show-archived" />
        {!loading && !sorted.length && <Text>No topics yet. Add a question your team comes back to.</Text>}
        {sorted.map(({ header, ...row }) => <article key={row.topic_id} className="grid gap-1 rounded border border-current/20 p-3">
          <h2 className="font-semibold">{header.title}</h2>
          <Text tone="muted">{row.archived ? 'Archived · ' : ''}{row.locked ? 'Vault key unavailable · ' : ''}{row.project_id ? 'Project' : 'Global'} · {header.key}{row.template_id ? ` · ${row.template_id}` : ''}{header.pinned ? ' · Pinned' : ''}{row.health?.possibly_stale ? ' · Possibly stale' : ''}{row.health?.retrieved_never_cited ? ' · Retrieved, never cited' : ''}</Text>
          <div className="flex flex-wrap gap-2">
            {!row.archived && <>
              <Button variant="secondary" disabled={busy || loading || row.locked} data-debug-id={`knowledge-open-${row.topic_id}`}
                onClick={() => void perform(async () => {
                  const latest = await getKnowledgeTopic(row.topic_id, key);
                  if (activeKey.current === key) { setOriginalSections(latest.sections); setDraft(latest); }
                })}>View / edit</Button>
              <Button variant="secondary" disabled={busy || loading || row.locked} data-debug-id={`knowledge-toggle-pin-${row.topic_id}`}
                onClick={() => void perform(async () => {
                  await writeKnowledgeTopic({ action: 'pin', topic: { ...row, header: { ...header, pinned: !header.pinned, last_updated: now() } } }, key);
                  if (activeKey.current === key) setRevision((r) => r + 1);
                })}>{header.pinned ? 'Unpin' : 'Pin'}</Button>
            </>}
            <Button size="sm" variant="secondary" disabled={busy || loading}
              data-debug-id={`knowledge-${row.archived ? 'unarchive' : 'archive'}-${row.topic_id}`}
              onClick={() => void perform(async () => {
                await setKnowledgeTopicArchived(row, !row.archived);
                if (activeKey.current === key) setRevision((r) => r + 1);
              })}>{row.archived ? 'Unarchive' : 'Archive'}</Button>
          </div>
        </article>)}
      </div>}
    </>}
  </PageShell>;
}
