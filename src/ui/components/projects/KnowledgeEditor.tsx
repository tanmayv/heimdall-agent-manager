import React from 'react';
import { Alert, Button, Icon, IconButton, Input, Select, Text, Textarea } from '@ui';
import { claimSourceKinds, type ClaimSource, type KnowledgeTopic, type TopicClaim, type TopicSection } from '../../api/endpoints/knowledgeTopics';
import { formatClaims, reconcileClaims, sourceKey, topicSlug } from './knowledgeModel';

export type TopicProject = { id: string; label: string };
type SectionDraft = { id: number; title: string; text: string; basis: TopicClaim[]; pending: TopicClaim[] };
const readSection = ({ text, basis, pending }: SectionDraft) => {
  const { claims, unresolved } = reconcileClaims(text, basis);
  return { claims, unresolved: [...pending, ...unresolved] };
};
const addSources = (sources: ClaimSource[], added: ClaimSource[]) =>
  [...new Map([...sources, ...added].map((ref) => [sourceKey(ref), ref])).values()];
const sourceKinds = claimSourceKinds.map((kind) => ({ value: kind, label: kind.replaceAll('_', ' ') }));

export const topicTimestamp = () => new Date().toISOString().replace(/\.\d{3}Z$/, 'Z');

export function newKnowledgeTopic(projectId: string): KnowledgeTopic {
  return {
    topic_id: '', project_id: projectId, template_id: '', revision: 0, sections: [],
    header: { key: '', title: '', pinned: false, last_updated: '', last_verified: '' },
  };
}

function SourcePicker({ index, claims, known, change }: {
  index: number;
  claims: TopicClaim[];
  known: ClaimSource[];
  change: (claims: TopicClaim[]) => void;
}) {
  const [bullet, setBullet] = React.useState(0);
  const [kind, setKind] = React.useState<ClaimSource['kind']>('task');
  const [id, setId] = React.useState('');
  const selected = Math.min(bullet, claims.length - 1);
  const sources = claims[selected]?.sources || [];
  const source = { kind, id: id.trim() };
  const canAdd = !!source.id && !sources.some((item) => sourceKey(item) === sourceKey(source));
  const suggestions = known.filter((ref) => !sources.some((item) => sourceKey(item) === sourceKey(ref)));
  const setSources = (refs: ClaimSource[]) => change(claims.map((claim, i) => i === selected ? { ...claim, sources: refs } : claim));
  if (!claims.length) return null;
  return <details data-debug-id={`knowledge-source-picker-${index}`} className="group">
    <summary className="cursor-pointer text-label text-muted focus-visible:shadow-focus focus-visible:outline-none">
      Sources · {claims.reduce((count, claim) => count + claim.sources.length, 0)}
    </summary>
    <div className="mt-2 grid gap-2">
      {claims.length > 1 && <Select aria-label="Choose a bullet for sources" value={String(selected)} width="full"
        data-debug-id={`knowledge-source-bullet-${index}`} onChange={(value) => setBullet(Number(value))}
        options={claims.map((claim, i) => ({ value: String(i), label: `${i + 1}. ${claim.text.slice(0, 48)}` }))} />}
      {sources.length > 0 && <div className="flex flex-wrap gap-2">
        {sources.map((ref, i) => <Button key={i} size="sm" variant="secondary"
          data-debug-id={`knowledge-remove-source-${index}-${selected}-${i}`} aria-label={`Remove ${ref.kind} source ${ref.id}`}
          trailing={<Icon name="close" size="sm" />} onClick={() => setSources(sources.filter((_, n) => n !== i))}>
          <Text as="span" role="code-sm" className="min-w-0 break-all">{ref.kind} · {ref.id}</Text>
        </Button>)}
      </div>}
      {suggestions.length > 0 && <div className="flex flex-wrap gap-2" aria-label="Reuse a source">
        {suggestions.map((ref, i) => <Button key={sourceKey(ref)} size="sm" variant="ghost"
          data-debug-id={`knowledge-reuse-source-${index}-${i}`} aria-label={`Add ${ref.kind} source ${ref.id}`}
          leading={<Icon name="plus" size="sm" />} onClick={() => setSources([...sources, ref])}>
          <Text as="span" role="code-sm" className="min-w-0 break-all">{ref.kind} · {ref.id}</Text>
        </Button>)}
      </div>}
      <div className="flex flex-wrap items-center gap-2">
        <Select aria-label="Source type" size="sm" value={kind} options={sourceKinds}
          data-debug-id={`knowledge-source-kind-${index}`} onChange={(value) => setKind(value as ClaimSource['kind'])} />
        <Input aria-label="Source ID" size="sm" value={id} onChange={setId} placeholder="Source ID"
          data-debug-id={`knowledge-source-id-${index}`} className="min-w-0 flex-1" />
        <Button size="sm" variant="secondary" disabled={!canAdd} data-debug-id={`knowledge-add-source-${index}`}
          onClick={() => { setSources([...sources, source]); setId(''); }}>Add source</Button>
      </div>
    </div>
  </details>;
}

function SourceResolution({ original, claims, debugId, onResolve }: {
  original: TopicClaim;
  claims: TopicClaim[];
  debugId: string;
  onResolve: (target: number | null) => void;
}) {
  const [picked, setPicked] = React.useState('');
  const target = claims.length === 1 ? '0' : picked;
  return <div data-debug-id={debugId} className="grid min-w-0 gap-2">
    <Text role="body-sm" className="break-words">{original.text}</Text>
    <ul className="flex flex-wrap gap-2">
      {original.sources.map((source, i) => <li key={i} className="max-w-full">
        <Text as="span" role="code-sm" tone="muted" className="inline-block break-all rounded-[var(--radius-sm)] bg-neutral-soft px-2 py-1">
          {source.kind} · {source.id}
        </Text>
      </li>)}
    </ul>
    <div className="flex flex-wrap items-center gap-2">
      {claims.length > 1 && <Select aria-label="Attach references to a bullet" size="sm" value={target} onChange={setPicked}
        data-debug-id={`${debugId}-target`} options={[
          { value: '', label: 'Choose a bullet' },
          ...claims.map((claim, i) => ({ value: String(i), label: `${i + 1}. ${claim.text.slice(0, 48)}` })),
        ]} />}
      <Button size="sm" variant="secondary" disabled={!target || !claims[Number(target)]}
        data-debug-id={`${debugId}-attach`} onClick={() => onResolve(Number(target))}>Attach references</Button>
      <Button size="sm" variant="ghost" data-debug-id={`${debugId}-remove`} onClick={() => onResolve(null)}>Remove references</Button>
    </div>
  </div>;
}

export default function KnowledgeEditor({ topic, projects, busy, onCancel, onSave }: {
  topic: KnowledgeTopic;
  projects: TopicProject[];
  busy: boolean;
  onCancel: () => void;
  onSave: (topic: KnowledgeTopic, changed: boolean) => void;
}) {
  const [draft, setDraft] = React.useState(topic);
  const nextSection = React.useRef(topic.sections.length);
  const [sections, setSections] = React.useState<SectionDraft[]>(() => topic.sections.map((section, id) => ({
    id, title: section.title, text: formatClaims(section.claims), basis: section.claims, pending: [],
  })));
  const [validation, setValidation] = React.useState('');
  const resolvedSections = React.useMemo(() => sections.map(readSection), [sections]);
  const hasUnresolved = !topic.unreadableSections && resolvedSections.some(({ unresolved }) => unresolved.length > 0);
  const creating = !draft.topic_id;
  const unreadable = !!draft.unreadableSections;
  const patch = (id: number, fields: Partial<SectionDraft>) =>
    setSections((items) => items.map((section) => section.id === id ? { ...section, ...fields } : section));
  const availableProjects = projects.some(({ id }) => id === draft.project_id) || !draft.project_id
    ? projects : [...projects, { id: draft.project_id, label: 'This project' }];
  function save(e: React.FormEvent) {
    e.preventDefault();
    if (hasUnresolved) return;
    const stamp = topicTimestamp();
    const updatedSections = unreadable ? topic.sections : sections.map(({ id, title }, index) => {
      const { claims } = resolvedSections[index];
      const original = topic.sections[id];
      return original && title === original.title && JSON.stringify(claims) === JSON.stringify(original.claims)
        ? original : { title: title.trim(), claims, last_updated: stamp };
    });
    if (!draft.header.title.trim() || updatedSections.some((section) => !section.title.trim() || !section.claims.length)) {
      setValidation('Enter a question and give each section a title and at least one bullet.');
      return;
    }
    if (!creating && draft.header.key === topic.header.key && draft.header.title === topic.header.title &&
        draft.header.last_verified === topic.header.last_verified &&
        JSON.stringify(updatedSections) === JSON.stringify(topic.sections)) { onCancel(); return; }
    setValidation('');
    const slug = draft.header.key.trim() || topicSlug(draft.header.title);
    onSave({
      ...draft,
      header: { ...draft.header, title: draft.header.title.trim(), key: slug, last_updated: stamp },
      sections: updatedSections,
    }, JSON.stringify(updatedSections) !== JSON.stringify(topic.sections));
  }

  const knownSources = addSources([], resolvedSections.flatMap(({ claims }) => claims.flatMap(({ sources }) => sources)));
  return <form onSubmit={save} data-debug-id="knowledge-editor" className="grid gap-5">
    <Text as="h2" role="display">{creating ? 'New topic' : 'Edit topic'}</Text>
    {unreadable && <Alert tone="warning">Some sections could not be opened. You can edit the question or mark it verified, but the answer is read-only.</Alert>}
    {validation && <Alert tone="danger">{validation}</Alert>}
    <label className="grid gap-2">
      <Text as="span" role="label">Question</Text>
      <Input required autoFocus width="full" data-debug-id="knowledge-question" value={draft.header.title}
        onChange={(title) => setDraft((current) => ({ ...current, header: { ...current.header, title } }))} placeholder="What question does this answer?" />
    </label>
    {!unreadable && sections.map((section, i) => {
      const { claims, unresolved } = resolvedSections[i];
      return <fieldset key={section.id} className="grid min-w-0 gap-3 rounded-[var(--radius-lg)] border border-subtle bg-surface p-4">
        <legend className="sr-only">Section {i + 1}</legend>
        <div className="flex items-end gap-2">
          <label className="grid min-w-0 flex-1 gap-2">
            <Text as="span" role="label">Section {i + 1} title</Text>
            <Input width="full" required data-debug-id={`knowledge-section-title-${i}`} value={section.title}
              onChange={(title) => patch(section.id, { title })} placeholder="Section heading" />
          </label>
          <IconButton icon="trash" label={`Remove section ${i + 1}`} variant="ghost"
            data-debug-id={`knowledge-remove-section-${i}`} onClick={() => setSections((items) => items.filter((item) => item.id !== section.id))} />
        </div>
        <label className="grid gap-2">
          <Text as="span" role="label">Section {i + 1} answer</Text>
          <Textarea width="full" rows={4} required value={section.text} data-debug-id={`knowledge-section-answer-${i}`}
            onChange={(text) => patch(section.id, { text })} placeholder="- Start each bullet with a dash" />
          <Text as="span" role="caption" tone="muted">Start a new bullet with a dash and a space.</Text>
        </label>
        <SourcePicker index={i} claims={claims} known={knownSources} change={(basis) => patch(section.id, { basis, pending: unresolved })} />
        {unresolved.length > 0 && <Alert tone="warning" title="Review unassigned references">
          <div className="grid gap-3">
            <Text role="body-sm">Attach these original references to a bullet or remove them before saving.</Text>
            {unresolved.map((original, n) => <SourceResolution key={n + original.text} original={original} claims={claims}
              debugId={`knowledge-unassigned-${i}-${n}`} onResolve={(target) => {
                const basis = claims.map((claim, index) => index === target
                  ? { ...claim, sources: addSources(claim.sources, original.sources) } : claim);
                patch(section.id, { basis, pending: unresolved.filter((_, index) => index !== n) });
              }} />)}
          </div>
        </Alert>}
      </fieldset>;
    })}
    {!unreadable && <div>
      <Button size="sm" variant="secondary" leading={<Icon name="plus" size="sm" />} data-debug-id="knowledge-add-section" onClick={() => {
        const id = nextSection.current++;
        setSections((items) => [...items, { id, title: '', text: '', basis: [], pending: [] }]);
      }}>Add section</Button>
    </div>}
    <details data-debug-id="knowledge-details" className="rounded-[var(--radius-lg)] border border-subtle bg-surface p-4">
      <summary className="cursor-pointer text-label text-primary focus-visible:shadow-focus focus-visible:outline-none">Details</summary>
      <div className="mt-3 grid gap-3">
        <label className="grid gap-1">
          <Text as="span" role="label">Key</Text>
          <Input data-debug-id="knowledge-key" width="full" value={draft.header.key} readOnly={!creating}
            onChange={(key) => setDraft({ ...draft, header: { ...draft.header, key } })} placeholder={topicSlug(draft.header.title)} />
        </label>
        <div className="grid gap-1">
          <Text as="span" role="label" id="knowledge-scope-label">Scope</Text>
          <Select width="full" aria-labelledby="knowledge-scope-label" value={draft.project_id || 'global'}
            disabled={!creating} data-debug-id="knowledge-scope"
            options={[{ value: 'global', label: 'Global' }, ...availableProjects.map(({ id, label }) => ({ value: id, label }))]}
            onChange={(value) => setDraft({ ...draft, project_id: value === 'global' ? '' : value })} />
        </div>
        <label className="grid gap-1">
          <Text as="span" role="label">Role template ID (optional)</Text>
          <Input width="full" data-debug-id="knowledge-template" value={draft.template_id} readOnly={!creating}
            onChange={(template_id) => setDraft({ ...draft, template_id: template_id.trim() })} />
        </label>
      </div>
    </details>
    {hasUnresolved && <Text role="body-sm" tone="warning">Resolve unassigned references before saving.</Text>}
    <div className="flex flex-wrap items-center gap-2 border-t border-subtle pt-4">
      <Button type="submit" variant="secondary" loading={busy} disabled={hasUnresolved} data-debug-id="knowledge-save">Save topic</Button>
      <Button variant="ghost" disabled={busy} onClick={onCancel} data-debug-id="knowledge-cancel">Cancel</Button>
      {!creating && <Button variant="ghost" disabled={busy} data-debug-id="knowledge-verify"
        onClick={() => setDraft({ ...draft, header: { ...draft.header, last_verified: topicTimestamp() } })}>
        {draft.header.last_verified === topic.header.last_verified ? 'Mark verified' : 'Marked verified'}
      </Button>}
    </div>
  </form>;
}
