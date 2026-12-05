import React from 'react';
import { useSelector } from 'react-redux';
import { Icon } from '@ui';
import type { Card, CardOperation, TopicBatchCardOperation } from '../../api/endpoints/cards';
import { openKnowledgeTopic, type KnowledgeTopic } from '../../api/endpoints/knowledgeTopics';
import { decryptVaultText, type VaultKeyring } from '../../utils/vaultCrypto';
import { topicBatchIssueText, type TopicBatchIssue } from '../../api/topicBatchError';
import { selectActiveVaultKey } from '../../store/vaultSlice';

export default function KnowledgeTopicPreview({ card, issues }: { card: Card; issues?: TopicBatchIssue[] }) {
  const key = useSelector(selectActiveVaultKey);
  const batch = card.operations.filter((op): op is TopicBatchCardOperation => op.op === 'topic.batch-change' && Boolean(op.write));
  if (batch.length) return <div className="grid min-w-0 gap-3 text-sm" data-debug-id="knowledge-topic-batch-preview">
    <p className="text-muted">{batch.length === 1 ? 'Approval applies this change.' :
      `Approval applies all ${batch.length} changes together. If one cannot be applied, none are saved.`}</p>
    {card.rationale && key && <TopicReason reason={card.rationale} vaultKey={key} failure="The batch reason could not be opened." />}
    {!key && <p>Unlock the vault to read the proposed titles and answers.</p>}
    <ol className="grid min-w-0 gap-2" aria-label="Proposed topic changes">
      {batch.map((op, index) => <BatchTopicChange key={op.write.topic_id || index} op={op} vaultKey={key}
        index={index} issue={issues?.find((issue) => issue.index === index)} />)}
    </ol>
  </div>;
  const ops = card.operations.filter((op) => op.op === 'topic.change' && op.write);
  const archiveAction = ops[0]?.write?.action;
  const lifecycle = archiveAction === 'archive' || archiveAction === 'unarchive';
  return <div className="grid gap-2 text-sm">
    {lifecycle && <p>{archiveAction === 'archive'
      ? 'Archived topics are hidden from the default topic list and from recall. You can restore them later.'
      : 'Unarchiving returns this topic to topic lists and recall.'}</p>}
    {lifecycle && card.rationale && key && <TopicReason reason={card.rationale} vaultKey={key} failure="The archive reason could not be opened." />}
    {ops.map((op) => <TopicChange key={op.write.topic_id} op={op} project={card.project_id} vaultKey={key} />)}
  </div>;
}

function TopicReason({ reason, vaultKey, failure }: { reason: string; vaultKey: VaultKeyring; failure: string }) {
  const [value, setValue] = React.useState<{ reason: string; vaultKey: VaultKeyring; text?: string }>();
  React.useEffect(() => {
    let stale = false;
    decryptVaultText(reason, vaultKey).then((text) => {
      if (!stale) setValue({ reason, vaultKey, text });
    }).catch(() => {
      if (!stale) setValue({ reason, vaultKey });
    });
    return () => { stale = true; };
  }, [reason, vaultKey]);
  if (value?.reason !== reason || value.vaultKey !== vaultKey) return null;
  return value.text ? <p className="whitespace-pre-wrap break-words">{value.text}</p> : <p>{failure}</p>;
}

function TopicChange({ op, project, vaultKey: key }: { op: CardOperation; project: string; vaultKey?: VaultKeyring | null }) {
  const change = op?.write;
  const [read, setRead] = React.useState<{ key: typeof key; change: typeof change; topic?: KnowledgeTopic }>();
  React.useEffect(() => {
    if (!key || !change) return;
    let stale = false;
    openKnowledgeTopic({
      topic_id: change.topic_id,
      project_id: project,
      template_id: '',
      revision: change.expected_revision,
      header: op.preview_header || change.header,
      sealed_key: op?.sealed_key,
      sections: change.sections,
    }, key).then((topic) => {
      if (!stale) setRead({ key, change, topic });
    }).catch(() => {
      if (!stale) setRead({ key, change });
    });
    return () => { stale = true; };
  }, [key, change, project, op.preview_header, op.sealed_key]);
  if (!change) return null;
  if (!key) return <p>Unlock the vault to read the proposed change for {change.topic_id}.</p>;
  if (read?.change !== change || read?.key !== key) return <p>Opening proposed change…</p>;
  const topic = read.topic;
  if (!topic || topic.unreadableSections) return <p>The full proposal for {change.topic_id} could not be opened.</p>;
  if (change.action === 'archive' || change.action === 'unarchive') {
    return <div>
      <p className="font-semibold">{topic.header.title}</p>
      <p className="text-muted">{topic.header.key}</p>
    </div>;
  }
  return <section className="grid gap-2 text-sm">
    <p className="font-semibold">{topic.header.title}</p>
    <p className="text-muted">{topic.header.key} · {topic.header.pinned ? 'Pinned' : 'Not pinned'}</p>
    <p>{change.action === 'pin' ? (topic.header.pinned ? 'Pin this topic.' : 'Unpin this topic.') :
      change.action === 'metadata' ? 'This updates topic metadata without changing the answer.' : 'This replaces the current answer with the sections below.'}</p>
    {change.action === 'replace' && (topic.sections.length ? topic.sections.map((section, i) =>
      <section key={i} className="grid gap-1">
        <h4 className="font-semibold">{section.title}</h4>
        {section.claims.map((claim, j) => <div key={j}>
          <p className="whitespace-pre-wrap">{claim.text}</p>
          {claim.sources.length > 0 && <p className="break-words text-xs text-muted">
            {claim.sources.map((source) => `${source.kind}:${source.id}`).join(' · ')}
          </p>}
        </div>)}
      </section>) : <p>All answer sections will be removed. The question will remain.</p>)}
  </section>;
}


function BatchTopicChange({ op, vaultKey, index, issue }: {
  op: TopicBatchCardOperation; vaultKey?: VaultKeyring | null; index: number; issue?: TopicBatchIssue;
}) {
  const [read, setRead] = React.useState<{ op: TopicBatchCardOperation; key: VaultKeyring; previous?: string; next?: KnowledgeTopic }>();
  const { write } = op;
  const create = write.action === 'create';
  const metadata = write.action === 'metadata';
  React.useEffect(() => {
    if (!vaultKey) return;
    let stale = false;
    const base = {
      topic_id: write.topic_id, project_id: write.project_id, template_id: write.template_id,
      revision: write.expected_revision, sealed_key: op.sealed_key,
    };
    Promise.all([
      op.previous_header ? openKnowledgeTopic({ ...base, header: op.previous_header }, vaultKey)
        .then((topic) => topic.header.title).catch(() => undefined) : undefined,
      openKnowledgeTopic({ ...base, header: write.header, sections: write.sections ?? [] }, vaultKey).catch(() => undefined),
    ]).then(([previous, next]) => {
      if (!stale) setRead({ op, key: vaultKey, previous, next });
    });
    return () => { stale = true; };
  }, [op, vaultKey, write]);
  const opened = vaultKey && read?.op === op && read.key === vaultKey ? read : undefined;
  const count = op.section_count;
  const unavailable = vaultKey ? (opened ? 'Title could not be opened' : 'Opening title…') : 'Locked';
  return <li className="grid min-w-0 gap-2 rounded-[var(--radius-lg)] border border-subtle p-3"
    data-debug-id={`knowledge-topic-batch-entry-${write.topic_id || `new-${index + 1}`}`}>
    <div className="flex flex-wrap items-baseline justify-between gap-x-3 gap-y-1">
      <p className="text-xs font-semibold text-muted">{index + 1}. {create ? 'New topic' : metadata ? 'Metadata update' : 'Answer replacement'}</p>
      <p className="text-xs text-muted">{count} {count === 1 ? 'section' : 'sections'}{metadata ? ' unchanged' : ''}</p>
    </div>
    <dl className="grid min-w-0 gap-2 sm:grid-cols-2 sm:gap-3">
      {!create && <div className="min-w-0">
        <dt className="text-xs text-muted">Current at proposal</dt>
        <dd className="break-words text-primary">{opened?.previous ?? unavailable}</dd>
      </div>}
      <div className="min-w-0">
        <dt className="text-xs text-muted">{create ? 'Title' : 'Proposed title'}</dt>
        <dd className="break-words font-semibold text-primary">{opened?.next?.header.title ?? unavailable}</dd>
      </div>
    </dl>
    {opened?.next?.unreadableSections ? <p className="text-danger">Some proposed sections could not be opened.</p> : null}
    {opened?.next && !metadata && opened.next.sections.length > 0 && <details className="group">
      <summary data-debug-id={`knowledge-topic-batch-answer-${index + 1}`}
        className="flex min-h-9 cursor-pointer list-none items-center gap-1.5 rounded-[var(--radius-sm)] text-sm text-primary marker:content-none [&::-webkit-details-marker]:hidden">
        <Icon name="chevron-right" size={14} className="shrink-0 text-muted group-open:rotate-90" />
        Proposed answer
      </summary>
      <div className="mt-2 grid min-w-0 gap-3">
        {opened.next.sections.map((section, sectionIndex) => <section key={sectionIndex} className="grid gap-1">
          <h4 className="break-words font-semibold">{section.title}</h4>
          {section.claims.map((claim, claimIndex) => <div key={claimIndex}>
            <p className="whitespace-pre-wrap break-words">{claim.text}</p>
            {claim.sources.length > 0 && <p className="break-words text-xs text-muted">
              {claim.sources.map((source) => `${source.kind}:${source.id}`).join(' · ')}
            </p>}
          </div>)}
        </section>)}
      </div>
    </details>}
    {!metadata && count === 0 && <p className="text-xs text-muted">{create ? 'No answer yet.' : 'All answer sections would be removed.'}</p>}
    {issue && <p role="alert" className="break-words text-sm text-danger">{topicBatchIssueText(issue)}</p>}
  </li>;
}
