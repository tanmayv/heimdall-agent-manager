import { useEffect, useMemo, useRef, useState, useSyncExternalStore } from 'react';
import { useDispatch, useSelector } from 'react-redux';
import { ClosedPrNotice } from '../delivery/ClosedPrNotice';
import { Button, Icon, Menu, Modal, ModalBody, ModalFooter, type IconName } from '@ui';
import { useGetAttentionBodyQuery, type AttentionBlockerItem, type AttentionAssignInput, type AttentionAssignment, type AttentionItem, type AttentionMessageItem, type AttentionMessageRefs, type AttentionPlanRef, type AttentionTaskRefs } from '../../api/endpoints/attention';
import { chatEndpoints, extractMessageArtifactIds, useAnswerCardQuestionMutation, useFetchConversationMessagesQuery, useMarkConversationReadMutation, useSendConversationMessageMutation } from '../../api/endpoints/chats';
import { useGetCardQuery } from '../../api/endpoints/cards';
import { useGetAgentBlockersQuery, useResolveAgentBlockerMutation } from '../../api/endpoints/extension';
import { useGetMemoryQuery } from '../../api/endpoints/memory';
import { useAddTaskCommentMutation, useFetchTaskFacetQuery } from '../../api/endpoints/tasks';
import { heimdallApi } from '../../api/heimdallApi';
import { conversationOptionsRevision, subscribeConversationOptions } from '../../api/conversationMessageEvents';
import { acceptCard, assignAttentionCard, cancelTask, discardCard, markConversationRead, rejectCard, takeBackAttentionCard } from '../../services/attention/attentionActions';
import { type HiddenCards } from '../../services/attention/hiddenCards';
import { selectIsVaultUnlocked } from '../../store/vaultSlice';
import { appendArtifactLinks } from '../../utils/artifactUpload';
import { openArtifactPage, openPlanPage } from '../../utils/artifactPage';
import { buildRouteHash, navigateTo } from '../../utils/appLocation';
import { decryptVaultText, getActiveVaultKey, isVaultArmored } from '../../utils/vaultContent';
import { VaultText } from '../vault/VaultText';
import { resolveCardTitle } from '../../utils/vaultCardOps';
import type { VaultKeyring } from '../../utils/vaultKeyring';
import { useArtifactPreview } from '../ArtifactAttachmentPreview';
import { buildActionFeedback } from '../chat/actionFeedback';
import { parseQuestionGroup, type QuestionSubmission } from '../chat/multiQuestion';
import MultiQuestionForm, { newQuestionFormMemory, type QuestionFormMemory } from '../chat/MultiQuestionForm';
import { messageOptionsEligible, visibleMessageOptions } from '../chat/types';
import { DecryptedMarkdown, useDecryptedText } from '../vault';
import { BLOCKER_RESOLVE_CONFIRM_MS, BoundaryAccessSummary } from './AgentBlockerCard';
import { boundaryAccessChoices, boundaryAccessInput, type BlockerScope } from '../extension/blockersModel';
import { AttentionComposer, type AttentionComposerDraft, type ComposerSubmit } from './AttentionComposer';
import { hideKey, isAssigned, requestHideKey } from './attentionModel';
import { CardBody, followCardLink } from './CardBody';
import KnowledgeTopicPreview from './KnowledgeTopicPreview';
import { cardChainId, cardGist, cardText, chatLead, linkedSource, linksTo, namedLinks, type CompactLink } from './compactCardModel';
import { AssignDialog } from './AssignDialog';

/** An assigned card that its list still returns by then is shown again (its agent stopped at once). */
const ASSIGN_CONFIRM_MS = 4000;

/** Half-filled question forms, so moving to another card does not lose them. Gone with the key when the vault locks. */
const questionForms = new WeakMap<VaultKeyring, Map<string, QuestionFormMemory>>();

function questionFormMemory(key: VaultKeyring, messageId: string): QuestionFormMemory {
  const forms = questionForms.get(key) ?? new Map<string, QuestionFormMemory>();
  questionForms.set(key, forms);
  const memory = forms.get(messageId) ?? newQuestionFormMemory();
  forms.set(messageId, memory);
  return memory;
}

/** Same-origin cookie auth, like the chat pane's attachments (the store's legacy session is not the v1 hub). */
const ARTIFACT_SESSION = { daemonUrl: '', clientToken: '' };

const REASONS = ['Clarify the recommendation', 'Address the risks', 'Provide more evidence'];
const chip = 'inline-flex min-h-9 max-w-full items-center gap-1 rounded-full border border-subtle px-3 text-[13px] font-medium text-accent hover:bg-neutral-soft';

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

/** A sealed chat question: its first line as plain text, else the hub's line. The body under it shows the rest. */
function ChatHeadline({ sealed, fallback, refs }: { sealed: string; fallback: string; refs: readonly unknown[] }) {
  const { text, isLocked } = useDecryptedText(sealed);
  if (isLocked) return <CardName value={sealed} fallback={fallback} />;
  return <>{chatLead(text, refs)?.headline || fallback}</>;
}

/** A screenshot on a card: alone it spans the card's width at its own height; in a pair or more it is a 16:10 cell of a two-column grid. */
function Shot({ id, index, debug, single }: { id: string; index: number; debug: string; single: boolean }) {
  const unlocked = useSelector(selectIsVaultUnlocked);
  const [open, setOpen] = useState(false);
  useEffect(() => { if (!unlocked) setOpen(false); }, [unlocked]);
  // Empty id prevents both metadata and blob requests while locked.
  const preview = useArtifactPreview({ artifactId: unlocked ? id : '', session: ARTIFACT_SESSION });
  if (unlocked && preview.meta && !preview.isImage) return null;
  const url = unlocked ? preview.contentUrl : '';
  const label = `Screenshot ${index + 1}`;
  return (
    <>
      <button type="button" aria-label={`Enlarge ${label.toLowerCase()}`} data-debug-id={`${debug}-shot-${index}`}
        className={`grid w-full place-items-center overflow-hidden rounded-[var(--radius-lg)] border border-subtle bg-surface text-xs text-muted ${single && url ? '' : 'aspect-[16/10]'}`}
        onClick={() => setOpen(true)} disabled={!url}>
        {url ? <img src={url} alt={label} className={single ? 'block h-auto max-h-[420px] w-full object-contain' : 'h-full w-full object-cover object-top'} /> :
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

/** The plan itself, inline on the card: its opening lines at reading size, fading out;
 *  the whole card area opens it full page (PlanViewer). */
function PlanPreview({ chainId, plan, debug }: { chainId: string; plan: AttentionPlanRef; debug: string }) {
  const result = useFetchTaskFacetQuery({ chainId, taskId: plan.task_id, attemptNo: plan.attempt_no, kind: 'plan' });
  const content = result.currentData?.facet?.content;
  const open = () => openPlanPage({ chainId, taskId: plan.task_id, attemptNo: plan.attempt_no });
  if (!(typeof content === 'string' && content)) {
    return result.isFetching ? <p role="status" data-debug-id={`${debug}-plan-preview-loading`} className="text-sm text-muted">Loading the plan…</p> : null;
  }
  return (
    <button type="button" data-debug-id={`${debug}-plan-preview`} aria-label="Open the plan" onClick={open}
      className="group relative block max-h-72 w-full overflow-hidden rounded-[var(--radius-lg)] border border-subtle bg-surface px-4 pb-6 pt-3 text-left hover:border-strong">
      <DecryptedMarkdown source={content} className="pointer-events-none text-sm text-primary [&_h1]:text-lg [&_h2]:text-base" />
      <span aria-hidden="true" className="pointer-events-none absolute inset-x-0 bottom-0 h-16 bg-gradient-to-b from-transparent to-[var(--color-surface)]" />
      <span aria-hidden="true" className="absolute bottom-2 right-3 inline-flex items-center gap-1 text-xs font-medium text-muted group-hover:text-primary">Open plan<Icon name="arrow-right" size={12} /></span>
    </button>
  );
}

/** `bounded` keeps a small surface compact; the deck has room and scrolls instead. */
function Gist({ lines, debug, bounded, onNavigate }: { lines: string[]; debug: string; bounded: boolean; onNavigate?: () => void }) {
  const viewport = useRef<HTMLDivElement>(null);
  const content = useRef<HTMLDivElement>(null);
  const [expand, setExpand] = useState(false);
  const [overflow, setOverflow] = useState(false);
  useEffect(() => {
    const box = viewport.current;
    const body = content.current;
    if (!bounded || !box || !body || expand) return;
    const measure = () => setOverflow(body.scrollHeight > box.clientHeight);
    measure();
    if (!window.ResizeObserver) return;
    const observer = new window.ResizeObserver(measure);
    observer.observe(box);
    observer.observe(body);
    return () => observer.disconnect();
  }, [bounded, expand, lines.join('\n')]);
  return (
    <div className="text-sm leading-5 text-muted">
      <div ref={viewport} id={`${debug}-gist`} className={expand || !bounded ? '' : 'max-h-36 overflow-hidden'}>
        <div ref={content} className="break-words" onClick={(event) => {
          const artifact = (event.target as HTMLElement).closest('[data-artifact-id]')?.getAttribute('data-artifact-id');
          if (artifact) openArtifactPage(artifact);
          followCardLink(event, onNavigate);
        }}>{lines.map((line, i) => <p key={i} dangerouslySetInnerHTML={{ __html: line }} />)}</div>
      </div>
      {overflow || expand ? <Button size="sm" variant="ghost" data-debug-id={`${debug}-gist-toggle`}
        aria-expanded={expand} aria-controls={`${debug}-gist`} onClick={() => setExpand(!expand)}>{expand ? 'Show less' : 'Read full gist'}</Button> : null}
    </div>
  );
}

function DetailsFailed({ debug, retry, busy }: { debug: string; retry: () => void; busy: boolean }) {
  return (
    <p role="alert" data-debug-id={`${debug}-details-failed`} className="flex flex-wrap items-center gap-2 text-sm text-danger">
      The details did not load.
      <Button size="sm" disabled={busy} data-debug-id={`${debug}-details-retry`} onClick={retry}>Retry</Button>
    </p>
  );
}

/** A proposed memory's own words. */
function MemoryAudience({ scope }: { scope: NonNullable<AttentionItem['context']['scope']> }) {
  if (scope.legacy) return <p className="text-sm text-muted">Legacy audience. Review its scope in Memory settings.</p>;
  return (
    <p className="text-sm text-muted">
      {scope.projects[0] ? <>Project <CardName value={scope.projects[0]} fallback="selected project" /></> : 'Global'}
      {' · '}
      {scope.templates[0] ? <>Role <CardName value={scope.templates[0]} fallback="selected role" /></> : 'Any role'}
      {scope.agents?.[0] ? <>{' · '}Agent <CardName value={scope.agents[0]} fallback="selected agent" /></> : null}
    </p>
  );
}

function memoryText(memory: any): string {
  return [memory?.description, memory?.body].filter((part, i, all) => typeof part === 'string' && part.trim() && all.indexOf(part) === i).join('\n\n');
}

/** One proposal in a group card: its title, the start of its text, and Open. */
function GroupedMemory({ row, show, onOpen }: { row: AttentionItem; show: boolean; onOpen: () => void }) {
  const refs = [row.card_id, ...Object.values(row.action_refs)];
  const memoryId = row.kind === 'memory' ? row.action_refs.memory_id : '';
  const memory = useGetMemoryQuery({ memoryId }, { skip: !show || !memoryId });
  const text = memoryText(memory.currentData) || cardGist(row).join(' ');
  // Sealed text decrypts in VaultText; plain text loses its Markdown marks for a two-line preview.
  const preview = !text ? '' : isVaultArmored(text) ? text : maskToolRefs(text.replace(/[#*_`>]+/g, '').replace(/\s+/g, ' ').trim(), refs);
  return (
    <li data-debug-id={`attention-memory-row-${row.card_id}`} className="flex items-start gap-3 px-3 py-2.5">
      <div className="min-w-0 flex-1">
        <p className="truncate text-sm font-semibold text-primary"><CardName value={row.sealed_title || row.headline} fallback="Memory proposal" refs={refs} /></p>
        {preview ? <p className="line-clamp-2 text-sm text-muted"><VaultText value={preview} /></p>
          : show && memory.isFetching ? <p role="status" className="text-sm text-faint">Loading…</p> : null}
      </div>
      <Button size="sm" variant="ghost" data-debug-id={`attention-memory-row-open-${row.card_id}`} onClick={onOpen}>Open</Button>
    </li>
  );
}

/** One proposal of a group, read before it is approved. */
function MemoryText({ memoryId, debug, refs }: { memoryId: string; debug: string; refs: readonly unknown[] }) {
  const unlocked = useSelector(selectIsVaultUnlocked);
  const [open, setOpen] = useState(false);
  const result = useGetMemoryQuery({ memoryId }, { skip: !open || !unlocked });
  const text = unlocked && open ? memoryText(result.currentData) : '';
  return (
    <div className="basis-full">
      <Button size="sm" variant="ghost" aria-expanded={open} disabled={!unlocked} data-debug-id={`${debug}-text`} onClick={() => setOpen(!open)}>{open ? 'Hide text' : 'Show text'}</Button>
      {text ? <CardBody key={text} source={text} debug={debug} refs={refs} /> :
        !open || !unlocked ? null : result.isError ? <DetailsFailed debug={debug} retry={result.refetch} busy={result.isFetching} /> :
          <p role="status" className="text-sm text-muted">{result.isFetching ? 'Loading…' : 'This text is unavailable.'}</p>}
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
      {!expanded && preview ? <pre data-card-text className="select-text whitespace-pre-wrap break-words rounded-lg bg-surface p-2 text-xs text-primary">{preview}</pre> : null}
      {!expanded && incomplete ? <p className="text-xs text-muted">{preview ? 'Preview only. Expand to see the full tool input.' : 'Expand to see the tool input before allowing.'}</p> : null}
      <Button size="sm" variant="ghost" aria-expanded={expanded} data-debug-id={`${debug}-tool-input`} onClick={onToggle}>{expanded ? 'Hide tool input' : 'Show tool input'}</Button>
      {expanded && details.includes('[id]') ? <p className="text-xs text-muted">Hub references are masked here. Open the agent chat to see them.</p> : null}
      {expanded && blocker ? <pre data-card-text className="select-text max-h-48 overflow-auto whitespace-pre-wrap break-words rounded-lg bg-surface p-2 text-xs text-primary">{details}</pre> : null}
      {expanded && !blocker ? <p role="status" className="text-sm text-muted">{loading ? 'Loading tool input…' : 'Tool input is no longer available.'}</p> : null}
      {(expanded || incomplete || preview.includes('[id]')) ? <Button size="sm" variant="ghost" data-debug-id={`${debug}-tool-open-chat`} onClick={onOpen}>Open agent chat</Button> : null}
    </div>
  );
}

/** A quick reply, answer or fix as shown. `number` is its place among the options, and its key in the deck. */
export type CardChoice = { number: number; option: string; label: string; hint?: string; id?: string; recommended?: boolean };
type OfferedOption = { id?: string; label: string };
const CHOICE_LIMIT = 9;

/** Only a choice with a readable label is offered, so neither a tap nor a key sends an answer that is not on screen. */
function useChoices(options: readonly OfferedOption[]): CardChoice[] {
  // A constant number of hooks, whatever the message offers.
  const decoded = Array.from({ length: CHOICE_LIMIT }, (_, i) => useDecryptedText(options[i]?.label)); // eslint-disable-line react-hooks/rules-of-hooks
  return options.flatMap(({ id, label: option }, i) => {
    const { text, isLocked, isDecrypting } = decoded[i];
    const label = isLocked || isDecrypting ? '' : cardText(text, 40);
    return label ? [{ number: i + 1, option, label, id }] : [];
  });
}

type Panel = 'changes' | 'answer' | 'reply' | 'comment' | 'cancel' | 'memories' | 'assign' | null;
export type CardAction = {
  id: string;
  /** Letter key in the deck. */
  key: string;
  label: string;
  icon: IconName;
  tone?: 'success' | 'danger';
  /** Main decisions; the rest are also in the card's more menu. */
  primary?: boolean;
  /** Already a button or a link on the card: not drawn again in the bar, menu or tray. Its letter key stays. */
  keyOnly?: boolean;
  /** The agent the card was assigned to recommends this decision. */
  recommended?: boolean;
  disabled?: boolean;
  run: () => void;
};

/**
 * Everything a card can do, once, for both surfaces: the deck draws the actions
 * as its action bar (with letter keys), the tray as a row.
 */
export function useCardController({ members, hiddenCards, active, onNavigate, onAdvance, onNotice }: {
  members: AttentionItem[];
  hiddenCards: HiddenCards;
  /** The card being looked at: only it loads details. */
  active: boolean;
  onNavigate?: () => void;
  /** Move on after an action that does not settle the card (a comment). */
  onAdvance?: () => void;
  onNotice?: (text: string) => void;
}) {
  const item = members[0];
  const debug = `attention-card-${item.card_id}`;
  const { node, visible: onScreen } = useVisible();
  const visible = active && onScreen;
  const { failures } = useSyncExternalStore(hiddenCards.subscribe, hiddenCards.getSnapshot, hiddenCards.getSnapshot);
  // A card that came back after a failed send opens on the draft it was sent from.
  const [draft, setDraft] = useState(() => failures.get(hideKey(item))?.draft);
  const [panel, setPanel] = useState<Panel>(draft?.panel ?? null);
  const [other, setOther] = useState(draft?.panel === 'changes');
  const [menu, setMenu] = useState(false);
  const [assigning, setAssigning] = useState<AttentionItem | null>(null);
  const [expanded, setExpanded] = useState(false);
  const [error, setError] = useState('');
  const showing = useRef(false);
  useEffect(() => {
    showing.current = active;
    return () => { showing.current = false; };
  }, [active]);
  const [sendMessage] = useSendConversationMessageMutation();
  const [markRead] = useMarkConversationReadMutation();
  const [answerQuestion] = useAnswerCardQuestionMutation();
  const [addComment] = useAddTaskCommentMutation();
  const [resolve] = useResolveAgentBlockerMutation();
  const unlocked = useSelector(selectIsVaultUnlocked);
  const dispatch = useDispatch<any>();
  const task = item.kind === 'task' ? item : null;
  const attempt = task?.action_refs.attempt_no;
  const reviewAttempt = typeof attempt === 'number' && Number.isSafeInteger(attempt) && attempt >= 0 ? attempt : undefined;
  const shown = { attempt: reviewAttempt, block: task?.action_refs.block_id, message: 'message_id' in item.action_refs ? item.action_refs.message_id : undefined };
  const kind = item.type ?? (item.kind === 'agent_blocker' ? 'allow' : item.kind === 'message' ? 'answer' : item.kind === 'memory' ? 'approve' : 'fix');
  const assigned = isAssigned(item);
  const message = item.kind === 'message' ? item : null;
  // While a linked chat message is live, its controls are the only answer control.
  const linkedChat = task?.action_refs.message_id && task.action_refs.agent_instance_id ? task.action_refs : null;
  const question: AttentionMessageRefs | null = assigned ? null : message ? message.action_refs : linkedChat
    ? { conversation_id: linkedChat.conversation_id ?? '', agent_instance_id: linkedChat.agent_instance_id!, message_id: linkedChat.message_id! } : null;
  const optionTask = !assigned && (kind === 'fix' || kind === 'answer') && !linkedChat ? task : null;
  // What the user was looking at when a panel opened. A refetch may put a newer
  // attempt, question or message under the same card; it must not be answered.
  const [seen, setSeen] = useState(shown);
  const permission = item.kind === 'agent_blocker' && item.reason === 'permission' ? item : null;
  // A sandbox's boundary_access request (§5.12): answers with a scope (no project scope for the browser).
  const boundary = item.kind === 'agent_blocker' && (item.reason === 'boundary_access' || item.details?.blocker_kind === 'boundary_access') ? item : null;
  const blockerQuery = useGetAgentBlockersQuery(permission?.action_refs.agent_instance_id || '', { skip: !permission || !expanded || !active });
  const blocker = blockerQuery.currentData?.blockers.find((row) => row.blocker_id === permission?.action_refs.blocker_id);
  const conversationId = question?.conversation_id ?? '';
  // Share the newest canonical page with the chat pane so opening the tray
  // does not give the pane and card different option-freshness revisions.
  const latest = useFetchConversationMessagesQuery({ conversationId }, { skip: !visible || !conversationId, refetchOnMountOrArgChange: true });
  const revision = useSyncExternalStore(subscribeConversationOptions, () => conversationOptionsRevision(conversationId), () => 0);
  const source = question ? latest.currentData?.messages?.find((row: any) => row.message_id === question.message_id) : undefined;
  const messageActive = Boolean(source && messageOptionsEligible({ isLatestMessage: source.is_latest_message, optionsRevision: source.optionsRevision, questionAnswer: source.question_answer }, revision));
  const vaultKey = unlocked ? getActiveVaultKey() : null;
  // A refreshed card brings an equal group; the form keeps its fields (and focus) unless the questions changed.
  const groupKey = question && item.question_group ? JSON.stringify(item.question_group) : '';
  const questionGroup = useMemo(() => groupKey ? parseQuestionGroup({ multi_question: JSON.parse(groupKey) }) : null, [groupKey]);
  // The hub's options carry the ids it accepts; an older hub's are sent as a chat message.
  const offered: OfferedOption[] = !question || item.question_group || !messageActive ? [] :
    item.question_options?.length ? item.question_options.filter((option) => vaultKey || (message && !isVaultArmored(source.body || '') && !isVaultArmored(option.label)))
      : message ? visibleMessageOptions(source, Boolean(vaultKey)).map((label) => ({ label })) : [];
  const links = namedLinks(item);
  // A group draws no links.
  const sourceLinked = members.length === 1 && linksTo(links, linkedSource(item));
  const chatLinked = Boolean(conversationId) && linksTo(links, `chat:${conversationId}`);
  const recommended = item.assignment?.recommended_option_id || item.recommended;
  const verdict = item.assignment?.status === 'returned' ? item.assignment.recommended_option_id : undefined;
  const replies = useChoices(offered.slice(0, CHOICE_LIMIT)).map((choice) => ({ ...choice, recommended: Boolean(recommended) && choice.id === recommended }));
  const taskOptions: CardChoice[] = !optionTask ? [] : (item.options ?? [])
    // The Ticket link already opens it.
    .filter(({ id }) => !(item.hub_options && id === 'open' && sourceLinked))
    .flatMap(({ id, label, hint }, i) => {
      const text = cardText(label, 40);
      return text ? [{ number: i + 1, option: id, label: text, hint: cardText(hint, 80), id, recommended: id === recommended }] : [];
    });
  const choices = optionTask ? taskOptions : replies;
  const grouped = item.kind === 'memory' && members.length > 1;
  const chain = cardChainId(item);
  const approval = item.kind === 'approval' ? item.action_refs : null;
  const automation = item.kind === 'automation' ? item : null;

  const openPanel = (next: Panel) => {
    setOther(false);
    setError('');
    setDraft(undefined);
    setPanel(next);
    setSeen(shown);
    for (const row of members) hiddenCards.clearFailure(hideKey(row));
  };
  const openAssign = (row: AttentionItem) => {
    openPanel('assign');
    setAssigning(row);
  };
  const togglePanel = (next: Panel) => openPanel(panel === next ? null : next);
  const invalidate = (refreshAttention = false) => dispatch(heimdallApi.util.invalidateTags([
    { type: 'Cards', id: 'LIST' }, { type: 'Task', id: 'LIST' }, { type: 'Chain', id: 'LIST' },
    ...(refreshAttention ? [{ type: 'Attention' as const, id: 'ALL' }] : []),
  ]));

  /**
   * One action on these rows (default: the whole card). It is sent at once; the
   * rows hide at once and those the hub refuses come back with the error.
   */
  const send = async (label: string, done: string, operation: (row: AttentionItem) => Promise<unknown>,
    { rows = members, text }: { rows?: AttentionItem[]; text?: AttentionComposerDraft } = {}) => {
    const sent = [...rows];
    let failed: string[] = [];
    const ok = await hiddenCards.send({
      keys: sent.map(hideKey), label, draft: text, failedKeys: () => failed,
      run: async () => {
        const results = await Promise.allSettled(sent.map((row) => operation(row)));
        failed = sent.filter((_, i) => results[i].status === 'rejected').map(hideKey);
        // The Hub can retire a stale topic proposal while returning a refusal.
        // Refresh the deck now, but keep showing the error through hiddenCards.
        invalidate(sent.some((row) => row.provider === 'knowledge_topic_change') || (sent.length > 1 && failed.length > 0));
        if (sent.some((row, i) => results[i].status === 'fulfilled' &&
            (row.kind === 'memory' || row.provider === 'memory_scope_migration'))) {
          dispatch(heimdallApi.util.invalidateTags(['Memory']));
        }
        const rejected = results.find((result): result is PromiseRejectedResult => result.status === 'rejected');
        if (rejected) throw rejected.reason;
      },
    });
    if (ok) onNotice?.(done);
    return ok;
  };

  const goto = (path: string, search = '') => {
    navigateTo(buildRouteHash(path, search));
    onNavigate?.();
  };
  const approvalPath = !approval ? '' :
    approval.task_id && chain ? `/chains/${encodeURIComponent(chain)}/tasks/${encodeURIComponent(approval.task_id)}` :
      approval.agent_instance_id ? `/conversations/${encodeURIComponent(approval.agent_instance_id)}` :
      chain ? `/chains/${encodeURIComponent(chain)}` : '/library';
  const openSource = () => {
    if (task) goto(`/chains/${encodeURIComponent(task.action_refs.chain_id)}/tasks/${encodeURIComponent(task.action_refs.task_id)}`, item.reason === 'placement' ? 'placement=1' : '');
    else if (approval) goto(approvalPath);
    else if (item.kind === 'memory') goto(`/memory/${encodeURIComponent(item.action_refs.memory_id)}/edit`);
    // The automation's page lists its failed runs and its target.
    else if (automation) goto(`/actions/${encodeURIComponent(automation.action_refs.action_id)}`);
    else if (item.action_refs.agent_instance_id) goto(`/conversations/${encodeURIComponent(item.action_refs.agent_instance_id)}`, item.reason === 'terminal_prompt' ? 'panel=terminal' : '');
  };
  const openLink = async (link: CompactLink) => {
    if (link.kind === 'artifact') { openArtifactPage(link.id); onNavigate?.(); }
    else if (link.kind === 'plan' && chain) { openPlanPage({ chainId: chain, taskId: link.plan.task_id, attemptNo: link.plan.attempt_no }); onNavigate?.(); }
    else if (link.kind === 'task') {
      const targetChain = linkedSource(item) === `task:${link.id}` ? chain : item.link_task_chains?.[link.id];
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
    await sendMessage({ conversationId: row.action_refs.conversation_id, body, artifactIds, keepalive: true }).unwrap();
    // The reply is already sent. A read-receipt failure must not invite a duplicate send.
    void markRead({ conversationId: row.action_refs.conversation_id, keepalive: true });
  };
  /** An answer or fix button. The hub's own ids are actions here; an agent's option is its answer. */
  const chooseOption = (refs: AttentionTaskRefs, { option, label }: CardChoice) => {
    const expected_block = refs.block_id;
    if (item.hub_options && option === 'open') openSource();
    else if (item.hub_options && option === 'cancel') openPanel('cancel');
    else if (item.hub_options && option === 'start') void send('Start agent', 'Agent started', (row) => acceptCard(row.card_id, { expected_block }));
    else void send(label, 'Answer sent', (row) => acceptCard(row.card_id, { option_id: option, expected_block }));
  };
  const answerChat = (target: AttentionMessageRefs, answer: { optionId?: string; text?: string; submission?: QuestionSubmission }) =>
    answerQuestion({ cardId: item.card_id, conversationId: target.conversation_id, messageId: target.message_id, ...answer }).unwrap();
  const choose = (choice: CardChoice) => {
    if (optionTask) { chooseOption(optionTask.action_refs, choice); return; }
    const { option } = choice;
    if (!question || revision !== conversationOptionsRevision(conversationId)) return;
    const key = getActiveVaultKey();
    void send('Reply', 'Reply sent', async () => {
      const body = isVaultArmored(option) && unlocked && key ? await decryptVaultText(option, key) : option;
      if ((key && key !== getActiveVaultKey()) || isVaultArmored(body) || revision !== conversationOptionsRevision(conversationId)) throw new Error('the question changed');
      if (choice.id !== undefined && unlocked && key) await answerChat(question, { optionId: choice.id, text: body });
      else if (message) await reply(message, body);
      else throw new Error('unlock the vault to answer');
    });
  };
  /** The form keeps its answers until the hub has them, so this card hides only then. */
  const submitQuestions = async (submission: QuestionSubmission) => {
    if (!question) throw new Error('The question changed.');
    const key = hideKey(item);
    hiddenCards.clearFailure(key);
    try {
      await answerChat(question, { submission });
    } catch (cause) {
      if (!showing.current) hiddenCards.fail(key, 'Answers', cause);
      throw cause;
    }
    if (vaultKey) questionForms.get(vaultKey)?.delete(question.message_id);
    hiddenCards.holdActions();
    hiddenCards.settle(key);
    invalidate();
    onNotice?.('Answers sent');
  };
  const requestChanges = (summary: string, text?: AttentionComposerDraft) => {
    const attempt = seen.attempt;
    if (attempt === undefined) return Promise.resolve(false);
    return send('Request changes', 'Changes requested', () => rejectCard(item.card_id, { summary, expected_attempt_no: attempt }), { text });
  };
  /** A comment does not settle the request, so the card stays until it is posted. */
  const postComment = async (refs: AttentionTaskRefs, body: string, text: AttentionComposerDraft) => {
    const key = hideKey(item);
    hiddenCards.clearFailure(key);
    try {
      await addComment({ chainId: refs.chain_id, taskId: refs.task_id, body, keepalive: true }).unwrap();
    } catch (cause) {
      hiddenCards.fail(key, 'Comment', cause, text);
      return false;
    }
    invalidate();
    onNotice?.('Comment posted');
    // Only when the user is still on this card: they may have moved on already.
    setPanel(null);
    if (showing.current) {
      hiddenCards.holdActions();
      onAdvance?.();
    }
    return true;
  };

  const submit = async ({ text, attachments }: ComposerSubmit) => {
    if (panel !== 'changes' && panel !== 'comment' && panel !== 'answer' && panel !== 'reply') return;
    const body = appendArtifactLinks(text, attachments.map((attachment) => attachment.link)).trim();
    const kept: AttentionComposerDraft = { panel, text, attachments };
    let sent: boolean;
    if (panel === 'changes') sent = await requestChanges(body, kept);
    else if (panel === 'comment') sent = Boolean(task) && await postComment(task!.action_refs, body, kept);
    else if (linkedChat) sent = await send('Answer', 'Answer sent', async () => {
      if (!question || !messageActive || seen.message !== question.message_id || conversationOptionsRevision(conversationId) !== revision) throw new Error('the question changed');
      await answerChat(question, { text: body });
    }, { text: kept });
    else if (task) sent = await send('Answer', 'Answer sent', () => acceptCard(item.card_id, { note: body, expected_block: seen.block }), { text: kept });
    else sent = await send('Reply', 'Reply sent', async () => {
      if (!message || !messageActive || seen.message !== message.action_refs.message_id || conversationOptionsRevision(conversationId) !== revision) throw new Error('the question changed');
      await reply(message, text || body, attachments.map((attachment) => attachment.id));
    }, { text: kept });
    if (!sent) throw new Error('Could not send. Your draft was kept.');
  };
  const decide = (decision: 'allow' | 'deny', scope?: BlockerScope, label?: string) => {
    if (item.kind !== 'agent_blocker') return;
    const key = hideKey(item);
    const { agent_instance_id: instanceId, blocker_id: blockerId } = item.action_refs;
    void send(label ?? (decision === 'allow' ? 'Allow' : 'Deny'), decision === 'allow' ? 'Allowed' : 'Denied',
      () => {
        const boundary = boundaryAccessInput((item as any).details?.input);
        return resolve({ instanceId, blockerId, decision, keepalive: true, ...(scope ? { scope } : {}),
          ...(boundary.resource ? { boundary: { resource: boundary.resource, targetSealed: boundary.targetSealed } } : {}) }).unwrap();
      },
    ).then((sent) => { if (sent) hiddenCards.recheckAfter(key, BLOCKER_RESOLVE_CONFIRM_MS); });
  };
  const decideMemory = (row: AttentionItem, approve: boolean) => {
    void send(approve ? 'Approve' : 'Reject', approve ? 'Memory approved' : 'Memory rejected', () => approve ? acceptCard(row.card_id) : rejectCard(row.card_id), { rows: [row] });
  };
  /** The agent that sent an action card waits for the outcome, as in its chat. */
  const decideAction = async (approve: boolean) => {
    const key = hideKey(item);
    const instanceId = approval?.agent_instance_id;
    const ok = await send(approve ? 'Approve' : 'Reject', approve ? 'Approved' : 'Rejected', () => approve ? acceptCard(item.card_id) : rejectCard(item.card_id));
    if (!ok || !instanceId) return;
    try {
      const { conversation } = await dispatch(chatEndpoints.endpoints.fetchConversation.initiate({ conversationId: '', agentInstanceId: instanceId }, { subscribe: false })).unwrap();
      const target = conversation?.conversation_id || conversation?.conversationId;
      if (!target) throw new Error('its chat is unavailable');
      const body = buildActionFeedback(approve ? 'approved' : 'rejected', item.card_id, await resolveCardTitle(item.sealed_title || item.headline));
      await sendMessage({ conversationId: target, body, actionCardId: item.card_id, keepalive: true }).unwrap();
    } catch (cause) {
      hiddenCards.fail(key, 'Telling the agent', cause);
    }
  };
  const assign = async (row: AttentionItem, input: AttentionAssignInput, agentName: string) => {
    const key = hideKey(row);
    try {
      await assignAttentionCard(row.card_id, input);
    } catch (cause) {
      if (!showing.current) hiddenCards.fail(key, 'Assign', cause);
      throw cause;
    }
    hiddenCards.holdActions();
    hiddenCards.clearFailure(key);
    hiddenCards.settle(key);
    hiddenCards.recheckAfter(key, ASSIGN_CONFIRM_MS);
    setAssigning(null);
    setPanel(null);
    invalidate(true);
    onNotice?.(`Assigned to ${agentName}`);
  };
  const takeBack = () => {
    const requestId = item.assignment?.request_id;
    if (!requestId) return;
    void send('Take back', 'Taken back', (row) => takeBackAttentionCard(row.card_id, requestId)).then((ok) => {
      if (!ok) return;
      hiddenCards.unsettle(requestHideKey(item));
      invalidate(true);
    });
  };
  const cancelTicket = () => { if (task) void send('Cancel ticket', 'Ticket cancelled', () => cancelTask(task.action_refs)); };

  const remove: CardAction = { id: 'delete', key: 'd', label: 'Delete', icon: 'trash', tone: 'danger',
    run: () => void send('Delete', 'Deleted', (row) => discardCard(row.card_id)) };
  const comment: CardAction = { id: 'comment', key: 'c', label: 'Comment', icon: 'chat', run: () => togglePanel('comment') };
  const cancel: CardAction = { id: 'cancel-task', key: 'x', label: 'Cancel ticket', icon: 'stop', tone: 'danger', run: () => openPanel('cancel') };
  const open = (label = 'Open', primary = false): CardAction => ({ id: 'open', key: 'o', label, icon: 'arrow-right', primary, keyOnly: sourceLinked, run: openSource });
  const assignCard: CardAction = { id: 'assign', key: 's', label: 'Assign', icon: 'bot', primary: true, run: () => grouped ? openPanel('memories') : openAssign(item) };
  const openQuestion = (key: string): CardAction => ({ id: 'open-question', key, label: 'Open chat to answer', icon: 'chat', tone: 'success', primary: true, keyOnly: chatLinked,
    run: () => goto(`/conversations/${encodeURIComponent(question!.agent_instance_id)}`) });
  /** Typing an answer: a button beside the options, or the main action when there are none. */
  const typedAnswer = (id: 'answer' | 'reply', key: string, label: string): CardAction => ({ id, key, label: choices.length ? 'Other…' : label, icon: 'chat', tone: 'success', primary: true, keyOnly: choices.length > 0, run: () => togglePanel(id) });

  let actions: CardAction[];
  if (assigned) {
    actions = [{ id: 'take-back', key: 't', label: 'Take back', icon: 'arrow-left', primary: true, run: takeBack },
      open(item.reason === 'terminal_prompt' ? 'Open terminal' : 'Open')];
  } else if (boundary) {
    const keys: Record<string, string> = { allow_once: 'a', allow_chain: 'c', allow_project: 'p', deny: 'x' };
    actions = [
      ...boundaryAccessChoices(boundaryAccessInput(boundary.details?.input).resource).map((choice): CardAction => ({ id: choice.id, key: keys[choice.id], label: choice.label,
        icon: choice.decision === 'allow' ? 'check' : 'close', tone: choice.decision === 'allow' ? 'success' : 'danger', primary: true,
        run: () => decide(choice.decision, choice.scope, choice.label) })),
      open(),
    ];
  } else if (item.kind === 'agent_blocker') {
    actions = permission ? [
      { id: 'allow', key: 'a', label: 'Allow', icon: 'check', tone: 'success', primary: true, disabled: !(permission.tool_input_preview || blocker), run: () => decide('allow') },
      { id: 'deny', key: 'x', label: 'Deny', icon: 'close', tone: 'danger', primary: true, run: () => decide('deny') },
      assignCard, open(),
    ] : [open(item.reason === 'startup' ? 'Open agent' : 'Open terminal', true), assignCard];
  } else if (task) {
    const canAnswer = !linkedChat && (kind === 'answer' || (kind === 'fix' && item.primary_op === 'task.answer'));
    const offeredFix = (id: string) => Boolean(item.hub_options) && choices.some((choice) => choice.option === id);
    actions = item.reason === 'placement' ? [open('Open ticket', true), assignCard, remove] : [
      ...(kind === 'approve' ? [
        { id: 'approve', key: 'a', label: 'Approve', icon: 'check', tone: 'success', primary: true, recommended: verdict === 'approve', disabled: item.plan_stale || reviewAttempt === undefined,
          run: () => void send('Approve', 'Approved', (row) => acceptCard(row.card_id, { expected_attempt_no: reviewAttempt })) },
        { id: 'changes', key: 'r', label: 'Request changes', icon: 'pencil', primary: true, recommended: verdict === 'request_changes', disabled: reviewAttempt === undefined, run: () => togglePanel('changes') },
      ] satisfies CardAction[] : []),
      ...(canAnswer ? [typedAnswer('answer', 'a', kind === 'fix' ? 'Give instructions' : 'Answer')] : []),
      ...(linkedChat && !questionGroup ? [messageActive && vaultKey ? typedAnswer('answer', 'a', 'Answer') : openQuestion('a')] : []),
      ...(kind === 'fix' && item.primary_op === 'agent.start' ? [{ id: 'start', key: 'a', label: 'Start agent', icon: 'play', tone: 'success', primary: true, keyOnly: offeredFix('start'),
        run: () => void send('Start agent', 'Agent started', (row) => acceptCard(row.card_id, { expected_block: task.action_refs.block_id })) } satisfies CardAction] : []),
      assignCard, comment, remove, { ...cancel, keyOnly: offeredFix('cancel') }, open(),
    ];
    if (offeredFix('open')) actions = actions.map((action) => action.id === 'open' ? { ...action, keyOnly: true } : action);
  } else if (item.kind === 'memory') {
    actions = grouped ? [
      { id: 'memory-approve', key: 'a', label: 'Approve all', icon: 'check', tone: 'success', primary: true, run: () => void send('Approve all', 'Memories approved', (row) => acceptCard(row.card_id)) },
      { id: 'memory-pick', key: 'e', label: 'Open to pick', icon: 'pencil', primary: true, run: () => openPanel('memories') },
      assignCard, remove,
    ] : [
      { id: 'memory-approve', key: 'a', label: 'Approve', icon: 'check', tone: 'success', primary: true, recommended: verdict === 'approve', run: () => void send('Approve', 'Memory approved', (row) => acceptCard(row.card_id)) },
      { id: 'memory-reject', key: 'x', label: 'Reject', icon: 'close', tone: 'danger', primary: true, recommended: verdict === 'reject', run: () => void send('Reject', 'Memory rejected', (row) => rejectCard(row.card_id)) },
      assignCard, remove,
      { id: 'edit', key: 'e', label: 'Edit', icon: 'pencil', run: openSource },
    ];
  } else if (automation) {
    // The hub offers Start agent only while the target is stopped, and starts it
    // only if it still is; a failed start brings the card back with the error.
    const startable = automation.operations.some((op) => op.op === 'agent.start');
    actions = [
      ...(startable ? [{ id: 'start', key: 'a', label: 'Start agent', icon: 'play', tone: 'success', primary: true,
        run: () => void send('Start agent', 'Agent started', (row) => acceptCard(row.card_id)) } satisfies CardAction] : []),
      open('Open automation', !startable), assignCard, remove,
    ];
  } else if (message) {
    actions = [
      ...(questionGroup ? [] : [messageActive ? typedAnswer('reply', 'r', 'Reply')
        : { id: 'reply', key: 'r', label: 'Open chat', icon: 'chat', primary: true, keyOnly: chatLinked, run: openSource } satisfies CardAction]),
      { id: 'mark-read', key: 'm', label: 'Mark read', icon: 'check', tone: 'success', run: () => void send('Mark read', 'Marked as read', () => markConversationRead(conversationId)) },
      assignCard, remove, open(),
    ];
  } else {
    actions = [
      { id: 'approve', key: 'a', label: 'Approve', icon: 'check', tone: 'success', primary: true, recommended: verdict === 'approve', run: () => void decideAction(true) },
      { id: 'reject', key: 'x', label: 'Reject', icon: 'close', tone: 'danger', primary: true, recommended: verdict === 'reject', run: () => void decideAction(false) },
      assignCard, remove, open(approvalPath === '/library' ? 'Open library' : 'Open context'),
    ];
  }
  const typed = actions.find((action) => action.keyOnly && (action.id === 'answer' || action.id === 'reply') && choices.length > 0) ?? null;

  return {
    item, members, debug, node, visible, kind, grouped, chain, permission, boundary, blocker, blockerLoading: blockerQuery.isFetching,
    expanded, setExpanded, messageActive, source, choices, choose, typed, links, assigned, questionGroup, question, questionLoading: latest.isFetching && !source, vaultKey, submitQuestions,
    assigning, openAssign, assign, panel, openPanel, other, setOther, seen, draft, menu, setMenu, failures, error,
    actions, onNavigate, openSource, openLink, goto, submit, requestChanges, decideMemory, cancelTicket, task, conversationId: conversationId || message?.action_refs.conversation_id || '',
  };
}

export type CardController = ReturnType<typeof useCardController>;

/** What the assigned agent reported. It may be a sealed summary: it loads like a body, only unlocked. */
function Recommendation({ assignment, unlocked, debug, refs, onNavigate }: {
  assignment: AttentionAssignment; unlocked: boolean; debug: string; refs: readonly unknown[]; onNavigate?: () => void;
}) {
  const text = assignment.recommendation ?? '';
  return (
    <section data-debug-id={`${debug}-recommendation`} className="rounded-[var(--radius-md)] border border-warning-soft bg-surface p-2">
      <h4 className="text-xs font-semibold text-warning"><CardName value={assignment.agent_name} fallback="The agent" max={40} refs={refs} /> recommends</h4>
      {isVaultArmored(text) && !unlocked ? <p className="text-sm text-muted">Encrypted · vault locked</p> :
        text ? <CardBody key={text} source={text} debug={`${debug}-recommendation`} refs={refs} onNavigate={onNavigate} /> :
          <p className="text-sm text-muted">No reason was given.</p>}
    </section>
  );
}

/** The same card in either surface: text, links, pictures and the panels its actions open. */
export function CompactAttentionCard({ card, className = '', nativeSwipe = false, deck = false }: {
  card: CardController;
  className?: string;
  /** The What needs you deck: serif headline, and long text folds behind Show more. */
  deck?: boolean;
  /** The surface scrolls sideways itself (the tray's pages), so the browser must keep horizontal pans. */
  nativeSwipe?: boolean;
}) {
  const { item, members, debug, grouped, task, panel, error, menu, setMenu } = card;
  const failure = members.map((row) => card.failures.get(hideKey(row))?.message).find(Boolean);
  const unlocked = useSelector(selectIsVaultUnlocked);
  const refs = [item.card_id, card.chain, ...Object.values(item.action_refs)];
  const launchError = cardText(item.launch_error, 160, refs);
  // Markdown loads for the card on screen only, and nothing of it while the vault is locked.
  const show = card.visible && unlocked;
  const requestKey = item.request_key ?? '';
  const ask = useGetAttentionBodyQuery({ cardId: item.card_id, requestKey }, { skip: !show || !item.has_body || !requestKey });
  const memory = useGetMemoryQuery({ memoryId: item.kind === 'memory' ? item.action_refs.memory_id : '' }, { skip: !show || item.kind !== 'memory' || grouped });
  const proposal = useGetCardQuery({ cardId: item.card_id }, { skip: !show || item.kind !== 'approval' });
  // The source's own words stand in for the gist line taken from them; an ask's body adds to its gist.
  const own = !show ? '' : card.messageActive ? card.source.body || '' :
    item.kind === 'memory' ? memoryText(memory.currentData) : item.kind === 'approval' ? proposal.currentData?.card?.rationale ?? '' : '';
  // A card without details and one whose details failed must not look the same.
  const failed = [ask, memory, proposal].find((read) => show && read.isError);
  const topicProposal = proposal.currentData?.card?.provider === 'knowledge_topic_change' ? proposal.currentData.card : undefined;
  const body = topicProposal ? '' : own || (show ? ask.currentData ?? '' : '');
  const gist = own ? [] : cardGist(item);
  // The hub seals a chat question's whole message as its title.
  const sealedChat = item.kind === 'message' || (item.kind === 'task' && item.action_refs.message_id) ? item.sealed_title ?? '' : '';
  const shotRefs: unknown[] = Array.isArray(item.shots) ? item.shots : [];
  const attachments: unknown[] = card.messageActive ? extractMessageArtifactIds(card.source) ?? [] : [];
  const shots = [...new Set([...shotRefs, ...attachments].filter((id): id is string => typeof id === 'string' && /^art_[a-z0-9_-]+$/i.test(id)))].slice(0, 3);
  const { links, assigned } = card;
  const more = card.actions.filter((action) => !action.primary && !action.keyOnly);
  // Deck: text that does not fit folds behind Show more; forms and open panels never fold.
  const scroller = useRef<HTMLDivElement>(null);
  const [expanded, setExpanded] = useState(false);
  const [overflows, setOverflows] = useState(false);
  const foldable = deck && !panel && !card.questionGroup && !card.permission;
  const folded = foldable && !expanded;
  useEffect(() => {
    const el = scroller.current;
    if (!foldable || !el || typeof ResizeObserver === 'undefined') { setOverflows(false); return; }
    const check = () => setOverflows(el.scrollHeight > el.clientHeight + 2);
    check();
    const observer = new ResizeObserver(check);
    observer.observe(el);
    for (const child of Array.from(el.children)) observer.observe(child);
    return () => observer.disconnect();
  }, [foldable, folded, body, shots.length, links.length]);
  return (
    <article ref={card.node} data-debug-id={debug} data-attention-card-type={card.kind} className={`flex min-h-0 min-w-0 flex-col text-left ${className}`}>
      <header className="flex shrink-0 items-start gap-2">
        <div className="min-w-0 flex-1">
          <p className="truncate text-xs text-muted" data-debug-id={`${debug}-source`}>
            <CardName value={item.context.chain_title} fallback={card.chain ? 'Task chain' : item.kind === 'automation' ? 'Automation' : 'Outside a chain'} refs={refs} />
            {item.context.agent_name ? <> · {cardText(item.context.agent_name, 40, refs)}</> : null}
          </p>
          <h3 data-card-text className={`select-text break-words text-primary ${deck ? 'mt-1 font-[family-name:var(--font-display)] text-[22px] font-medium leading-[30px] tracking-[-0.01em] max-sm:text-[19px] max-sm:leading-[26px]' : 'text-[15px] font-semibold leading-[22px]'}`}>
            {grouped ? `${members.length} memory proposals` :
              sealedChat ? <ChatHeadline key={sealedChat} sealed={sealedChat} refs={refs} fallback={cardText(item.headline, 90, refs) || 'Needs your attention'} /> :
              <CardName key={item.sealed_title || item.headline} value={item.sealed_title || item.headline} refs={refs} fallback="Needs your attention" />}
          </h3>
        </div>
        {more.length ? <Menu align="end" label="More actions" open={menu} onOpenChange={setMenu} trigger={
          <button type="button" aria-label="More actions" data-debug-id={`${debug}-more`} className="grid h-10 w-10 shrink-0 place-items-center rounded-full text-muted hover:bg-neutral-soft">
            <Icon name="more-horizontal" size={19} />
          </button>
        }>
          {more.map((action) => <Menu.Item key={action.id} data-debug-id={`${debug}-menu-${action.id}`} disabled={action.disabled}
            onClick={() => { setMenu(false); action.run(); }}>{action.id === 'cancel-task' ? 'Cancel ticket…' : action.label}</Menu.Item>)}
        </Menu> : null}
      </header>
      {/* touch-pan-y: vertical scrolling stays here, horizontal gestures go to the deck's pointer swipe. */}
      <div ref={scroller} data-debug-id={deck ? `${debug}-content` : undefined} className={`${deck ? 'mt-3 space-y-3' : 'mt-2 space-y-2'} relative min-h-0 flex-1 ${nativeSwipe ? '' : 'touch-pan-y'} ${folded ? 'overflow-hidden' : 'overflow-y-auto overscroll-y-contain'} pr-1`}>
        {grouped || gist.length ? <div data-card-text className="select-text">
          {grouped ? <>
            <p className="text-sm text-muted">Approve or delete them together, or open the group to pick one at a time.</p>
            <ul data-debug-id={`${debug}-memories`} className="mt-2 divide-y divide-subtle rounded-[var(--radius-md)] border border-subtle">
              {members.filter((row) => row.kind === 'memory').map((row) => (
                <GroupedMemory key={row.card_id} row={row} show={show}
                  onOpen={() => card.goto(`/memory/${encodeURIComponent(row.kind === 'memory' ? row.action_refs.memory_id : '')}/edit`)} />
              ))}
            </ul>
          </> :
            <Gist lines={gist} debug={debug} bounded={nativeSwipe} onNavigate={card.onNavigate} />}
        </div> : null}
        {launchError ? <p data-card-text data-debug-id={`${debug}-launch-error`} className="select-text break-words text-sm leading-5 text-danger">{launchError}</p> : null}
        {item.assignment && assigned ? <p role="status" data-debug-id={`${debug}-assigned`} className="text-sm text-primary">
          With <CardName value={item.assignment.agent_name} fallback="an agent" max={40} refs={refs} />{task && card.kind === 'fix' ? ', who took over this ticket' : ', who will report back'}</p> : null}
        {card.visible && item.assignment?.status === 'returned' ? <Recommendation assignment={item.assignment} unlocked={unlocked} debug={debug} refs={refs} onNavigate={card.onNavigate} /> : null}
        {failed && !body ? <DetailsFailed debug={debug} retry={failed.refetch} busy={failed.isFetching} /> : null}
        {show && topicProposal ? <KnowledgeTopicPreview card={topicProposal} issues={card.failures.get(hideKey(item))?.topicIssues} /> : null}
        {body.trim() && !grouped ? <CardBody key={body} source={body} afterLead={Boolean(sealedChat) && body === sealedChat} debug={debug} refs={refs} onNavigate={card.onNavigate} /> : null}
        {card.visible && !grouped && card.chain && item.plan_refs?.[0] ? <PlanPreview chainId={card.chain} plan={item.plan_refs[0]} debug={debug} /> : null}
        {item.plan_stale ? <p role="status" className="text-sm text-warning">The plan changed. Ask for a new plan review before approving.</p> : null}
        {card.visible && task && card.kind === 'approve' ? <ClosedPrNotice taskId={task.action_refs.task_id} debugId={`${debug}-closed-pr`} /> : null}
        {card.visible && shots.length ? <div aria-label="Screenshots" className={shots.length > 1 ? 'grid grid-cols-2 gap-2' : 'block'}>{shots.map((id, i) => <Shot key={id} id={id} index={i} debug={debug} single={shots.length === 1} />)}</div> : null}
        {links.length > 0 && !grouped ? (
          <div className="flex flex-wrap items-center gap-1.5" aria-label="Related links">
            {links.map((link) => <button key={`${link.kind}:${link.id}`} type="button" className={chip} data-debug-id={`${debug}-link-${link.kind}-${link.id}`} onClick={() => void card.openLink(link)}>{link.label}<Icon name="arrow-right" size={12} /></button>)}
            {(item.plan_count ?? 0) > 1 ? <span className="text-xs text-muted">{item.plan_count} plans{item.plan_count! > 3 ? ' · More in the ticket' : ''}</span> : null}
          </div>
        ) : null}
        {item.kind === 'memory' && !grouped && item.context.scope && (
          <MemoryAudience scope={item.context.scope} />
        )}
        {item.kind === 'approval' && item.operation_labels?.length ? (
          <div data-debug-id={`${debug}-operations`} className="text-sm">
            <p className="text-muted">Approving will:</p>
            <ul data-card-text className="select-text list-inside list-disc text-primary">{item.operation_labels.map((label, i) => <li key={i}>{cardText(label, 120, refs) || 'Apply the proposed change'}</li>)}</ul>
          </div>
        ) : null}
        {card.questionGroup && card.question ? (
          <div data-no-drag className="cursor-auto select-text">{card.questionLoading ? <p role="status" className="text-sm text-muted">Loading the questions…</p> : (
            <MultiQuestionForm key={card.question.message_id} group={card.questionGroup} eligible={card.messageActive} answered={Boolean(card.source?.question_answer)} vaultKey={card.vaultKey}
              memory={card.vaultKey ? questionFormMemory(card.vaultKey, card.question.message_id) : undefined} otherLabel="Other…" debugPrefix={`${debug}-questions`} onSubmit={card.submitQuestions} />
          )}</div>
        ) : null}
        {card.boundary ? <BoundaryAccessSummary item={card.boundary} debug={`${debug}-boundary`} /> : null}
        {card.permission ? <BlockerInput item={card.permission} expanded={card.expanded} onToggle={() => card.setExpanded(!card.expanded)} onOpen={card.openSource}
          blocker={card.blocker} loading={card.blockerLoading} debug={debug} /> : null}
        {panel === 'changes' && !card.other ? (
          <div role="group" aria-label="Request changes" data-debug-id={`${debug}-changes-panel`} className="grid gap-2 rounded-[var(--radius-md)] border border-subtle bg-surface p-2">
            {REASONS.map((reason, i) => <Button key={reason} disabled={card.seen.attempt === undefined} data-debug-id={`${debug}-reason-${i}`} onClick={() => void card.requestChanges(reason)}>{reason}</Button>)}
            <div className="flex gap-2">
              <Button data-debug-id={`${debug}-reason-other`} onClick={() => card.setOther(true)}>Other reason…</Button>
              <Button variant="ghost" data-debug-id={`${debug}-changes-close`} onClick={() => card.openPanel(null)}>Close</Button>
            </div>
          </div>
        ) : null}
        {panel === 'answer' || panel === 'reply' || panel === 'comment' || (panel === 'changes' && card.other) ? (
          <AttentionComposer key={panel} debugId={`${debug}-composer`} originKind={task ? 'task_comment' : 'chat'}
            originRef={task ? `${task.action_refs.chain_id}:${task.action_refs.task_id}` : card.conversationId}
            placeholder={panel === 'changes' ? 'What should change?' : panel === 'comment' ? 'Write a comment…' : panel === 'answer' ? 'Your answer…' : 'Your reply…'}
            submitLabel={panel === 'changes' ? 'Send changes' : panel === 'comment' ? 'Post comment' : panel === 'answer' ? 'Send answer' : 'Send reply'}
            initial={card.draft} onSubmit={card.submit} onCancel={() => card.openPanel(null)} />
        ) : null}
        {error ? <p role="alert" className="text-sm text-danger">{error}</p> : null}
        {failure && panel !== 'memories' ? <p role="alert" data-debug-id={`${debug}-failure`} className="text-sm text-danger">{failure}</p> : null}
      </div>
      {foldable && (overflows || expanded) ? (
        <div className="relative shrink-0">
          {folded ? <span aria-hidden="true" className="pointer-events-none absolute inset-x-0 -top-12 h-12 bg-gradient-to-b from-transparent to-[var(--color-surface)]" /> : null}
          <button type="button" aria-expanded={expanded} data-debug-id={`${debug}-show-more`} onClick={() => setExpanded(!expanded)}
            className="mt-1 inline-flex items-center gap-1 text-[13px] font-medium text-muted hover:text-primary">
            {expanded ? 'Show less' : 'Show more'}<Icon name={expanded ? 'chevron-up' : 'chevron-down'} size={13} />
          </button>
        </div>
      ) : null}

      {panel === 'cancel' && task ? (
        <Modal open title="Cancel ticket?" data-debug-id={`${debug}-dialog-cancel`} onOpenChange={(next) => { if (!next) card.openPanel(null); }}>
          <ModalBody>
            <p className="text-sm text-muted">This cancels the ticket and ends its current work or review.</p>
          </ModalBody>
          <ModalFooter>
            <Button data-debug-id={`${debug}-keep`} onClick={() => card.openPanel(null)}>Keep ticket</Button>
            <Button variant="danger" data-debug-id={`${debug}-cancel-confirm`} onClick={card.cancelTicket}>Cancel ticket</Button>
          </ModalFooter>
        </Modal>
      ) : null}
      {panel === 'memories' ? (
        <Modal open title="Memory proposals" data-debug-id={`${debug}-dialog-memories`} onOpenChange={(next) => { if (!next) card.openPanel(null); }}>
          <ModalBody>
            <ul className="grid gap-3">{members.map((row) => row.kind === 'memory' ?
              <li key={row.card_id} className="flex flex-wrap items-center gap-2 border-b border-subtle pb-2">
                <span className="min-w-0 flex-1 text-sm max-sm:basis-full"><CardName value={row.sealed_title || row.headline} fallback="Memory proposal" refs={Object.values(row.action_refs)} /></span>
                <Button size="sm" variant="primary" data-debug-id={`attention-memory-approve-${row.card_id}`} onClick={() => card.decideMemory(row, true)}>Approve</Button>
                <Button size="sm" data-debug-id={`attention-memory-reject-${row.card_id}`} onClick={() => card.decideMemory(row, false)}>Reject</Button>
                <Button size="sm" data-debug-id={`attention-memory-assign-${row.card_id}`} onClick={() => card.openAssign(row)}>Assign</Button>
                <Button size="sm" variant="ghost" data-debug-id={`attention-memory-open-${row.card_id}`} onClick={() => card.goto(`/memory/${encodeURIComponent(row.action_refs.memory_id)}/edit`)}>Open</Button>
                <MemoryText memoryId={row.action_refs.memory_id} debug={`attention-memory-${row.card_id}`} refs={[row.card_id, ...Object.values(row.action_refs)]} />
                {card.failures.has(hideKey(row)) ? <p role="alert" className="basis-full text-sm text-danger">{card.failures.get(hideKey(row))!.message}</p> : null}
              </li> : null)}</ul>
          </ModalBody>
        </Modal>
      ) : null}
      {panel === 'assign' && card.assigning ? (
        <AssignDialog item={card.assigning} debug={debug} onAssign={(input, name) => card.assign(card.assigning!, input, name)} onClose={() => card.openPanel(null)} />
      ) : null}
    </article>
  );
}

/** One-tap answers, outside the scrolling text so a long message never hides them. Number keys send them in the deck. */
export function QuickReplies({ card, keys = false, className = '' }: { card: CardController; keys?: boolean; className?: string }) {
  if (!card.choices.length) return null;
  const chipClass = 'inline-flex min-h-8 max-w-full items-center gap-2 rounded-[var(--radius-md)] border px-3 py-1 text-left text-[13px]';
  return (
    <div data-debug-id={`${card.debug}-options`} data-attention-options data-no-drag role="group" aria-label={card.kind === 'fix' ? 'Fixes' : 'Answers'} className={`flex flex-wrap gap-1.5 ${className}`}>
      {card.choices.map((choice) => (
        <button key={choice.number} type="button" aria-keyshortcuts={keys ? String(choice.number) : undefined} data-debug-id={`${card.debug}-option-${choice.number - 1}`} data-recommended={choice.recommended || undefined} onClick={() => card.choose(choice)}
          className={`${chipClass} ${choice.recommended ? 'border-accent bg-accent-soft text-primary' : 'border-subtle bg-surface-raised text-primary hover:border-strong'}`}>
          {keys ? <kbd aria-hidden="true" className={`min-w-4 rounded-[4px] px-1 text-center font-mono text-[10px] not-italic leading-4 ${choice.recommended ? 'bg-accent text-accent-fg' : 'bg-neutral-soft text-faint'} max-sm:hidden`}>{choice.number}</kbd> : null}
          <span className="min-w-0">{choice.label}{choice.hint ? <span className="block text-[11px] font-normal text-muted">{choice.hint}</span> : null}</span>
          {choice.recommended ? <span className="shrink-0 text-[11px] font-normal text-warning">Recommended</span> : null}
        </button>
      ))}
      {card.typed ? (
        <button type="button" data-debug-id={`${card.debug}-option-other`} aria-keyshortcuts={keys ? card.typed.key.toUpperCase() : undefined} onClick={card.typed.run}
          className={`${chipClass} border-dashed border-strong text-muted hover:text-primary`}>{card.typed.label}</button>
      ) : null}
    </div>
  );
}
