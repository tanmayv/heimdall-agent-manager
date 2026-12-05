import React from 'react';
import { useSelector } from 'react-redux';
import type { Card, CardOperation } from '../../api/endpoints/cards';
import { openKnowledgeTopic, type KnowledgeTopic } from '../../api/endpoints/knowledgeTopics';
import { decryptVaultText, type VaultKeyring } from '../../utils/vaultCrypto';
import { selectActiveVaultKey } from '../../store/vaultSlice';

export default function KnowledgeTopicPreview({ card }: { card: Card }) {
  const key = useSelector(selectActiveVaultKey);
  const ops = card.operations.filter((op) => op.op === 'topic.change' && op.write);
  const archiveAction = ops[0]?.write?.action;
  const lifecycle = archiveAction === 'archive' || archiveAction === 'unarchive';
  return <div className="grid gap-2 text-sm">
    {lifecycle && <p>{archiveAction === 'archive'
      ? 'Archived topics are hidden from the default topic list and from recall. You can restore them later.'
      : 'Unarchiving returns this topic to topic lists and recall.'}</p>}
    {lifecycle && card.rationale && key && <ArchiveReason reason={card.rationale} vaultKey={key} />}
    {ops.map((op) => <TopicChange key={op.write.topic_id} op={op} project={card.project_id} vaultKey={key} />)}
  </div>;
}

function ArchiveReason({ reason, vaultKey }: { reason: string; vaultKey: VaultKeyring }) {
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
  return value.text ? <p className="whitespace-pre-wrap">{value.text}</p> : <p>The archive reason could not be opened.</p>;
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
