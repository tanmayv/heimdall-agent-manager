import React from 'react';
import { useSelector } from 'react-redux';
import type { Card } from '../../api/endpoints/cards';
import { openKnowledgeTopic, type KnowledgeTopic } from '../../api/endpoints/knowledgeTopics';
import { selectActiveVaultKey } from '../../store/vaultSlice';

export default function KnowledgeTopicPreview({ card }: { card: Card }) {
  const key = useSelector(selectActiveVaultKey);
  const op = card.operations.find((op) => op.op === 'topic.change');
  const change = op?.write;
  const [read, setRead] = React.useState<{ key: typeof key; change: typeof change; topic?: KnowledgeTopic }>();
  React.useEffect(() => {
    if (!key || !change) return;
    let stale = false;
    openKnowledgeTopic({
      topic_id: change.topic_id,
      project_id: card.project_id,
      template_id: '',
      revision: change.expected_revision,
      header: change.header,
      sealed_key: op?.sealed_key,
      sections: change.sections,
    }, key).then((topic) => {
      if (!stale) setRead({ key, change, topic });
    }).catch(() => {
      if (!stale) setRead({ key, change });
    });
    return () => { stale = true; };
  }, [key, change, card.project_id, op?.sealed_key]);
  if (!change) return null;
  if (!key) return <p>Unlock the vault to read the proposed change.</p>;
  if (read?.change !== change || read?.key !== key) return <p>Opening proposed change…</p>;
  const topic = read.topic;
  if (!topic || topic.unreadableSections) return <p>The full proposal could not be opened.</p>;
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
