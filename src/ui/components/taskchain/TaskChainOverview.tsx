import React, { useState, useEffect } from 'react';
import { Badge, Button, IconButton, Modal, ModalBody, ModalFooter, Text } from '@ui';
import { useFetchChainTaskDetailQuery, usePublishTaskChainMutation } from '../../api/endpoints/tasks';
import { ChainDeliveryOverview, ChainDeliveryStrip } from '../delivery/ChainDelivery';
import { useDecryptedIssues } from '../vault/VaultText';
import { TicketBoard } from '../tasks/TicketBoard';
import { TicketView } from '../tasks/TicketView';
import { RequirementsEditorModal } from '../tasks/RequirementsEditorModal';
import { TaskEditModal, type TaskEditField } from '../tasks/TaskEditModal';
import type { TicketOpenFocus } from '../tasks/BoardTicketCard';
import { useChainTickets } from '../tasks/useChainTickets';
import { ticketTabTitle, keyFor } from '../tasks/ticketModel';
import { buildRouteHash, navigateTo } from '../../utils/appLocation';
import { VaultText } from '../vault/VaultText';
import { WorkflowPipelineView } from '../tasks/WorkflowPipelineView';
import { useFetchChainWorkflowRunsQuery } from '../../api/endpoints/workflowRuns';
import { CreateTaskModal } from '../tasks/CreateTaskModal';
import { TaskBoardSkeleton } from '../tasks/TaskBoardSkeleton';
import { ChainStaffingModal } from '../tasks/ChainStaffingModal';
import { useOpenAgentChat } from '../auxiliary/openAgentChatContext';
import { useFetchAgentInstanceQuery, useFetchAgentIdentityQuery } from '../../api/endpoints/agents';
import { actionErrorMessage } from '../tasks/useTaskActions';
import { useIsMobile } from '../shell/responsive';
import type { WorkflowRunView } from '../../api/endpoints/workflowRuns';

/** Run title + status. The title wraps (long IDs/URLs included) so the badge stays inside the card. */
export const WorkflowRunHeader: React.FC<{ run: Pick<WorkflowRunView, 'title' | 'workflow_name' | 'status' | 'execution_no'> }> = ({ run }) => (
  <div className="flex min-w-0 flex-wrap items-start gap-x-2 gap-y-1 px-4 pt-4">
    <VaultText value={run.title || run.workflow_name} fallback="Untitled workflow" className="block min-w-0 max-w-full flex-1 break-words text-sm font-semibold text-primary [overflow-wrap:anywhere]" />
    <Badge tone="neutral">{run.status} · Execution {run.execution_no}</Badge>
  </div>
);

function shellHash(path: string): string {
  return `#${path.startsWith('/') ? path : `/${path}`}`;
}

export interface TaskChainOverviewProps {
  chainId: string;
  focusTaskId?: string;
  isMobile?: boolean;
  embedded?: boolean;
  hideTitleBar?: boolean;
  onClose?: () => void;
  /**
   * Opens a ticket in its own aux tab (REQ-T1). Without it (the Task Chains
   * page has no aux pane) the ticket opens in place and its breadcrumb returns
   * to the board.
   */
  onOpenTicket?: (taskId: string, title: string, focus?: TicketOpenFocus) => void;
  /** Opens a ticket agent’s conversation in Main. Defaults to the chat route. */
  onOpenAgent?: (instanceId: string, name: string) => void;
}

/** The existing chat route: the agent's conversation in Main. */
export function openAgentConversation(instanceId: string, isMobile = false): void {
  if (!instanceId) return;
  navigateTo(buildRouteHash(`/conversations/${encodeURIComponent(instanceId)}`, isMobile ? '' : '?panel=tasks'));
  if (isMobile) window.dispatchEvent(new CustomEvent('heimdall:close-sidebar'));
}

export function InstanceIdLink({ instanceId, displayName }: { instanceId: string; displayName?: string }) {
  const trimmed = String(instanceId || '').trim();
  const openAgentChat = useOpenAgentChat();
  const known = Boolean(String(displayName || '').trim());
  const isMobile = useIsMobile();
  const { data } = useFetchAgentInstanceQuery({ instanceId: trimmed }, { skip: !trimmed || known });
  const inst = data?.instance || null;
  const agentId = String(inst?.agent_id || inst?.agentId || '');
  const instName = String(displayName || '').trim() || inst?.display_name || inst?.displayName || '';

  const { data: agentData } = useFetchAgentIdentityQuery({ agentId }, { skip: !agentId || known || Boolean(instName) });
  const agentName = instName || agentData?.agent?.name || agentData?.agent?.display_name || agentData?.agent?.agent_id || agentId || trimmed;

  if (!trimmed) return null;

  const href = isMobile
    ? shellHash(`/conversations/${encodeURIComponent(trimmed)}`)
    : shellHash(`/conversations/${encodeURIComponent(trimmed)}?panel=tasks`);
  const title = `Open chat with ${trimmed}`;
  return (
    <a
      data-debug-id={`taskchain-instance-link-${trimmed}`}
      href={href}
      title={title}
      onClick={(event) => {
        if (openAgentChat && openAgentChat(trimmed, agentName)) {
          event.preventDefault();
          return;
        }
        if (isMobile) {
          window.dispatchEvent(new CustomEvent('heimdall:close-sidebar'));
        }
      }}
      className="font-mono text-accent underline decoration-dotted underline-offset-2 hover:opacity-80"
    >
      {agentName}
    </a>
  );
}

export const TaskChainOverview: React.FC<TaskChainOverviewProps> = ({
  chainId,
  focusTaskId,
  isMobile = false,
  embedded = false,
  hideTitleBar = false,
  onClose,
  onOpenTicket,
  onOpenAgent,
}) => {
  // Without an aux pane the ticket opens in place; a deep link opens it too.
  const [inlineTicket, setInlineTicket] = useState<{ taskId: string; focus?: TicketOpenFocus } | null>(focusTaskId && !onOpenTicket ? { taskId: focusTaskId } : null);
  const [showDelivery, setShowDelivery] = useState(false);
  const [showNewTaskModal, setShowNewTaskModal] = useState(false);
  const [showStaffing, setShowStaffing] = useState(false);
  const [editing, setEditing] = useState<{ taskId: string; field: TaskEditField } | null>(null);
  const editQuery = useFetchChainTaskDetailQuery(
    { chainId, taskId: editing?.taskId || '' },
    { skip: !chainId || !editing },
  );
  const [publishChain, publishChainState] = usePublishTaskChainMutation();
  const [publishError, setPublishError] = useState('');

  const ctx = useChainTickets(chainId);
  const { chain, tasks, tickets, keys, names, fleets, bridges } = ctx;
  // Plain titles for the delivery page's lists and pickers (titles may be vault-sealed).
  const plainTasks = useDecryptedIssues(tasks);
  const deliveryTaskName = React.useCallback((id: string) => {
    const t = plainTasks.find((x) => x.task_id === id);
    return [keyFor(keys, id), t?.title].filter(Boolean).join(' ') || id;
  }, [plainTasks, keys]);

  const openTicket = React.useCallback(
    (taskId: string, focus?: TicketOpenFocus) => {
      const t = tasks.find((x) => x.task_id === taskId);
      if (onOpenTicket) onOpenTicket(taskId, ticketTabTitle(keyFor(keys, taskId), t?.title || ''), focus);
      else setInlineTicket({ taskId, focus });
    },
    [onOpenTicket, tasks, keys],
  );
  // Stable, so the memoized cards skip re-rendering when nothing they show changed.
  const editTicket = React.useCallback((taskId: string, field: TaskEditField) => setEditing({ taskId, field }), []);

  // A deep link to a task (`?panel=tasks&task=` or /chains/:c/tasks/:t) opens that ticket.
  const consumedFocus = React.useRef('');
  useEffect(() => {
    if (!focusTaskId || consumedFocus.current === focusTaskId) return;
    if (onOpenTicket && !tasks.length) return;
    consumedFocus.current = focusTaskId;
    openTicket(focusTaskId);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [focusTaskId, tasks.length]);

  const openAgent = onOpenAgent || ((instanceId: string) => openAgentConversation(instanceId, isMobile));

  const workflowRunsQuery = useFetchChainWorkflowRunsQuery({ chainId }, {
    skip: !chainId,
    // No poll: workflow_run/stage_changed and task_chain/workflow_* (with run id)
    // invalidate WorkflowRuns:<chain>/<run>; task events still reach Chain:<id>.
    refetchOnReconnect: true,
  });
  const workflowRuns = workflowRunsQuery.currentData?.runs || [];


  if (ctx.isLoading) {
    return (
      <div data-debug-id="taskchain-loading" className="h-full overflow-hidden bg-canvas">
        <TaskBoardSkeleton />
      </div>
    );
  }

  if (ctx.error || !chain) {
    return (
      <div
        data-debug-id="taskchain-error"
        className="m-4 rounded-xl border border-danger/40 bg-danger-soft p-4 text-xs text-danger text-left"
      >
        Failed to load task chain: {String((ctx.error as any)?.message || (ctx.error as any)?.error || ctx.error || 'Not found')}
      </div>
    );
  }

  if (inlineTicket && !onOpenTicket) {
    return (
      <TicketView
        key={inlineTicket.taskId}
        chainId={chainId}
        taskId={inlineTicket.taskId}
        isMobile={isMobile}
        focus={inlineTicket.focus}
        onFocusConsumed={() => setInlineTicket((cur) => (cur ? { taskId: cur.taskId } : cur))}
        onShowBoard={() => setInlineTicket(null)}
        onOpenTicket={(taskId) => setInlineTicket({ taskId })}
        onSwitchTicket={(taskId) => setInlineTicket({ taskId })}
        onOpenAgent={openAgent}
      />
    );
  }

  const currentTasks = tasks.filter((task) => !task.workflow_run_id || workflowRuns.some((run) => run.run_id === task.workflow_run_id && run.execution_no === task.workflow_execution_no));
  const chainIsDraft = String(chain.publishState || chain.publish_state || '').toLowerCase() === 'draft';
  // A draft closed by cancel or archive cannot be published (chain_inactive).
  const chainCanPublish = chainIsDraft && String(chain.status || 'active').toLowerCase() === 'active';
  const editingTask = editQuery.currentData?.task;
  const handlePublishChain = async () => {
    setPublishError('');
    try {
      await publishChain({ chainId, taskTitles: Object.fromEntries(tasks.map((t) => [t.task_id, t.title])) }).unwrap();
    } catch (err) {
      setPublishError(actionErrorMessage(err));
    }
  };

  return (
    <div
      data-debug-id="taskchain-overview-container"
      className="flex h-full w-full flex-col min-w-0 bg-canvas overflow-hidden"
    >
      {!hideTitleBar && (
        <header className="flex shrink-0 items-center justify-between gap-2 border-b border-subtle bg-surface px-4 py-3">
          <div className="flex min-w-0 items-center gap-2">
            <Text as="h2" role="title" truncate>
              {chain.title || 'Untitled chain'}
            </Text>
            <Badge tone="neutral">Mixed work</Badge>
            {chainIsDraft && <Badge tone="neutral">Draft</Badge>}
          </div>
          {onClose && <IconButton icon="close" label="Close task chain" data-debug-id="taskchain-close-btn" variant="ghost" size="sm" onClick={onClose} />}
        </header>
      )}

      <ChainDeliveryStrip chainId={chainId} open={showDelivery} onToggle={() => setShowDelivery((value) => !value)} />
      <div className="min-h-0 flex-1 overflow-y-auto">
        {showDelivery ? <ChainDeliveryOverview key={chainId} chainId={chainId} onOpenTicket={(id) => openTicket(id)} taskName={deliveryTaskName} /> :
          <TicketBoard
            chainId={chainId}
            tasks={tickets}
            summaryTasks={currentTasks}
            keys={keys}
            names={names}
            chainKind={String(chain.kind || '')}
            isMobile={isMobile}
            onOpenTicket={openTicket}
            onEditTicket={editTicket}
            onNewTask={() => setShowNewTaskModal(true)}
            onOpenStaffing={() => setShowStaffing(true)}
            onPublishChain={chainCanPublish ? handlePublishChain : undefined}
            publishingChain={publishChainState.isLoading}
            publishError={publishError}
            hasWorkflowRuns={workflowRuns.length > 0}
            workSlot={
              <div className="flex flex-col gap-4">
                {workflowRunsQuery.error && <Text role="caption" tone="danger">Could not refresh workflows.</Text>}
                {workflowRuns.map((run) => (
                  <section key={run.run_id} data-debug-id={`workflow-run-card-${run.run_id}`} className="min-w-0 rounded-xl border border-subtle bg-surface">
                    <WorkflowRunHeader run={run} />
                    <WorkflowPipelineView
                      chainId={chainId} chain={chain} run={run}
                      tasks={tasks.filter((task) => task.workflow_run_id === run.run_id && task.workflow_execution_no === run.execution_no)}
                      names={names} chainFleets={fleets}
                      expandedTaskId={null} onToggleTask={(taskId) => openTicket(taskId)} onSelectTask={(taskId) => openTicket(taskId)}
                    />
                  </section>
                ))}
              </div>
            }
          />}
      </div>

      {/* Create Task Modal */}
      {showNewTaskModal && (
        <CreateTaskModal
          isOpen={showNewTaskModal}
          chainId={chainId}
          existingTasks={tickets}
          onClose={() => setShowNewTaskModal(false)}
          onSuccess={() => setShowNewTaskModal(false)}
        />
      )}

      {editing && !editingTask && (
        <Modal open title="Edit ticket" onOpenChange={(open) => { if (!open) setEditing(null); }} size="sm">
          <ModalBody>
            {editQuery.isError
              ? <Text role="body-sm" tone="danger">Could not load this ticket.</Text>
              : <Text role="body-sm">Loading ticket…</Text>}
          </ModalBody>
          <ModalFooter>
            <Button variant="secondary" onClick={() => setEditing(null)}>Cancel</Button>
            {editQuery.isError && <Button onClick={() => void editQuery.refetch()}>Retry</Button>}
          </ModalFooter>
        </Modal>
      )}
      {editing && editingTask && editing.field === 'requirements' && (
        <RequirementsEditorModal open onClose={() => setEditing(null)} chainId={chainId} task={editingTask} keys={keys} names={names} />
      )}
      {editing && editingTask && editing.field !== 'requirements' && (
        <TaskEditModal chainId={chainId} task={editingTask} field={editing.field} onClose={() => setEditing(null)} tasks={tickets} chainFleets={fleets} names={names} />
      )}


      <ChainStaffingModal chainId={chainId} open={showStaffing} onClose={() => setShowStaffing(false)} />
    </div>
  );
};

export default TaskChainOverview;
