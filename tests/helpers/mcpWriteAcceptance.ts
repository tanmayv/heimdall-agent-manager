// chains.update and tasks.update over authenticated HTTP, on one disposable chain.
// Its only worker row is paused before publish, so no task is ever dispatched.
import { check, type nativeMcpHub } from './nativeMcpAcceptance.ts';

type Hub = Awaited<ReturnType<typeof nativeMcpHub>>;
type Launch = { coordinator_agent_id: string; bridge_id: string; provider: string; provider_profile: string; model: string };

export async function mcpWriteAcceptance(h: Hub, token: string, legacy: string, launch: Launch, otherChainId: string) {
  // Reads the refusal text of a call that must not succeed.
  const refused = async (grant: string, name: string, args: unknown) => {
    const r = await h.rpc(grant, 'tools/call', { name, arguments: args });
    if (r.json.error) return `${r.json.error.code} ${r.json.error.message}`;
    return r.json.result?.isError ? r.json.result.content[0].text as string : 'accepted';
  };
  const refuse = async (grant: string, name: string, args: unknown, code: string, label: string) => {
    const got = await refused(grant, name, args); check(got === code, `${label} (${got})`);
  };
  const replays = async (name: string, args: unknown, first: unknown, label: string) =>
    check(JSON.stringify(await h.tool(token, name, args)) === JSON.stringify(first), label);

  const worker = await h.tool(token, 'agents.create', { request_id: 'write-worker', name: 'MCP write acceptance worker', instructions: 'Disposable; never dispatched.', supports: [{ bridge_id: launch.bridge_id, enabled: true, max_instances: 1 }] });
  const { chain_id } = await h.tool(token, 'chains.create', { title: 'MCP write acceptance', description: 'First description', ...launch });
  const chain = async () => (await h.tool(token, 'chains.get', { chain_id })).chain;
  const revision = async () => (await chain()).configuration_revision;

  // chains.update: text edits.
  const draft = await chain();
  check(draft.publish_state === 'draft', 'new chain is a draft');
  const edit = { chain_id, request_id: 'chain-edit', expected_revision: draft.configuration_revision, title: 'MCP write acceptance, edited', description: 'Second description' };
  const edited = await h.tool(token, 'chains.update', edit);
  let row = await chain();
  check(row.title === edit.title && row.description === edit.description && row.configuration_revision !== draft.configuration_revision, 'chains.update stores title and description');
  await replays('chains.update', edit, edited, 'chains.update replay is stable');
  await refuse(token, 'chains.update', { ...edit, title: 'Other' }, 'idempotency_conflict', 'chains.update refuses a changed payload under one request_id');
  await refuse(token, 'chains.update', { ...edit, request_id: 'chain-stale' }, 'revision_conflict: read chains.get again and review what changed, then send its configuration_revision as expected_revision', 'chains.update refuses a stale revision');
  await refuse(token, 'chains.update', { chain_id: 'chain_missing', request_id: 'chain-missing', expected_revision: row.configuration_revision, title: 'x' }, 'not_found: check chain_id with chains.list', 'chains.update refuses an unknown chain');
  await refuse(legacy, 'chains.update', { ...edit, request_id: 'chain-legacy' }, 'scope_missing', 'legacy grant cannot update chains');
  await h.tool(token, 'chains.update', { chain_id, request_id: 'chain-clear', expected_revision: await revision(), description: '' });
  row = await chain();
  check(row.title === edit.title && !row.description, 'chains.update clears the description and keeps the title');
  await refuse(token, 'chains.update', { chain_id, request_id: 'chain-draft-cancel', expected_revision: row.configuration_revision, action: 'cancel' }, 'conflict: chain_draft', 'chains.update refuses to close a draft chain');

  // tasks.update on a draft task.
  const { provider, provider_profile, model, bridge_id } = launch;
  const fleet = async (request_id: string, extra = {}) => h.tool(token, 'chains.configure', { chain_id, action: 'fleet', request_id, expected_revision: await revision(), agent_id: worker.agent_id, bridge_id, provider, provider_profile, model, capacity: 1, ...extra });
  await fleet('write-fleet');
  await fleet('write-fleet-pause', { paused: true });
  const created = await h.tool(token, 'tasks.create', { chain_id, request_id: 'write-task', title: 'Draft title', goal: 'Draft goal', acceptance: ['Draft acceptance'], assignee_agent_id: worker.agent_id, bridge_id, requires_user_approval: false });
  const task_id = created.task_id; check(typeof task_id === 'string', 'MCP creates a draft task');
  const task = async () => (await h.tool(token, 'tasks.get', { chain_id, task_id })).tasks[0];
  const before = await task();
  const change = { chain_id, task_id, request_id: 'task-edit', expected_revision: before.revision, title: 'Edited title', description: 'Edited description', priority: 'p0' };
  const changed = await h.tool(token, 'tasks.update', change);
  const after = await task();
  check(after.title === change.title && after.description === change.description && after.priority === 'p0' && after.revision !== before.revision, 'tasks.update stores title, description and priority');
  await replays('tasks.update', change, changed, 'tasks.update replay is stable');
  await refuse(token, 'tasks.update', { ...change, title: 'Other' }, 'idempotency_conflict', 'tasks.update refuses a changed payload under one request_id');
  await refuse(token, 'tasks.update', { ...change, request_id: 'task-stale' }, 'revision_conflict: read tasks.get again and review what changed, then send its revision as expected_revision', 'tasks.update refuses a stale revision');
  await refuse(token, 'tasks.update', { ...change, request_id: 'task-wrong-chain', chain_id: otherChainId, expected_revision: after.revision }, 'not_found: check chain_id and task_id with tasks.list', 'tasks.update refuses a task of another chain');
  await refuse(legacy, 'tasks.update', { ...change, request_id: 'task-legacy' }, 'scope_missing', 'legacy grant cannot update tasks');
  await refuse(token, 'tasks.update', { chain_id, task_id, request_id: 'task-no-reason', expected_revision: after.revision, goal: 'Edited goal' }, '-32602 invalid_arguments: reason is required', 'tasks.update needs a reason for a new goal');
  await h.tool(token, 'tasks.update', { chain_id, task_id, request_id: 'task-goal', expected_revision: after.revision, goal: 'Edited goal', acceptance: ['Edited acceptance'], reason: 'Synthetic requirement change' });
  const goal = await task();
  check(JSON.stringify(goal).includes('Edited goal') && JSON.stringify(goal).includes('Edited acceptance'), 'tasks.update stores goal and acceptance with a reason');
  await h.tool(token, 'tasks.update', { chain_id, task_id, request_id: 'task-user', expected_revision: goal.revision, reviewers: ['user'] });
  check((await task()).requires_user_approval === true, 'tasks.update turns on user approval for the user reviewer');

  // chains.update: lifecycle. Cancelling closes the open task.
  await h.tool(token, 'chains.configure', { chain_id, action: 'publish', request_id: 'write-publish', expected_revision: await revision() });
  row = await chain(); check(row.publish_state === 'published', 'disposable chain is published');
  const act = async (action: string) => { await h.tool(token, 'chains.update', { chain_id, request_id: 'chain-' + action, expected_revision: await revision(), action }); return (await chain()).status; };
  const incomplete = { chain_id, request_id: 'chain-complete', expected_revision: row.configuration_revision, action: 'complete', work_revision: row.work_revision, summary: 'Must not complete' };
  await refuse(token, 'chains.update', incomplete, 'chain_incomplete', 'chains.update refuses to complete a chain with open work');
  check(await act('archive') === 'archived', 'chains.update archives the chain');
  check(await act('reopen') === 'active', 'chains.update reopens the archived chain');
  check(await act('cancel') === 'cancelled', 'chains.update cancels the chain');
  check((await task()).state === 'cancelled', 'cancelling the chain cancels its open task');
  await refuse(token, 'chains.update', { chain_id, request_id: 'chain-after-cancel', expected_revision: await revision(), action: 'reopen' }, 'conflict: invalid_transition', 'a cancelled chain cannot be reopened');
  return { write_chain_id: chain_id, write_task_id: task_id };
}
