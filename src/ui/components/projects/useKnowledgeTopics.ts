import React from 'react';
import { getKnowledgeTopic, listKnowledgeTopics, type KnowledgeTopic } from '../../api/endpoints/knowledgeTopics';
import type { VaultKeyring } from '../../utils/vaultCrypto';
import { sortTopics } from './knowledgeModel';

export const knowledgeError = (e: unknown) => e instanceof Error ? e.message : 'Could not access knowledge topics.';

async function mapTopics<T>(items: T[], signal: AbortSignal, visit: (item: T) => Promise<void>) {
  let next = 0;
  await Promise.all(Array.from({ length: Math.min(items.length, 6) }, async () => {
    while (next < items.length && !signal.aborted) await visit(items[next++]);
  }));
}

type TopicSnapshot = {
  key: VaultKeyring;
  scope: string;
  rows: KnowledgeTopic[];
  hydrated: Record<string, KnowledgeTopic>;
  unavailable: Set<string>;
  error?: string;
};

export function useKnowledgeTopics(
  key: VaultKeyring | null, projectIds: string[], projectOnly: boolean, revision = 0, showArchived = false,
) {
  const scope = JSON.stringify(projectIds);
  const [snapshot, setSnapshot] = React.useState<TopicSnapshot>();
  const [loadedRevision, setLoadedRevision] = React.useState<number>();
  const current = snapshot?.key === key && snapshot.scope === scope ? snapshot : undefined;

  React.useEffect(() => {
    if (!key) { setSnapshot(undefined); setLoadedRevision(undefined); return; }
    const controller = new AbortController();
    const { signal } = controller;
    const projects = JSON.parse(scope) as string[];
    const load = async () => {
      const rows = new Map<string, KnowledgeTopic>();
      const errors: string[] = [];
      await mapTopics(projects, signal, async (id) => {
        try {
          const topics = await listKnowledgeTopics(id, key, signal, !projectOnly);
          for (const topic of topics) {
            // A project list includes global topics. Only the dedicated global
            // request owns those rows on the account-wide page.
            if (topic.project_id === id || (!projectOnly && projects.length === 1)) rows.set(topic.topic_id, topic);
          }
        } catch (e) {
          if (!signal.aborted) errors.push(knowledgeError(e));
        }
      });
      if (signal.aborted) return;
      const sorted = sortTopics([...rows.values()]);
      setSnapshot({ key, scope, rows: sorted, hydrated: {}, unavailable: new Set(), error: errors[0] });
      setLoadedRevision(revision);
    };
    void load();
    return () => controller.abort();
  }, [key, scope, projectOnly, revision]);

  const headers = current?.rows;
  React.useEffect(() => {
    if (!key || !headers) return;
    const controller = new AbortController();
    const { signal } = controller;
    const topics = projectOnly ? headers.slice(0, 5) : headers;
    // Detail reads use the same sealed API. Bound concurrency, skip locked rows,
    // and leave archived answers unopened until that view is requested.
    void mapTopics(topics.filter((topic) => !topic.locked && (!topic.archived || showArchived)), signal, async (topic) => {
      try {
        const detail = await getKnowledgeTopic(topic.topic_id, key, signal, !!topic.archived);
        if (!signal.aborted) setSnapshot((state) => state?.rows === headers
          ? { ...state, hydrated: { ...state.hydrated, [topic.topic_id]: detail } } : state);
      } catch {
        if (!signal.aborted) setSnapshot((state) => state?.rows === headers
          ? { ...state, unavailable: new Set(state.unavailable).add(topic.topic_id) } : state);
      }
    });
    return () => controller.abort();
  }, [key, headers, projectOnly, showArchived]);

  return {
    rows: current?.rows.map((row) => current.hydrated[row.topic_id] || row) || [],
    hydrated: current?.hydrated,
    unavailable: current?.unavailable,
    loading: !!key && (!current || loadedRevision !== revision),
    error: current?.error,
  };
}
