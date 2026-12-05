import React from 'react';
import { useSelector } from 'react-redux';
import { ButtonLink, Icon, Text } from '@ui';
import { selectActiveVaultKey } from '../../store/vaultSlice';
import { knowledgeHref, shortAnswer } from './knowledgeModel';
import { relativeTime } from './projectModel';
import { useKnowledgeTopics } from './useKnowledgeTopics';

export default function ProjectKnowledgeSection({ projectId }: { projectId: string }) {
  const key = useSelector(selectActiveVaultKey);
  const { rows, hydrated, unavailable, loading, error } = useKnowledgeTopics(key, [projectId], true);
  return <section aria-labelledby="project-knowledge-heading" data-debug-id="project-knowledge-section"
    className="rounded-[var(--radius-lg)] border border-subtle bg-surface-raised">
    <header className="flex items-center justify-between gap-3 px-4 py-3">
      <Text as="h2" id="project-knowledge-heading" role="overline" tone="muted">
        Knowledge{key && !loading && !error ? ` · ${rows.length} ${rows.length === 1 ? 'topic' : 'topics'}` : ''}
      </Text>
      <ButtonLink href={knowledgeHref(projectId)} variant="ghost" size="sm" data-debug-id="project-view-knowledge"
        trailing={<Icon name="arrow-right" size="sm" />}>View all</ButtonLink>
    </header>
    {!key || loading || error || rows.length === 0 ? <Text tone="muted" role="body-sm" className="px-4 pb-4">
      {!key ? 'Unlock the vault to see project knowledge.' : loading ? 'Loading topics…' : error || 'No project topics yet.'}
    </Text> : <ul>
      {rows.slice(0, 5).map((topic) => <li key={topic.topic_id} className="border-t border-subtle">
        <a href={knowledgeHref(projectId, topic.topic_id)} data-debug-id={`project-knowledge-topic-${topic.topic_id}`}
          className="flex min-w-0 items-start justify-between gap-3 px-4 py-2 hover:bg-neutral-soft focus-visible:shadow-focus focus-visible:outline-none">
          <div className="min-w-0">
            <div className="flex min-w-0 items-center gap-2">
              {topic.header.pinned && <Icon name="pin" size="sm" title="Pinned" className="shrink-0 text-muted" />}
              <Text as="span" role="heading" truncate>{topic.header.title}</Text>
            </div>
            <Text as="div" role="body-sm" tone="muted" truncate>
              {shortAnswer(topic) || (topic.locked || unavailable?.has(topic.topic_id) ? 'Answer unavailable'
                : hydrated?.[topic.topic_id] ? 'No answer yet' : 'Loading answer…')}
            </Text>
          </div>
          {topic.header.last_updated && <Text as="span" role="caption" tone="muted" className="shrink-0 pt-1">
            {relativeTime(topic.header.last_updated)}
          </Text>}
        </a>
      </li>)}
    </ul>}
  </section>;
}
