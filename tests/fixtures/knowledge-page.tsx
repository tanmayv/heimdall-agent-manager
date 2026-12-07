import React from 'react';
import { createRoot } from 'react-dom/client';
import { Provider } from 'react-redux';
import AppShell from '../../src/ui/components/shell/AppShell';
import { ShortcutProvider } from '../../src/ui/services/shortcuts/ShortcutContext';
import { store } from '../../src/ui/store/store';
import { deviceVaultStatusChanged } from '../../src/ui/store/deviceVaultSlice';
import { keyringInstalled, keyringCleared } from '../../src/ui/store/vaultSlice';
import { decryptVaultText, encryptVaultText, setActiveVaultKey } from '../../src/ui/utils/vaultCrypto';
import { importKeyring, serializeKeyringBytes } from '../../src/ui/utils/vaultKeyring';
import type { ClaimSource } from '../../src/ui/api/endpoints/knowledgeTopics';
import '../../src/ui/styles.css';

const key = await importKeyring(serializeKeyringBytes({ userId: 'fixture', vaultId: '7e57000000000001',
  currentEpoch: 1, entries: [{ epoch: 1, key: new Uint8Array(32).fill(0x39) }] }));
const projectId = 'proj_release';
const project = { project_id: projectId, name: 'Release Operations', slug: 'release-operations',
  description: 'Release checks, handoffs, and operating notes.', state: 'active', vcs_kind: 'git',
  updated_at: new Date().toISOString(), bridge_paths: [] };
const otherProject = { ...project, project_id: 'proj_support', name: 'Customer Support', slug: 'customer-support' };
const stamp = (hours: number) => new Date(Date.now() - (hours * 3600 + 30) * 1000).toISOString();
const source = (kind: ClaimSource['kind'], id: string) => ({ kind, id });
const claim = (text: string, ...sources: ClaimSource[]) => ({ text, sources });
const section = (title: string, ...claims: ReturnType<typeof claim>[]) => ({ title, claims, last_updated: stamp(2) });
const task = source('task', 'task_release_checklist');
const file = source('file', 'runbooks/release.md');
const decision = source('decision', 'decision_canary_hold');
type Row = {
  topic_id: string; project_id: string; template_id: string; revision: number;
  archived: boolean; header: string; sealed_key: string; sections: string[]; sealed_health?: string;
};
const rows = new Map<string, Row>();
async function add(slug: string, title: string, answer: ReturnType<typeof section>[], options: {
  project?: string; pinned?: boolean; archived?: boolean; stale?: boolean; age?: number; neverCited?: boolean; broken?: boolean;
} = {}) {
  const topic_id = 'ktop_' + slug;
  rows.set(topic_id, {
    topic_id, project_id: options.project ?? projectId, template_id: '', archived: !!options.archived, revision: 1,
    sealed_key: await encryptVaultText(slug, key),
    header: await encryptVaultText(JSON.stringify({ title, pinned: !!options.pinned, last_updated: stamp(options.age ?? 2), last_verified: stamp(4) }), key),
    sealed_health: await encryptVaultText(JSON.stringify({ possibly_stale: !!options.stale, retrieved_never_cited: !!options.neverCited, malformed: !!options.broken }), key),
    sections: await Promise.all(answer.map((item) => encryptVaultText(JSON.stringify(item), key))),
  });
}
await add('canary', 'How do we verify the canary before rollout?', [
  section('Before rollout',
    claim('Hold the canary at 5% until error rates, latency, and saturation stay within baseline for 30 minutes.', task, file),
    claim('Compare the canary with the same region and traffic profile. A quiet aggregate can hide a noisy region.', file),
    claim('Put the dashboards and the release candidate in the rollout thread before the hold starts.', task)),
  section('When to pause',
    claim('Pause on sustained regressions, missing telemetry, or a new high-severity alert.', decision),
    claim('Name an owner and the next checkpoint in the rollout thread. Resume after the signal is understood.', decision)),
  section('After promotion',
    claim('Watch the same signals through the first traffic peak. Record the final result in the release checklist.', task),
    claim('If the rollout is reverted, note the time and affected cohorts so the follow-up compares like with like.', file)),
  section('Handoff',
    claim('Write down the baseline, what moved, and who is on call for the next checkpoint.', task),
    claim('Leave the rollback decision and verification evidence with the release record.', decision)),
], { pinned: true, age: 2 });
const more = [
  ['rollback', 'When do we roll back a release?', 'Roll back when a customer-facing regression survives one mitigation attempt.'],
  ['handoff', 'What goes in the on-call handoff?', 'Record the active incident, owner, and next checkpoint.'],
  ['freeze', 'When does the release freeze start?', 'The freeze starts at noon local time on the last working day.'],
  ['alerts', 'Who owns the retry alerts?', 'The owning service team keeps the runbook and alert thresholds current.'],
  ['validation', 'Which receipts do we keep?', 'Keep the evidence used to make the release decision.'],
  ['change', 'Where is the change log?', 'Capture user-facing changes in the weekly release note.'],
  ['access', 'Who can approve a production change?', 'A different member of the owning team reviews the change.'],
  ['follow-up', 'What belongs in a release follow-up?', 'Document what changed and schedule a check for recurring failure modes.'],
  ['verification', 'How do we check the rollback path?', 'Rehearse the rollback before the first deployment to production.'],
];
await Promise.all(more.map(([slug, title, text], i) => add(slug, title, [section('Answer', claim(text, file))],
  { age: i + 3, stale: i === 0, neverCited: i === 2, broken: i === 1 })));
await add('triage', 'How do we triage a support escalation?', [section('First response', claim('Name a support owner and link the customer case.', task))], { project: otherProject.project_id, age: 30 });
await add('writing', 'How should we write incident updates?', [section('The short version', claim('Write what happened, who is affected, and when the next update will arrive.', decision))], { project: '', age: 29 });
await add('legacy', 'How did we use the legacy release train?', [section('Retired workflow', claim('This is historical. The weekly release train was replaced by canary promotion.', file))], { archived: true, age: 170 });

const respond = (data: unknown, status = 200) => new Response(JSON.stringify(data), { status, headers: { 'content-type': 'application/json' } });
const actions: string[] = [];
let knowledgeReads = 0;
const originalFetch = window.fetch;
window.fetch = async (input, init) => {
  const url = new URL(input instanceof Request ? input.url : String(input), location.href);
  if (!url.pathname.startsWith('/api/v1/')) return originalFetch(input, init);
  const pathname = url.pathname.slice('/api/v1'.length);
  const params = url.searchParams;
  if (pathname === '/me') return respond({ data: { user_id: 'fixture', display_name: 'Release Operator' } });
  if (pathname === '/vault/directory') {
    // Exercise the actual authenticated shell, but keep the fixture's key local.
    setActiveVaultKey(key);
    store.dispatch(keyringInstalled({ currentEpoch: 1 }));
    store.dispatch(deviceVaultStatusChanged({ status: 'ready', userId: 'fixture' }));
    return new Promise<Response>(() => {});
  }
  if (pathname === '/projects') return respond({ data: [project, otherProject], page: { has_more: false, next_cursor: '' } });
  if (pathname === '/projects/' + projectId) return respond({ data: { project, bridge_paths: [] } });
  if (pathname === '/knowledge-topics') {
    if ((init?.method || (input instanceof Request && input.method)) === 'POST') {
      const { write } = JSON.parse(String(init?.body));
      const row = rows.get(write.topic_id);
      actions.push(write.action);
      if (write.action !== 'create' && (!row || row.revision !== write.expected_revision)) {
        return respond({ error: { message: 'The topic changed.' } }, 409);
      }
      if (write.action === 'create') {
        const id = 'ktop_created';
        rows.set(id, { ...write, topic_id: id, archived: false, revision: 1 });
        return respond({ data: { topic_id: id, revision: 1 } });
      }
      if (write.action === 'archive' || write.action === 'unarchive') row!.archived = write.action === 'archive';
      if (write.header) row!.header = write.header;
      if (write.action === 'replace') row!.sections = write.sections;
      row!.revision += 1;
      return respond({ data: { topic_id: row!.topic_id, revision: row!.revision } });
    }
    knowledgeReads += 1;
    const id = params.get('topic_id');
    const includeArchived = params.get('include_archived') === 'true';
    if (id) {
      const row = rows.get(id);
      return row && (!row.archived || includeArchived) ? respond({ data: row }) : respond({ error: { message: 'Topic not found' } }, 404);
    }
    const idFilter = params.get('project_id');
    return respond({ data: { topics: [...rows.values()].filter((row) =>
      (!row.project_id || row.project_id === idFilter) && (!row.archived || includeArchived))
      .map(({ sections, ...header }) => header), next_id: '' } });
  }
  if (pathname === '/attention') return respond({ data: { counts: { total: 0 }, items: [] } });
  if (pathname === '/settings/experiments') return respond({ data: { flags: [] } });
  return respond({ data: [] });
};

Object.assign(window, {
  knowledgeFixture: {
    actions,
    get knowledgeReads() { return knowledgeReads; },
    async changeTitle(id: string, title: string) {
      const row = rows.get(id)!;
      const header = JSON.parse(await decryptVaultText(row.header, key));
      row.header = await encryptVaultText(JSON.stringify({ ...header, title }), key);
      row.revision += 1;
    },
    async readSections(id: string) {
      return Promise.all(rows.get(id)!.sections.map(async (section) => JSON.parse(await decryptVaultText(section, key))));
    },
    lock() { setActiveVaultKey(null); store.dispatch(keyringCleared()); },
  },
});
createRoot(document.getElementById('root')!).render(<Provider store={store}><ShortcutProvider><AppShell /></ShortcutProvider></Provider>);
