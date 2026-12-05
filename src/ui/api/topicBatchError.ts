import { ApiError } from './cookieFetch.ts';

export type TopicBatchIssue = {
  index: number;
  message: string;
  expected_revision?: number;
  current_revision?: number;
};

export function topicBatchIssues(error: unknown): TopicBatchIssue[] | undefined {
  if (!(error instanceof ApiError) || error.details?.kind !== 'knowledge_topic_batch') return;
  const topics: unknown = error.details.topics;
  if (!Array.isArray(topics) || topics.length === 0 || topics.length > 64) return;
  return topics.filter((issue): issue is TopicBatchIssue => issue &&
    Number.isSafeInteger(issue.index) && issue.index >= 0 && issue.index < 64 &&
    typeof issue.message === 'string' && issue.message.length <= 240);
}

export function topicBatchIssueText(issue: TopicBatchIssue): string {
  if (Number.isSafeInteger(issue.expected_revision) && Number.isSafeInteger(issue.current_revision)) {
    return `This topic is archived or changed (expected revision ${issue.expected_revision}, current ${issue.current_revision}).`;
  }
  return issue.message;
}
