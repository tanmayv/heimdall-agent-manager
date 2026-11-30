import { useEffect, useRef, useState, useSyncExternalStore } from 'react';
import { useDispatch, useSelector } from 'react-redux';
import { Button, Icon, Menu, Modal, ModalBody, ModalFooter } from '@ui';
import type { AttentionBlockerItem, AttentionItem, AttentionMessageItem, AttentionPlanRef } from '../../api/endpoints/attention';
import { chatEndpoints, extractMessageArtifactIds, useFetchConversationMessagesQuery, useMarkConversationReadMutation, useSendConversationMessageMutation } from '../../api/endpoints/chats';
import { useGetAgentBlockersQuery, useResolveAgentBlockerMutation } from '../../api/endpoints/extension';
import { useFetchTaskFacetQuery } from '../../api/endpoints/tasks';
import { heimdallApi } from '../../api/heimdallApi';
import { conversationOptionsRevision, subscribeConversationOptions } from '../../api/conversationMessageEvents';
import { acceptCard, cancelTask, rejectCard, snoozeCard } from '../../services/attention/attentionActions';
import { type ActionScheduler } from '../../services/attention/actionScheduler';
import { snoozePresets, toHubTimestamp } from '../../services/attention/snoozePresets';
import { selectIsVaultUnlocked } from '../../store/vaultSlice';
import { appendArtifactLinks } from '../../utils/artifactUpload';
import { openArtifactPage } from '../../utils/artifactPage';
import { buildRouteHash, navigateTo } from '../../utils/appLocation';
import { decryptVaultText, getActiveVaultKey, isVaultArmored } from '../../utils/vaultContent';
import { useArtifactPreview } from '../ArtifactAttachmentPreview';
import { messageOptionsEligible, visibleMessageOptions } from '../chat/types';
import { DecryptedMarkdown, useDecryptedText } from '../vault';
import { BLOCKER_RESOLVE_CONFIRM_MS } from './AgentBlockerCard';
import { AttentionComposer, type ComposerSubmit } from './AttentionComposer';
import { hideKey } from './attentionModel';
import { cardChainId, cardGist, cardText, namedLinks, type CompactLink } from './compactCardModel';

const REASONS = ['Clarify the recommendation', 'Address the risks', 'Provide more evidence'];
const chip = 'inline-flex min-h-9 max-w-full items-center gap-1 rounded-full border border-subtle px-3 text-[13px] font-medium text-accent hover:bg-neutral-soft';
type Panel = 'changes' | 'answer' | 'reply' | 'snooze' | 'cancel' | 'memories' | null;

function useVisible() {
  const node = useRef<HTMLElement>(null);
  const [visible, setVisible] = useState(false);
  useEffect(() => {
    if (!node.current) return;
    if (!('IntersectionObserver' in window)) { setVisible(true); return; }
    const observer = new window.IntersectionObserver((entries) => setVisible(Boolean(entries.at(-1)?.isIntersecting)));
    observer.observe(node.current);
    return () => observer.disconnect();
  }, []);
  return { node, visible };
}

export function CardName({ value, fallback, max = 90, refs }: {
  value?: string; fallback: string; max?: number; refs?: readonly unknown[];
}) {
  const decoded = useDecryptedText(value);
  if (decoded.isLocked) return <span data-debug-id="attention-locked-name">Encrypted · vault locked</span>;
  return <>{cardText(decoded.text, max, refs) || fallback}</>;
}

function Shot({ id, index, debug }: { id: string; index: number; debug: string }) {
  const unlocked = useSelector(selectIsVaultUnlocked);
  const [open, setOpen] = useState(false);
  useEffect(() => { if (!unlocked) setOpen(false); }, [unlocked]);
  // Empty id prevents both metadata and blob requests while locked.
  const preview = useArtifactPreview({ artifactId: unlocked ? id : '' });
  if (unlocked && preview.meta && !preview.isImage) return null;
  const url = unlocked ? preview.contentUrl : '';
  const label = `Screenshot ${index + 1}`;
  return (
    <>
      <button type="button" aria-label={`Enlarge ${label.toLowerCase()}`} data-debug-id={`${debug}-shot-${index}`}
        className="grid h-20 w-24 shrink-0 place-items-center overflow-hidden rounded-lg border border-subtle bg-surface text-xs text-muted sm:w-32"
        onClick={() => setOpen(true)} disabled={!url}>
        {url ? <img src={url} alt={label} className="h-full w-full object-cover object-top" /> :
          <span className="px-1">{!unlocked || preview.locked ? 'Vault locked' : preview.error ? 'Unavailable' : 'Loading…'}</span>}
      </button>
      {open && url ? (
        <Modal open title={label} size="xl" onOpenChange={setOpen} data-debug-id={`${debug}-screenshot`}>
          <ModalBody><img src={url} alt={label} className="mx-auto max-h-[72svh] max-w-full object-contain" /></ModalBody>
        </Modal>
      ) : null}
    </>
  );
}

function Plan({ chainId, plan, onClose }: { chainId: string; plan: AttentionPlanRef; onClose: () => void }) {
  const result = useFetchTaskFacetQuery({ chainId, taskId: plan.task_id, attemptNo: plan.attempt_no, kind: 'plan' });
  const content = result.currentData?.facet?.content;
  return (
    <Modal open title={cardText(plan.label, 40, [plan.task_id]) || 'Plan'} size="lg" onOpenChange={(open) => { if (!open) onClose(); }} data-debug-id="attention-plan">
      <ModalBody>
        {typeof content === 'string' && content ? <DecryptedMarkdown source={content} /> :
          <p role="status">{result.isFetching ? 'Loading plan…' : 'This plan is unavailable.'}</p>}
      </ModalBody>
    </Modal>
  );
}

function Gist({ lines, debug }: { lines: string[]; debug: string }) {
  const viewport = useRef<HTMLDivElement>(null);
  const content = useRef<HTMLDivElement>(null);
  const [expand, setExpand] = useState(false);
  const [overflow, setOverflow] = useState(false);
  useEffect(() => {
    const box = viewport.current;
    const body = content.current;
    if (!box || !body || expand) return;
    const measure = () => setOverflow(body.scrollHeight > box.clientHeight);
    measure();
    if (!window.ResizeObserver) return;
    const observer = new window.ResizeObserver(measure);
    observer.observe(box);
    observer.observe(body);
    return () => observer.disconnect();
  }, [expand, lines.join('\n')]);
  return (
    <div className="text-sm leading-5 text-muted">
      <div ref={viewport} id={`${debug}-gist`} className={expand ? '' : 'max-h-36 overflow-hidden'}>
        <div ref={content} className="break-words">{lines.map((line, i) => <p key={i}>{line}</p>)}</div>
      </div>
      {overflow || expand ? <Button size="sm" variant="ghost" data-debug-id={`${debug}-gist-toggle`}
        aria-expanded={expand} aria-controls={`${debug}-gist`} onClick={() => setExpand(!expand)}>{expand ? 'Show less' : 'Read full gist'}</Button> : null}
    </div>
  );
}

function maskToolRefs(text: string, refs: readonly unknown[]): string {
  return refs.reduce<string>((out, value) =>
    typeof value === 'string' && value.length >= 5 ? out.replaceAll(value, '[id]') : out, text);
}

function BlockerInput({ item, expanded, onToggle, onOpen, blocker, loading, debug }: {
  item: AttentionBlockerItem;
  expanded: boolean;
  onToggle: () => void;
  onOpen: () => void;
  blocker?: { agent_id: string; input: Record<string, unknown> };
  loading: boolean;
  debug: string;
}) {
  const refs = [item.card_id, blocker?.agent_id, ...Object.values(item.action_refs)];
  const preview = maskToolRefs(item.tool_input_preview || '', refs);
  const input = blocker?.input;
  let details = '';
  if (input) {
    // Keep command whitespace and operands verbatim. Any other arguments remain
    // available as structured text, rather than being omitted by a summary.
    const { command, ...rest } = input;
    const args = Object.keys(rest).length ? JSON.stringify(rest, null, 2) : '';
    details = maskToolRefs(typeof command === 'string' ? [command, args].filter(Boolean).join('\n\n') : JSON.stringify(input, null, 2), refs);
  }
  const incomplete = !preview || item.tool_input_preview_incomplete;
  return (
    <div className="space-y-1">
      {!expanded && preview ? <pre className="whitespace-pre-wrap break-words rounded-lg bg-surface p-2 text-xs text-primary">{preview}</pre> : null}
      {!expanded && incomplete ? <p className="text-xs text-muted">{preview ? 'Preview only. Expand to see the full tool input.' : 'Expand to see the tool input before allowing.'}</p> : null}
      <Button size="sm" variant="ghost" aria-expanded={expanded} data-debug-id={`${debug}-tool-input`} onClick={onToggle}>{expanded ? 'Hide tool input' : 'Show tool input'}</Button>
      {expanded && details.includes('[id]') ? <p className="text-xs text-muted">Hub references are masked here. Open the agent chat to see them.</p> : null}
      {expanded && blocker ? <pre className="max-h-48 overflow-auto whitespace-pre-wrap break-words rounded-lg bg-surface p-2 text-xs text-primary">{details}</pre> : null}
      {expanded && !blocker ? <p role="status" className="text-sm text-muted">{loading ? 'Loading tool input…' : 'Tool input is no longer available.'}</p> : null}
      {(expanded || incomplete || preview.includes('[id]')) ? <Button size="sm" variant="ghost" data-debug-id={`${debug}-tool-open-chat`} onClick={onOpen}>Open agent chat</Button> : null}
    </div>
  );
}

/** The same card, actions and inline image affordances in either surface. */
export function CompactAttentionCard({ members, scheduler, onNavigate, now }: {
  members: AttentionItem[];
  scheduler: ActionScheduler;
  onNavigate?: () => void;
  now: number;
}) {
  const item = members[0];
  const debug = `attention-card-${item.card_id}`;
  const { node, visible } = useVisible();
  const [panel, setPanel] = useState<Panel>(null);
  const [other, setOther] = useState(false);
  const [changesAttempt, setChangesAttempt] = useState<number>();
  const [menu, setMenu] = useState(false);
  const [plan, setPlan] = useState<AttentionPlanRef | null>(null);
  const [expanded, setExpanded] = useState(false);
  const [busy, setBusy] = useState(false);
  const pending = useRef(false);
  const [error, setError] = useState('');
  const [sendMessage] = useSendConversationMessageMutation();
  const [markRead] = useMarkConversationReadMutation();
  const [resolve] = useResolveAgentBlockerMutation();
  const unlocked = useSelector(selectIsVaultUnlocked);
  const dispatch = useDispatch<any>();
  const task = item.kind === 'task' ? item : null;
  const attempt = task?.action_refs.attempt_no;
  const reviewAttempt = typeof attempt === 'number' && Number.isSafeInteger(attempt) && attempt >= 0 ? attempt : undefined;
  const permission = item.kind === 'agent_blocker' && item.reason === 'permission' ? item : null;
  const blockerQuery = useGetAgentBlockersQuery(permission?.action_refs.agent_instance_id || '', { skip: !permission || !expanded });
  const blocker = blockerQuery.currentData?.blockers.find((row) => row.blocker_id === permission?.action_refs.blocker_id);
  const message = item.kind === 'message' ? item : null;
  const conversationId = message?.action_refs.conversation_id ?? '';
  // Share the newest canonical page with the chat pane so opening the tray
  // does not give the pane and card different option-freshness revisions.
  const latest = useFetchConversationMessagesQuery({ conversationId }, { skip: !visible || !message, refetchOnMountOrArgChange: true });
  const revision = useSyncExternalStore(subscribeConversationOptions, () => conversationOptionsRevision(conversationId), () => 0);
  const source = latest.currentData?.messages?.find((row: any) => row.message_id === message?.action_refs.message_id);
  const messageActive = source && messageOptionsEligible({ isLatestMessage: source.is_latest_message, optionsRevision: source.optionsRevision, questionAnswer: source.question_answer }, revision);
  const messageChoices = messageActive ? visibleMessageOptions(source, unlocked && Boolean(getActiveVaultKey())).slice(0, 4) : [];
  const grouped = item.kind === 'memory' && members.length > 1;
  const chain = cardChainId(item);
  const refs = [item.card_id, chain, ...Object.values(item.action_refs)];
  const messageText = useDecryptedText(messageActive ? source.body : '');
  const gist = cardGist(item);
  if (messageActive && messageText.isArmored && unlocked && !messageText.isDecrypting && !messageText.isLocked) {
    const line = cardText(messageText.text.split(/\r?\n/)[0], 120, refs);
    if (line && !line.startsWith('[Encrypted')) gist.splice(0, 1, line);
  }
  const shotRefs: unknown[] = Array.isArray(item.shots) ? item.shots : [];
  const attachments: unknown[] = messageActive ? extractMessageArtifactIds(source) ?? [] : [];
  const shots = [...new Set([...shotRefs, ...attachments].filter((id): id is string => typeof id === 'string' && /^art_[a-z0-9_-]+$/i.test(id)))].slice(0, 3);
  const kind = item.type ?? (item.kind === 'agent_blocker' ? 'allow' : item.kind === 'message' ? 'answer' : item.kind === 'memory' ? 'approve' : 'fix');
  const links = namedLinks(item);
  // While the linked message is live its chat controls are the only answer control.
  const linkedChat = task?.action_refs.message_id && task.action_refs.agent_instance_id ? task.action_refs : null;
  const approvalContext = item.kind === 'approval' ? item.action_refs : null;
  const approvalHref = approvalContext ? buildRouteHash(
    approvalContext.task_id && chain ? `/chains/${encodeURIComponent(chain)}/tasks/${encodeURIComponent(approvalContext.task_id)}` :
      approvalContext.agent_instance_id ? `/conversations/${encodeURIComponent(approvalContext.agent_instance_id)}` :
      chain ? `/chains/${encodeURIComponent(chain)}` : '/library', '') : '';
  const setDialog = (next: Panel) => { setOther(false); setPanel(next); setError(''); if (next === 'changes') setChangesAttempt(reviewAttempt); };
  const invalidate = (refreshAttention = false) => dispatch(heimdallApi.util.invalidateTags([
    { type: 'Cards', id: 'LIST' }, { type: 'Task', id: 'LIST' }, { type: 'Chain', id: 'LIST' },
    ...(refreshAttention ? [{ type: 'Attention' as const, id: 'ALL' }] : []),
  ]));

  const run = async (operation: () => Promise<unknown>, rows: AttentionItem[] = [item], keepPanel = false) => {
    if (pending.current) return;
    pending.current = true;
    setBusy(true);
    setError('');
    try {
      await operation();
      for (const row of rows) scheduler.settle(hideKey(row));
      if (rows.length) invalidate();
      if (!keepPanel) setPanel(null);
      return true;
    } catch {
      setError('Could not complete the action. Try again or open the source.');
      return false;
    } finally {
      pending.current = false;
      setBusy(false);
    }
  };

  const schedule = (label: string, send: (keepalive: boolean) => Promise<void>) => {
    setPanel(null);
    scheduler.schedule({ cardId: hideKey(item), label, run: async (keepalive) => { await send(keepalive); invalidate(); } });
  };

  const goto = (path: string, search = '') => {
    navigateTo(buildRouteHash(path, search));
    onNavigate?.();
  };
  const openSource = () => {
    if (task) goto(`/chains/${encodeURIComponent(task.action_refs.chain_id)}/tasks/${encodeURIComponent(task.action_refs.task_id)}`, item.reason === 'placement' ? 'placement=1' : '');
    else if (item.kind === 'memory') goto(`/memory/${encodeURIComponent(item.action_refs.memory_id)}/edit`);
    else if (item.action_refs.agent_instance_id) goto(`/conversations/${encodeURIComponent(item.action_refs.agent_instance_id)}`, item.reason === 'terminal_prompt' ? 'panel=terminal' : '');
  };
  const openLink = async (link: CompactLink) => {
    if (link.kind === 'artifact') { openArtifactPage(link.id); onNavigate?.(); }
    else if (link.kind === 'plan') setPlan(link.plan);
    else if (link.kind === 'task') {
      const targetChain = task?.action_refs.task_id === link.id ? chain : item.link_task_chains?.[link.id];
      if (!targetChain) { setError('This ticket is unavailable.'); return; }
      goto(`/chains/${encodeURIComponent(targetChain)}/tasks/${encodeURIComponent(link.id)}`, item.reason === 'placement' && task?.action_refs.task_id === link.id ? 'placement=1' : '');
    } else if (link.kind === 'chat') {
      const agentInstanceId = message?.action_refs.conversation_id === link.id ? message.action_refs.agent_instance_id :
        task?.action_refs.conversation_id === link.id ? task.action_refs.agent_instance_id : undefined;
      if (agentInstanceId) { goto(`/conversations/${encodeURIComponent(agentInstanceId)}`); return; }
      try {
        const { conversation } = await dispatch(chatEndpoints.endpoints.fetchConversation.initiate({ conversationId: link.id }, { subscribe: false })).unwrap();
        const instance = conversation?.agent_instance_id || conversation?.agentInstanceId;
        if (!instance) throw new Error('Missing conversation');
        goto(`/conversations/${encodeURIComponent(instance)}`);
      } catch { setError('Could not open this chat.'); }
    }
  };

  const reply = async (row: AttentionMessageItem, body: string, artifactIds: string[] = []) => {
    await sendMessage({ conversationId: row.action_refs.conversation_id, body, artifactIds }).unwrap();
    // The reply is already sent. A read-receipt failure must not invite a duplicate send.
    void markRead({ conversationId: row.action_refs.conversation_id });
  };
  const choose = (option: string) => {
    if (!message || revision !== conversationOptionsRevision(conversationId)) return;
    const key = getActiveVaultKey();
    void run(async () => {
      const body = isVaultArmored(option) && unlocked && key ? await decryptVaultText(option, key) : option;
      if ((key && key !== getActiveVaultKey()) || isVaultArmored(body) || revision !== conversationOptionsRevision(conversationId)) throw new Error('Question changed');
      await reply(message, body);
    });
  };

  const submit = async ({ text, attachments }: ComposerSubmit) => {
    const body = appendArtifactLinks(text, attachments.map((attachment) => attachment.link)).trim();
    const sent = await run(async () => {
      if (panel === 'changes') {
        if (changesAttempt === undefined) throw new Error('Missing review attempt');
        await rejectCard(item.card_id, false, { summary: body, expected_attempt_no: changesAttempt });
      } else if (task) await acceptCard(item.card_id, false, { note: body, expected_block: task.action_refs.block_id });
      else if (message && messageActive && conversationOptionsRevision(conversationId) === revision) {
        await reply(message, text || body, attachments.map((attachment) => attachment.id));
      } else throw new Error('Question changed');
    });
    if (!sent) throw new Error('Could not send. Your draft was kept.');
  };
  const decide = (decision: 'allow' | 'deny') => {
    if (item.kind !== 'agent_blocker') return;
    void run(async () => {
      await resolve({ instanceId: item.action_refs.agent_instance_id, blockerId: item.action_refs.blocker_id, decision }).unwrap();
    }).then((sent) => { if (sent) scheduler.recheckAfter(hideKey(item), BLOCKER_RESOLVE_CONFIRM_MS); });
  };
  const batch = async (rows: AttentionItem[], action: (row: AttentionItem) => Promise<void>, keepPanel = false) => {
    // Each member has its own guard. Keep any failed member available to retry.
    await run(async () => {
      const results = await Promise.allSettled(rows.map(async (row) => {
        await action(row);
        scheduler.settle(hideKey(row));
      }));
      if (results.some((result) => result.status === 'fulfilled')) invalidate(true);
      if (results.some((result) => result.status === 'rejected')) throw new Error('A proposal changed');
    }, [], keepPanel);
  };
  const decideMemories = async (rows: AttentionItem[], approve: boolean) => {
    await batch(rows, (row) => approve ? acceptCard(row.card_id, false) : rejectCard(row.card_id, false), panel === 'memories');
  };

  return (
    <article ref={node} data-debug-id={debug} data-attention-card-type={kind}
      className="min-w-0 select-text space-y-2 rounded-[var(--radius-lg)] border border-subtle bg-surface-raised p-4 text-left">
      <h3 className="break-words text-[15px] font-semibold leading-[22px] text-primary">
        {grouped ? `${members.length} memory proposals` :
          <CardName key={item.sealed_title || item.headline} value={item.sealed_title || item.headline} refs={refs} fallback="Needs your attention" />}
      </h3>
      {grouped ? <p className="line-clamp-3 text-sm text-muted">Save all proposals, or open the group to pick one at a time.</p> :
        <Gist lines={gist} debug={debug} />}
      {item.plan_stale ? <p role="status" className="text-sm text-warning">The plan changed. Ask for a new plan review before approving.</p> : null}
      {visible && shots.length ? <div aria-label="Screenshots" className="flex flex-wrap gap-1.5">{shots.map((id, i) => <Shot key={id} id={id} index={i} debug={debug} />)}</div> : null}
      {links.length > 0 && !grouped ? (
        <div className="flex flex-wrap items-center gap-1.5" aria-label="Related links">
          {links.map((link) => <button key={`${link.kind}:${link.id}`} type="button" className={chip} data-debug-id={`${debug}-link-${link.kind}-${link.id}`} onClick={() => void openLink(link)}>{link.label}<Icon name="arrow-right" size={12} /></button>)}
          {(item.plan_count ?? 0) > 1 ? <span className="text-xs text-muted">{item.plan_count} plans{item.plan_count! > 3 ? ' · More in the ticket' : ''}</span> : null}
        </div>
      ) : null}
      {permission ? <BlockerInput item={permission} expanded={expanded} onToggle={() => setExpanded(!expanded)} onOpen={openSource}
        blocker={blocker} loading={blockerQuery.isFetching} debug={debug} /> : null}
      <div className="flex flex-wrap items-center gap-2">
        {task && kind === 'approve' ? (
          <>
            <Button variant="primary" disabled={busy || item.plan_stale || reviewAttempt === undefined} data-debug-id={`${debug}-approve`} onClick={() => schedule('Approved', (k) => acceptCard(item.card_id, k, { expected_attempt_no: reviewAttempt }))}>Approve</Button>
            <Button disabled={busy || reviewAttempt === undefined} data-debug-id={`${debug}-changes`} onClick={() => setDialog('changes')}>Request changes</Button>
          </>
        ) : null}
        {task && !linkedChat && (kind === 'answer' || (kind === 'fix' && item.primary_op === 'task.answer')) ? (
          <Button variant="primary" disabled={busy} data-debug-id={`${debug}-answer`} onClick={() => setDialog('answer')}>{kind === 'fix' ? 'Give instructions' : 'Answer'}</Button>
        ) : null}
        {task && kind === 'fix' && item.primary_op === 'agent.start' ? (
          <Button variant="primary" disabled={busy} data-debug-id={`${debug}-start`} onClick={() => void run(() => acceptCard(item.card_id, false, { expected_block: task.action_refs.block_id }))}>Start agent</Button>
        ) : null}
        {task && item.reason === 'placement' ? <Button data-debug-id={`${debug}-placement`} onClick={openSource}>Open ticket to repair</Button> : null}
        {linkedChat ? <Button data-debug-id={`${debug}-open-question`} onClick={() => goto(`/conversations/${encodeURIComponent(linkedChat.agent_instance_id!)}`)}>Open chat to answer</Button> : null}
        {message && item.question_group ? <Button data-debug-id={`${debug}-open-question`} onClick={openSource}>Open chat to answer</Button> : message ? (
          <>
            {messageChoices.map((option, i) => <MessageChoice key={i} option={option} index={i} debug={debug} busy={busy} onChoose={() => choose(option)} />)}
            <Button disabled={busy} data-debug-id={`${debug}-reply`} onClick={() => messageActive ? setDialog('reply') : openSource()}>{messageChoices.length ? 'Other…' : messageActive ? 'Reply' : 'Open chat'}</Button>
          </>
        ) : null}
        {item.kind === 'memory' ? (
          <>
            <Button variant="primary" disabled={busy} data-debug-id={`${debug}-memory-approve`} onClick={() => grouped ? void decideMemories(members, true) : schedule('Memory approved', (k) => acceptCard(item.card_id, k))}>{grouped ? 'Approve all' : 'Approve'}</Button>
            <Button disabled={busy} data-debug-id={`${debug}-memory-other`} onClick={() => grouped ? setDialog('memories') : schedule('Memory rejected', (k) => rejectCard(item.card_id, k))}>{grouped ? 'Open to pick' : 'Reject'}</Button>
          </>
        ) : null}
        {item.kind === 'agent_blocker' ? item.reason === 'permission' ? (
          <>
            <Button variant="primary" disabled={busy || !(permission?.tool_input_preview || blocker)} data-debug-id={`${debug}-allow`} onClick={() => decide('allow')}>Allow</Button>
            <Button disabled={busy} data-debug-id={`${debug}-deny`} onClick={() => decide('deny')}>Deny</Button>
          </>
        ) : <Button data-debug-id={`${debug}-terminal`} onClick={openSource}>{item.reason === 'startup' ? 'Open agent' : 'Open terminal'}</Button> : null}
        {approvalContext ? <a href={approvalHref} data-debug-id={`${debug}-open-context`} className={chip} onClick={onNavigate}>Open {approvalHref.endsWith('/library') ? 'library' : 'context'}</a> : null}
        {!approvalContext ? <div className="ml-auto"><Menu align="end" label="More actions" open={menu} onOpenChange={setMenu} trigger={
          <button type="button" aria-label="More actions" data-debug-id={`${debug}-more`} className="ml-auto grid h-10 w-10 place-items-center rounded-full text-muted hover:bg-neutral-soft">
            <Icon name="more-horizontal" size={19} />
          </button>
        }>
          {item.kind !== 'agent_blocker' ? <Menu.Item data-debug-id={`${debug}-snooze`} onClick={() => { setMenu(false); setDialog('snooze'); }}>Snooze…</Menu.Item> : null}
          <Menu.Item data-debug-id={`${debug}-open`} onClick={() => { setMenu(false); if (grouped) setDialog('memories'); else openSource(); }}>Open {task ? 'ticket' : item.kind === 'memory' ? 'memory' : 'chat'}</Menu.Item>
          {task ? <Menu.Item data-debug-id={`${debug}-cancel`} onClick={() => { setMenu(false); setDialog('cancel'); }}>Cancel ticket…</Menu.Item> : null}
        </Menu></div> : null}
      </div>
      {error && !panel ? <p role="alert" className="text-sm text-danger">{error}</p> : null}

      {plan && chain ? <Plan chainId={chain} plan={plan} onClose={() => setPlan(null)} /> : null}
      {panel ? (
        <Modal open title={panel === 'cancel' ? 'Cancel ticket?' : panel === 'snooze' ? 'Snooze until' : panel === 'changes' ? 'Request changes' : panel === 'memories' ? 'Memory proposals' : panel === 'reply' ? 'Reply to the agent' : 'Answer the agent'}
          data-debug-id={`${debug}-dialog-${panel}`} onOpenChange={(open) => { if (!open && !busy) setDialog(null); }}>
          <ModalBody>
            {panel === 'cancel' ? <p className="text-sm text-muted">This cancels the ticket and ends its current work or review.</p> : null}
            {panel === 'snooze' ? <div className="grid gap-2 sm:grid-cols-2">{snoozePresets(new Date(now)).map((preset) =>
              <Button key={preset.id} data-debug-id={`${debug}-snooze-${preset.id}`} onClick={() => grouped
                ? void batch(members, (row) => snoozeCard(row.card_id, toHubTimestamp(preset.until), false))
                : schedule(`Snoozed · ${preset.label.toLowerCase()}`, (k) => snoozeCard(item.card_id, toHubTimestamp(preset.until), k))}>{preset.label}</Button>)}</div> : null}
            {panel === 'changes' && !other ? <div className="grid gap-2">{REASONS.map((reason, i) =>
              <Button key={reason} disabled={busy || changesAttempt === undefined} data-debug-id={`${debug}-reason-${i}`} onClick={() => void run(() => rejectCard(item.card_id, false, { summary: reason, expected_attempt_no: changesAttempt }))}>{reason}</Button>)}
              <Button disabled={busy} data-debug-id={`${debug}-reason-other`} onClick={() => setOther(true)}>Other reason…</Button>
            </div> : null}
            {panel === 'answer' || panel === 'reply' || (panel === 'changes' && other) ?
              <AttentionComposer debugId={`${debug}-composer`} originKind={task ? 'task' : 'conversation'}
                originRef={task?.action_refs.task_id || conversationId}
                placeholder={panel === 'changes' ? 'What should change?' : 'Your reply…'}
                submitLabel={panel === 'changes' ? 'Request changes' : 'Send'}
                onSubmit={submit} onCancel={() => setDialog(null)} /> : null}
            {panel === 'memories' ? <ul className="grid gap-3">{members.map((row) => row.kind === 'memory' ?
              <li key={row.card_id} className="flex flex-wrap items-center gap-2 border-b border-subtle pb-2">
                <span className="min-w-0 flex-1 text-sm"><CardName value={row.sealed_title || row.headline} fallback="Memory proposal" refs={Object.values(row.action_refs)} /></span>
                <Button size="sm" disabled={busy} variant="primary" data-debug-id={`attention-memory-approve-${row.card_id}`} onClick={() => void decideMemories([row], true)}>Approve</Button>
                <Button size="sm" disabled={busy} data-debug-id={`attention-memory-reject-${row.card_id}`} onClick={() => void decideMemories([row], false)}>Reject</Button>
                <Button size="sm" variant="ghost" data-debug-id={`attention-memory-open-${row.card_id}`} onClick={() => goto(`/memory/${encodeURIComponent(row.action_refs.memory_id)}/edit`)}>Open</Button>
              </li> : null)}</ul> : null}
            {error ? <p role="alert" className="mt-2 text-sm text-danger">{error}</p> : null}
          </ModalBody>
          {panel === 'cancel' && task ? <ModalFooter>
            <Button disabled={busy} data-debug-id={`${debug}-keep`} onClick={() => setDialog(null)}>Keep ticket</Button>
            <Button variant="danger" disabled={busy} data-debug-id={`${debug}-cancel-confirm`} onClick={() => void run(() => cancelTask(task.action_refs, false))}>Cancel ticket</Button>
          </ModalFooter> : null}
        </Modal>
      ) : null}
    </article>
  );
}

function MessageChoice({ option, index, debug, busy, onChoose }: { option: string; index: number; debug: string; busy: boolean; onChoose: () => void }) {
  const decoded = useDecryptedText(option);
  const label = decoded.isLocked || decoded.isDecrypting ? '' : cardText(decoded.text, 40);
  return label ? <Button variant="primary" disabled={busy} data-debug-id={`${debug}-option-${index}`} onClick={onChoose}>{label}</Button> : null;
}
