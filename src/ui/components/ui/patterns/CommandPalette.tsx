/**
 * CommandPalette — the unified Cmd/Ctrl-K palette (EL-056 / REQ-SEARCH-PALETTE-UI-1,
 * REQ-SEARCH-PALETTE-UI-2).
 * ------------------------------------------------------------------
 * Purpose: one keyboard-first surface for commands, search and recall, invoked
 * from Cmd/Ctrl-K, the sidebar "Search" item, and the mobile center tab. A query
 * fills three categories, one at a time on its tab (Tab / Shift+Tab cycle them).
 * All shows Commands and Search together; Recall is slow, so it runs only on its
 * own tab:
 *   - Commands: the palette's own navigation and actions, filtered locally.
 *   - Search: task chains and conversations matched on decrypted titles locally,
 *     then Hub search (`GET /api/v1/search`), narrowed by type chips.
 *   - Recall: owner recall on an unlocked bridge (op `recall` on the sealed search
 *     relay; the Hub never sees the query), narrowed by scope chips. A superseded
 *     or abandoned recall is aborted and the bridge told to skip it if queued.
 *
 * Layer: pattern (product-specific). Built on the shared dialog a11y contract
 * (`useDialogA11y`, the same focus-trap/Esc/scroll-lock/restore Modal uses) and
 * the ARIA combobox pattern (an input `role="combobox"` driving a `role="listbox"`
 * of `role="option"` rows via `aria-activedescendant`).
 *
 * Accessibility (built in, not props):
 *   - Panel is `role="dialog"` + `aria-modal` + `aria-label`; `useDialogA11y`
 *     traps focus, closes on Esc, locks body scroll, and restores focus on close.
 *   - The input is `role="combobox"` (`aria-expanded`, `aria-controls`,
 *     `aria-activedescendant`, `aria-autocomplete="list"`); results are a
 *     `role="listbox"`; each row is a `role="option"` with a stable id and
 *     `aria-selected`. Focus stays on the input; ↑/↓ move the active option,
 *     Enter activates it — the options are not tab stops.
 */
import React, { useEffect, useMemo, useRef, useState } from 'react';
import { cookieJsonFetchEnvelope } from '../../../api/cookieFetch';
import { chatEndpoints } from '../../../api/endpoints/chats';
import { useAuthUser } from '../../auth/AuthUserContext';
import { recallEncrypted, type PaletteRecallItem, type PaletteRecallResponse } from '../../../utils/taskChainSearch';
import { useDispatch, useSelector } from 'react-redux';
import type { ChainProjectGroup } from '../../../api/endpoints/tasks';
import {
  selectSearchChains,
  setBulkChainTitles,
  type SearchItem,
} from '../../../store/searchTitleSlice';
import {
  selectIsVaultUnlocked,
  getActiveVaultKey,
} from '../../../store/vaultSlice';
import { isVaultArmored, decryptVaultText } from '../../../utils/vaultContent';
import { chainTitlesToDecrypt, decryptChainTitlesOnce } from '../../../utils/vaultSearch';
import { VaultText, useDecryptedText } from '../../vault/VaultText';
import { Badge, Icon, Kbd, Spinner, StatusDot, type IconName } from '../primitives';
import { runtimeStatusToTone } from './RuntimeChip';
import { useDialogA11y } from '../composites/useDialogA11y';
import { resolveChainConversationAgent } from '../../../utils/chainConversation';
import { THEMES } from '../../../theme/registry';
import {
  type PaletteConversation,
  type PaletteConversationGroup,
  type PaletteScope,
  type PaletteAction,
  type PaletteResult,
  chainStatusDot,
  taskChainRoute,
  optionId,
  DEFAULT_NAV,
  DEFAULT_ACTIONS,
  paletteNavItems,
  mergePaletteActions,
  matchesQuery,
} from './commandPaletteLogic';
import {
  ALL_TAB_LIMITS,
  PALETTE_CATEGORIES,
  createRecallScheduler,
  RECALL_LIMIT,
  RECALL_MIN_CHARS,
  RECALL_SCOPES,
  SEARCH_DEBOUNCE_MS,
  SEARCH_LIMIT,
  SEARCH_TYPE_LABELS,
  cleanRecallExcerpt,
  filterPaletteCommands,
  highlightParts,
  matchedFieldLabel,
  nextCategory,
  parseSearchGroups,
  recallErrorMessage,
  recallItemRoute,
  recallKindIcon,
  recallKindLabel,
  recallKindTone,
  recallModeLabel,
  recallWarningText,
  relativeTime,
  searchHitRoute,
  searchTypeCounts,
  type PaletteCategory,
  type PaletteCommand,
  type PaletteSearchHit,
  type SearchType,
} from './paletteSources';

export type {
  PaletteConversation,
  PaletteConversationGroup,
  PaletteScope,
  PaletteAction,
  PaletteResult,
};
export {
  chainStatusDot,
  taskChainRoute,
  optionId,
  DEFAULT_NAV,
  DEFAULT_ACTIONS,
  mergePaletteActions,
  THEMES,
};

export type CommandPaletteProps = {
  open: boolean;
  onClose: () => void;
  onNavigate: (route: string) => void;
  onAction?: (actionId: string) => void;
  actions?: PaletteAction[];
  conversationGroups?: PaletteConversationGroup[];
  chainGroups?: ChainProjectGroup[];
  currentPath?: string;
  scope?: PaletteScope;
  /** REQ-EXP-GATE-2: show the Actions nav entry. Fails closed (hidden) when omitted. */
  actionsEnabled?: boolean;
};

export function CommandPalette({
  open,
  onClose,
  onNavigate,
  onAction,
  actions = DEFAULT_ACTIONS,
  conversationGroups = [],
  chainGroups = [],
  currentPath = '',
  scope,
  actionsEnabled = false,
}: CommandPaletteProps) {
  const [query, setQuery] = useState('');
  const [activeIndex, setActiveIndex] = useState(0);
  const inputRef = useRef<HTMLInputElement | null>(null);
  const listRef = useRef<HTMLDivElement | null>(null);
  const panelRef = useRef<HTMLDivElement | null>(null);
  const listboxId = 'command-palette-listbox';

  const hasScope = Boolean(scope && (scope.chainId || scope.conversationId));
  const [scoped, setScoped] = useState(true);
  const scopeActive = hasScope && scoped;

  const { text: decryptedScopeLabel } = useDecryptedText(scope?.label);
  const scopeTitle = decryptedScopeLabel || scope?.label || 'This chain';

  // Shared dialog contract: focus trap, Esc-to-close, body scroll-lock, and focus restore.
  useDialogA11y(open, onClose, panelRef);

  const dispatch = useDispatch();

  const isVaultUnlocked = useSelector((state: any) => {
    try {
      return selectIsVaultUnlocked(state);
    } catch {
      return Boolean(state?.vault?.isUnlocked);
    }
  });

  const activeVaultKey = useMemo(() => {
    if (isVaultUnlocked) {
      return getActiveVaultKey();
    }
    return null;
  }, [isVaultUnlocked]);

  // Retrieve client-side decrypted task chains from Redux title cache
  const searchChains = useSelector((state: any) => {
    try {
      return (selectSearchChains(state) as Record<string, SearchItem>) || {};
    } catch {
      return (state?.searchTitle?.chains as Record<string, SearchItem> | undefined) || {};
    }
  });

  // Batch decrypt any armored task chain titles in chainGroups not yet decrypted in searchChains.
  // Only while open: the shell already pre-warms the same groups in the background, and
  // the palette stays mounted while closed.
  useEffect(() => {
    if (!open || !activeVaultKey) return;
    const toDecrypt = chainTitlesToDecrypt(chainGroups, searchChains, activeVaultKey);
    if (toDecrypt.length === 0) return;

    let canceled = false;
    decryptChainTitlesOnce(toDecrypt, activeVaultKey)
      .then((decryptedItems) => {
        if (!canceled && decryptedItems.length > 0) {
          dispatch(setBulkChainTitles(decryptedItems));
        }
      })
      .catch((err) => {
        console.error('Failed to batch decrypt task chain titles in CommandPalette:', err);
      });

    return () => {
      canceled = true;
    };
  }, [open, chainGroups, searchChains, activeVaultKey, dispatch]);

  const [decryptedProjectNames, setDecryptedProjectNames] = useState<Record<string, string>>({});

  // Decrypt armored project names in chainGroups/conversationGroups using activeVaultKey
  useEffect(() => {
    if (!activeVaultKey) return;
    let canceled = false;
    const toDecrypt: { id: string; raw: string }[] = [];

    for (const g of chainGroups) {
      if (g.projectId && g.projectName && isVaultArmored(g.projectName) && !decryptedProjectNames[g.projectId]) {
        toDecrypt.push({ id: g.projectId, raw: g.projectName });
      }
    }
    for (const g of conversationGroups) {
      if (g.projectId && g.projectName && isVaultArmored(g.projectName) && !decryptedProjectNames[g.projectId]) {
        toDecrypt.push({ id: g.projectId, raw: g.projectName });
      }
    }

    if (toDecrypt.length === 0) return;

    Promise.all(
      toDecrypt.map(async (item) => {
        try {
          const dec = await decryptVaultText(item.raw, activeVaultKey);
          return { id: item.id, dec };
        } catch {
          return { id: item.id, dec: item.raw };
        }
      })
    ).then((res) => {
      if (!canceled && res.length > 0) {
        setDecryptedProjectNames((prev) => {
          const next = { ...prev };
          for (const item of res) {
            next[item.id] = item.dec;
          }
          return next;
        });
      }
    });

    return () => {
      canceled = true;
    };
  }, [chainGroups, conversationGroups, activeVaultKey, decryptedProjectNames]);

  // Project names index lookup
  const projectNamesById = useMemo(() => {
    const map = new Map<string, string>();
    for (const g of chainGroups) {
      if (g.projectId && g.projectName) {
        map.set(g.projectId, decryptedProjectNames[g.projectId] || g.projectName);
      }
    }
    for (const g of conversationGroups) {
      if (g.projectId && g.projectName) {
        map.set(g.projectId, decryptedProjectNames[g.projectId] || g.projectName);
      }
    }
    return map;
  }, [chainGroups, conversationGroups, decryptedProjectNames]);

  // Combine task chains across ALL projects from props and searchTitleSlice
  const allChains = useMemo(() => {
    const map = new Map<string, {
      chainId: string;
      title: string;
      rawTitle?: string;
      status?: string;
      projectId?: string;
      projectName?: string;
      coordinatorAgentInstanceId?: string;
    }>();

    // 1. Chains passed via chainGroups
    for (const g of chainGroups) {
      for (const ch of g.chains) {
        const id = ch.chainId;
        const searchItem = searchChains[id];
        const title = searchItem?.decryptedTitle || ch.title || 'Untitled chain';
        const pId = ch.projectId || g.projectId;
        const pName = (pId ? projectNamesById.get(pId) : null) || ch.projectName || g.projectName || '';
        map.set(id, {
          chainId: id,
          title,
          rawTitle: searchItem?.rawTitle || ch.title,
          status: searchItem?.status || ch.status,
          projectId: pId,
          projectName: pName,
          coordinatorAgentInstanceId: ch.coordinatorAgentInstanceId,
        });
      }
    }

    // 2. Chains from searchTitleSlice
    for (const item of Object.values(searchChains)) {
      if (item.type !== 'chain' || !item.id) continue;
      const id = item.id;
      const existing = map.get(id);
      const title = item.decryptedTitle || item.rawTitle || existing?.title || 'Untitled chain';
      const status = item.status || existing?.status;
      const projectId = item.projectId || existing?.projectId;
      const projectName = (projectId ? projectNamesById.get(projectId) : '') || existing?.projectName || '';

      if (!existing) {
        map.set(id, {
          chainId: id,
          title,
          rawTitle: item.rawTitle,
          status,
          projectId,
          projectName,
        });
      } else {
        map.set(id, {
          ...existing,
          title,
          status: status || existing.status,
          projectId: projectId || existing.projectId,
          projectName: projectName || existing.projectName,
        });
      }
    }

    return Array.from(map.values());
  }, [chainGroups, searchChains, projectNamesById]);

  const ownerId = useAuthUser()?.user_id ?? '';
  const [category, setCategory] = useState<PaletteCategory>('all');
  const [searchType, setSearchType] = useState<SearchType | ''>('');
  const [recallScope, setRecallScope] = useState('');

  // Reset state on open: always on All, with no filters (REQ-SEARCH-PALETTE-UI-2).
  useEffect(() => {
    if (open) {
      setQuery('');
      setActiveIndex(0);
      setScoped(true);
      setCategory('all');
      setSearchType('');
      setRecallScope('');
      window.setTimeout(() => inputRef.current?.focus(), 0);
    }
  }, [open]);

  const qTrim = query.trim();
  const scopeChainId = scopeActive ? scope?.chainId || '' : '';

  // --- Hub search (debounced, aborts the request in flight) ------------------
  const [search, setSearch] = useState<{ key: string; status: 'loading' | 'done' | 'error'; hits: PaletteSearchHit[] }>({ key: '', status: 'done', hits: [] });
  const searchKey = qTrim ? JSON.stringify([qTrim, searchType, scopeChainId]) : '';
  useEffect(() => {
    if (!open || !searchKey) return;
    const controller = new AbortController();
    setSearch((prev) => ({ key: searchKey, status: 'loading', hits: prev.key === searchKey ? prev.hits : [] }));
    const timer = window.setTimeout(() => {
      const params = new URLSearchParams({ q: qTrim, limit: String(SEARCH_LIMIT) });
      if (searchType) params.set('types', searchType);
      if (scopeChainId) params.set('chain_ids', scopeChainId);
      cookieJsonFetchEnvelope(`/search?${params.toString()}`, { signal: controller.signal })
        .then((body) => { if (!controller.signal.aborted) setSearch({ key: searchKey, status: 'done', hits: parseSearchGroups(body) }); })
        .catch(() => { if (!controller.signal.aborted) setSearch({ key: searchKey, status: 'error', hits: [] }); });
    }, SEARCH_DEBOUNCE_MS);
    return () => { window.clearTimeout(timer); controller.abort(); };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [open, searchKey]);

  // --- Bridge recall (sealed end to end; see createRecallScheduler) ----------
  // Recall is slow, so type-ahead never fires one query per keystroke: it waits for
  // a pause, runs one recall at a time (a superseded one is aborted and the bridge
  // told to skip it if still queued), reuses answers for a minute, and only asks
  // while the Recall tab is open.
  // waking: the palette woke the owner's cloud bridge and is waiting for it (RC3).
  type RecallState = { key: string; status: 'idle' | 'loading' | 'done' | 'error'; items: PaletteRecallItem[]; mode: string; warnings: string[]; bridgeId: string; error: string; waking?: boolean };
  const [recall, setRecall] = useState<RecallState>({ key: '', status: 'idle', items: [], mode: '', warnings: [], bridgeId: '', error: '' });
  const recallKey = qTrim.length >= RECALL_MIN_CHARS && ownerId ? JSON.stringify([qTrim, recallScope, scopeChainId, ownerId]) : '';
  const recallVisible = category === 'recall';
  const recallScheduler = useRef<ReturnType<typeof createRecallScheduler<PaletteRecallResponse>> | null>(null);
  if (!recallScheduler.current) {
    recallScheduler.current = createRecallScheduler<PaletteRecallResponse>({
      run: (key, signal) => {
        const [q, scopes, chainIds, owner] = JSON.parse(key) as string[];
        const onWaking = () => setRecall((prev) => prev.key === key && prev.status === 'loading' ? { ...prev, waking: true } : prev);
        return recallEncrypted(q, owner, { scopes: scopes || undefined, chainIds: chainIds || undefined, limit: RECALL_LIMIT, signal, onWaking });
      },
    });
  }
  useEffect(() => {
    const scheduler = recallScheduler.current!;
    const wanted = open && recallVisible ? recallKey : '';
    const done = (key: string, res: PaletteRecallResponse): RecallState => {
      const bundle = res.bundle || ({} as any);
      return { key, status: 'done', items: Array.isArray(bundle.items) ? bundle.items : [], mode: String(bundle.mode || ''), warnings: Array.isArray(bundle.warnings) ? bundle.warnings : [], bridgeId: res.bridge_id, error: '' };
    };
    const hit = scheduler.request(wanted, (key, outcome) => {
      setRecall(outcome.ok ? done(key, outcome.value as PaletteRecallResponse) : { key, status: 'error', items: [], mode: '', warnings: [], bridgeId: '', error: String(outcome.error) });
    });
    if (!wanted) return;
    if (hit !== undefined) setRecall(done(wanted, hit));
    else setRecall((prev) => prev.key === wanted && prev.status !== 'idle' ? prev : { key: wanted, status: 'loading', items: [], mode: '', warnings: [], bridgeId: '', error: '' });
  }, [open, recallKey, recallVisible]);
  useEffect(() => { if (!open) recallScheduler.current?.cancel(); }, [open]);

  // conversation_id -> agent_instance_id, for opening a recalled message.
  const instanceByConversation = useMemo(() => {
    const map = new Map<string, string>();
    for (const group of conversationGroups) for (const c of group.conversations) if (c.conversationId && c.agentInstanceId) map.set(c.conversationId, c.agentInstanceId);
    return map;
  }, [conversationGroups]);
  const messageRoute = (conversationId: string, messageId: string) => {
    const instance = instanceByConversation.get(conversationId);
    return instance ? `/conversations/${encodeURIComponent(instance)}?msg=${encodeURIComponent(messageId)}` : '';
  };

  const conversationRow = (c: PaletteConversation, group: string): PaletteRow => ({
    kind: 'conversation', key: `convo:${c.conversationId || c.agentInstanceId}`, group, convo: c,
    label: c.title || c.agentName || c.conversationId,
    hint: c.agentName && c.agentName !== c.title ? c.agentName : undefined,
    route: `/conversations/${encodeURIComponent(c.agentInstanceId || '')}`,
  });
  const chainRow = (ch: (typeof allChains)[number]): PaletteRow => ({
    kind: 'chain', key: `chain:${ch.chainId}`, group: ch.projectName ? `${ch.projectName} — Chains` : 'Chains',
    label: ch.title, hint: ch.projectName || undefined, route: taskChainRoute(ch), chainId: ch.chainId, status: ch.status,
  });

  // Search rows: decrypted chain titles (the Hub can't match encrypted ones), then
  // conversations by title, then Hub hits in the Hub's type order, de-duplicated.
  const searchRows = useMemo<PaletteRow[]>(() => {
    if (!qTrim) return [];
    const rows: PaletteRow[] = [];
    const seen = new Set<string>();
    const typeOk = (t: SearchType) => !searchType || searchType === t;
    if (typeOk('conversation')) {
      for (const g of conversationGroups) for (const c of g.conversations) {
        const title = c.title || c.agentName || '';
        if (!title || isVaultArmored(title) || !matchesQuery(title, qTrim)) continue;
        if (scopeChainId) continue;
        seen.add(`conversation:${c.agentInstanceId}`);
        rows.push({ ...conversationRow(c, 'Conversations'), group: 'Conversations' });
      }
    }
    if (typeOk('task-chain')) {
      for (const ch of allChains) {
        if (scopeChainId && ch.chainId !== scopeChainId) continue;
        const titleMatch = !isVaultArmored(ch.title) && matchesQuery(ch.title, qTrim);
        const projectMatch = Boolean(ch.projectName && !isVaultArmored(ch.projectName) && matchesQuery(ch.projectName, qTrim));
        if (!titleMatch && !projectMatch) continue;
        seen.add(`task-chain:${ch.chainId}`);
        rows.push({ ...chainRow(ch), group: 'Task chains' });
      }
    }
    if (search.key === searchKey) {
      for (const hit of search.hits) {
        if (!typeOk(hit.type)) continue;
        const dedupe = `${hit.type}:${hit.id}`;
        if (seen.has(dedupe)) continue;
        seen.add(dedupe);
        rows.push({ kind: 'search', key: `search:${dedupe}`, group: SEARCH_TYPE_LABELS[hit.type].many, hit });
      }
    }
    return rows;
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [qTrim, searchType, conversationGroups, allChains, scopeChainId, search, searchKey]);

  // --- Sections --------------------------------------------------------------
  const sections = useMemo<PaletteSection[]>(() => {
    const out: PaletteSection[] = [];
    const groupName = (g: PaletteConversationGroup) => (g.projectId && projectNamesById.get(g.projectId)) || g.projectName || 'Conversations';
    const commandRows = (limit?: number): PaletteRow[] => {
      const all = hasScope && !qTrim ? [] : filterPaletteCommands(qTrim, paletteNavItems(actionsEnabled), actions);
      return (limit ? all.slice(0, limit) : all).map((cmd) => ({ kind: 'command', key: `cmd:${cmd.key}`, group: '', cmd }));
    };

    // Empty query: today's browse list (Navigate, Actions, chains, conversations).
    if (!qTrim) {
      if (category === 'all' || category === 'commands') {
        const cmds = commandRows();
        const nav = cmds.filter((r) => r.kind === 'command' && r.cmd.kind === 'navigate');
        const acts = cmds.filter((r) => r.kind === 'command' && r.cmd.kind === 'action');
        if (nav.length) out.push({ key: 'navigate', label: 'Navigate', rows: nav });
        if (acts.length) out.push({ key: 'actions', label: 'Actions', rows: acts });
      }
      if (category === 'all') {
        if (hasScope && scopeActive) {
          for (const g of conversationGroups) {
            const rows = g.conversations.map((c) => conversationRow(c, groupName(g)));
            if (rows.length) out.push({ key: `convos:${g.projectId}`, label: groupName(g), rows });
          }
        }
        const chains = hasScope && scopeActive && scope?.chainId ? allChains.filter((c) => c.chainId === scope.chainId) : allChains;
        const byGroup = new Map<string, PaletteRow[]>();
        for (const ch of chains) {
          const row = chainRow(ch);
          if (!byGroup.has(row.group)) byGroup.set(row.group, []);
          byGroup.get(row.group)!.push(row);
        }
        for (const [label, rows] of byGroup) out.push({ key: `chains:${label}`, label, rows });
        if (!hasScope) {
          for (const g of conversationGroups) {
            const rows = g.conversations.map((c) => conversationRow(c, groupName(g)));
            if (rows.length) out.push({ key: `convos:${g.projectId}`, label: groupName(g), rows });
          }
        }
      }
      return out;
    }

    // A query: commands, search and recall, one category at a time or all three.
    const cmds = commandRows();
    if (category === 'all' || category === 'commands') {
      const rows = category === 'all' ? cmds.slice(0, ALL_TAB_LIMITS.commands) : cmds;
      if (rows.length) out.push({ key: 'commands', label: 'Commands', rows, more: category === 'all' && cmds.length > rows.length ? { count: cmds.length, category: 'commands' } : undefined });
    }
    if (category === 'all' || category === 'search') {
      const rows = searchRows;
      const shown = category === 'all' ? rows.slice(0, ALL_TAB_LIMITS.search) : rows;
      if (shown.length || category === 'all') out.push({ key: 'search', label: 'Search', rows: shown, status: search.key === searchKey ? search.status : 'loading', more: category === 'all' && rows.length > shown.length ? { count: rows.length, category: 'search' } : undefined });
    }
    // Recall is slow, so it runs only on its own tab (Tab from All gets there).
    if (category === 'recall') {
      const rows: PaletteRow[] = recall.key === recallKey ? recall.items.map((item, i) => ({ kind: 'recall', key: `recall:${item.source.kind}:${item.source.id}:${i}`, group: 'Recall', item })) : [];
      out.push({ key: 'recall', label: 'Recall', rows, status: !recallKey ? 'idle' : recall.key === recallKey ? recall.status : 'loading' });
    }
    return out;
    // searchRows is derived below from the same inputs.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [qTrim, category, actions, actionsEnabled, conversationGroups, allChains, hasScope, scopeActive, scope?.chainId, projectNamesById, search, searchKey, recall, recallKey, searchType]);

  // Counts for the tabs: what each category would show in full.
  const counts = useMemo(() => {
    if (!qTrim) return null;
    const commands = hasScope ? filterPaletteCommands(qTrim, paletteNavItems(actionsEnabled), actions).length : filterPaletteCommands(qTrim, paletteNavItems(actionsEnabled), actions).length;
    const searchCount = search.key === searchKey && search.status !== 'loading' ? searchRows.length : null;
    const recallCount = !recallKey ? 0 : recall.key !== recallKey || recall.status === 'idle' ? (recallVisible ? null : undefined) : recall.status === 'loading' ? null : recall.items.length;
    return { commands, search: searchCount, recall: recallCount };
  }, [qTrim, hasScope, actionsEnabled, actions, search, searchKey, searchRows, recall, recallKey, recallVisible]);

  // The Search tab's type chips come from the unfiltered result.
  const typeChips = useMemo(() => {
    const hits = search.key === searchKey ? search.hits : [];
    const local: PaletteSearchHit[] = searchRows
      .filter((r) => r.kind !== 'search')
      .map((r) => ({ type: r.kind === 'chain' ? 'task-chain' : 'conversation', id: r.key, label: '', sublabel: '', preview: '', matchedField: '', route: '', parent: null }));
    return searchTypeCounts([...local, ...hits]);
  }, [search, searchKey, searchRows]);
  // A chip narrows the request, so keep the chips from the last unfiltered result
  // for this query; otherwise picking one would hide the others.
  const chipBase = useRef<{ q: string; chips: typeof typeChips }>({ q: '', chips: [] });
  if (!searchType && search.key === searchKey && search.status === 'done') chipBase.current = { q: qTrim, chips: typeChips };
  const shownChips = searchType && chipBase.current.q === qTrim ? chipBase.current.chips : typeChips;

  const rows = useMemo(() => sections.flatMap((s) => s.rows), [sections]);

  // Reset active index when results change
  useEffect(() => {
    setActiveIndex(0);
  }, [rows.length, category, qTrim]);

  // Keep active option in view
  useEffect(() => {
    const node = listRef.current?.querySelector<HTMLElement>(`[data-palette-index="${activeIndex}"]`);
    node?.scrollIntoView({ block: 'nearest' });
  }, [activeIndex]);

  async function openRecalledMessage(conversationId: string, messageId: string) {
    // Not in the sidebar list: look the conversation's instance up, the same way
    // the recall popover and attention cards do.
    try {
      const { conversation } = await (dispatch as any)(chatEndpoints.endpoints.fetchConversation.initiate({ conversationId }, { subscribe: false })).unwrap();
      const instance = String(conversation?.agent_instance_id || conversation?.agentInstanceId || '');
      if (instance) onNavigate(`/conversations/${encodeURIComponent(instance)}?msg=${encodeURIComponent(messageId)}`);
    } catch {
      // Nothing to open; the palette is already closed.
    }
  }

  function activate(row: PaletteRow) {
    switch (row.kind) {
      case 'command': {
        const cmd = row.cmd;
        if (cmd.route) onNavigate(cmd.route);
        if (cmd.kind === 'action' && cmd.actionId) onAction?.(cmd.actionId);
        onClose();
        return;
      }
      case 'conversation':
        onNavigate(row.route);
        onClose();
        return;
      case 'chain':
        activateChain(row.chainId, row.route);
        return;
      case 'search': {
        const route = searchHitRoute(row.hit);
        if (row.hit.type === 'task-chain') { activateChain(row.hit.id, route); return; }
        if (route) onNavigate(route);
        onClose();
        return;
      }
      case 'recall': {
        const s = row.item.source;
        if (s.kind === 'task-chain' || (!s.task_id && s.chain_id && s.kind !== 'message' && s.kind !== 'memory' && s.kind !== 'topic-section')) {
          activateChain(s.chain_id || s.id, recallItemRoute(row.item, messageRoute));
          return;
        }
        const route = recallItemRoute(row.item, messageRoute);
        onClose();
        if (route) onNavigate(route);
        else if (s.kind === 'message' && s.conversation_id) void openRecalledMessage(s.conversation_id, s.id);
        return;
      }
    }
  }

  // A chain row without a known coordinator would land on the chain page:
  // resolve its coordinator so the chain opens as its conversation.
  function activateChain(chainId: string, route: string) {
    onClose();
    if (route.startsWith('/chains/') && !route.includes('/tasks/')) {
      void resolveChainConversationAgent(dispatch, chainId).then((coordinator) => {
        onNavigate(coordinator ? taskChainRoute({ chainId, coordinatorAgentInstanceId: coordinator }) : route);
      });
      return;
    }
    onNavigate(route);
  }

  function handleKeyDown(event: React.KeyboardEvent) {
    if (event.key === 'Tab') {
      // Tab moves between categories; focus stays in the input.
      event.preventDefault();
      setCategory((c) => nextCategory(c, event.shiftKey ? -1 : 1));
      return;
    }
    if (event.key === 'ArrowDown') {
      event.preventDefault();
      setActiveIndex((i) => (i + 1) % Math.max(rows.length, 1));
    } else if (event.key === 'ArrowUp') {
      event.preventDefault();
      setActiveIndex((i) => (i - 1 + Math.max(rows.length, 1)) % Math.max(rows.length, 1));
    } else if (event.key === 'Enter') {
      event.preventDefault();
      const row = rows[activeIndex];
      if (row) activate(row);
    }
  }

  if (!open) return null;

  const tabCount = (id: PaletteCategory): string => {
    if (!counts || id === 'all') return '';
    const n = counts[id];
    return n === undefined ? '' : n === null ? '…' : String(n);
  };

  let flatIndex = 0;
  const emptyText = !qTrim
    ? (category === 'search' ? 'Type to search conversations, messages, tasks, projects and memory.'
      : category === 'recall' ? 'Type to recall decisions, dead ends, messages and memory from your bridge.'
      : scopeActive ? 'Type to search in this scope.' : 'Start typing to search or run a command.')
    : category === 'commands' ? `No commands match “${qTrim}”.` : `No results for “${qTrim}”.`;

  return (
    <div
      data-debug-id="command-palette"
      role="presentation"
      className="fixed inset-x-0 top-0 app-viewport-height z-modal flex items-start justify-center bg-surface-overlay/80 px-2 pt-[max(env(safe-area-inset-top),0.5rem)] backdrop-blur-sm sm:px-4 sm:pt-[calc(var(--app-viewport-height)*0.1)]"
      onClick={onClose}
    >
      <div
        ref={panelRef}
        tabIndex={-1}
        role="dialog"
        aria-modal="true"
        aria-label="Command palette"
        data-debug-id="command-palette-panel"
        className="flex max-h-[calc(var(--app-viewport-height)-1rem)] w-full max-w-2xl flex-col overflow-hidden rounded-2xl border border-subtle bg-surface-overlay shadow-overlay outline-none sm:max-h-[calc(var(--app-viewport-height)*0.78)]"
        onClick={(event) => event.stopPropagation()}
      >
        <div className="flex items-center gap-3 border-b border-subtle px-4 py-3">
          <span aria-hidden="true" className="text-muted"><Icon name="search" size={16} /></span>
          <input
            ref={inputRef}
            data-debug-id="command-palette-input"
            role="combobox"
            aria-expanded="true"
            aria-controls={listboxId}
            aria-activedescendant={rows.length ? optionId(activeIndex) : undefined}
            aria-autocomplete="list"
            aria-label="Search or run a command"
            value={query}
            onChange={(event) => setQuery(event.target.value)}
            onKeyDown={handleKeyDown}
            placeholder="Search or run a command…"
            className="min-w-0 flex-1 bg-transparent text-[15px] text-primary outline-none placeholder:text-faint"
            autoComplete="off"
            spellCheck={false}
          />
          <Kbd>esc</Kbd>
        </div>

        <div className="flex min-w-0 items-end gap-4 overflow-x-auto border-b border-subtle px-4">
          <div role="tablist" aria-label="Result category" className="flex min-w-0 items-end gap-4">
            {PALETTE_CATEGORIES.map((c) => {
              const selected = category === c.id;
              const count = tabCount(c.id);
              return (
                <button
                  key={c.id}
                  type="button"
                  role="tab"
                  tabIndex={-1}
                  aria-selected={selected}
                  data-debug-id={`command-palette-tab-${c.id}`}
                  onClick={() => { setCategory(c.id); inputRef.current?.focus(); }}
                  className={`inline-flex shrink-0 items-center gap-1.5 whitespace-nowrap border-b-2 px-0.5 pb-2 pt-2.5 text-sm font-medium ${selected ? 'border-accent text-primary' : 'border-transparent text-muted hover:text-primary'}`}
                >
                  {c.label}
                  {count ? <span className="text-caption text-faint">{count}</span> : null}
                </button>
              );
            })}
          </div>
          <span className="ml-auto hidden shrink-0 items-center gap-1.5 pb-2.5 text-caption text-faint sm:inline-flex"><Kbd>tab</Kbd> next category</span>
        </div>

        {category === 'search' && qTrim && (shownChips.length > 1 || searchType) ? (
          <div data-debug-id="command-palette-search-types" className="flex flex-wrap gap-1.5 border-b border-subtle px-4 py-2">
            {[{ type: '' as const, count: 0 }, ...shownChips].map(({ type, count }) => {
              const selected = searchType === type;
              return (
                <button
                  key={type || 'all'}
                  type="button"
                  tabIndex={-1}
                  aria-pressed={selected}
                  data-debug-id={`command-palette-search-type-${type || 'all'}`}
                  onClick={() => { setSearchType(type); inputRef.current?.focus(); }}
                  className={`inline-flex h-6 items-center gap-1.5 rounded-md border px-2.5 text-label ${selected ? 'border-transparent bg-accent-soft text-accent' : 'border-subtle text-muted hover:bg-neutral-soft hover:text-primary'}`}
                >
                  {type ? SEARCH_TYPE_LABELS[type].many : 'All'}
                  {type ? <span className="text-faint">{count}</span> : null}
                </button>
              );
            })}
          </div>
        ) : null}

        {category === 'recall' ? (
          <div data-debug-id="command-palette-recall-scopes" className="flex flex-wrap items-center gap-1.5 border-b border-subtle px-4 py-2">
            {RECALL_SCOPES.map((s) => {
              const selected = recallScope === s.id;
              return (
                <button
                  key={s.id || 'all'}
                  type="button"
                  tabIndex={-1}
                  aria-pressed={selected}
                  data-debug-id={`command-palette-recall-scope-${s.id || 'all'}`}
                  onClick={() => { setRecallScope(s.id); inputRef.current?.focus(); }}
                  className={`inline-flex h-6 items-center rounded-md border px-2.5 text-label ${selected ? 'border-transparent bg-accent-soft text-accent' : 'border-subtle text-muted hover:bg-neutral-soft hover:text-primary'}`}
                >
                  {s.label}
                </button>
              );
            })}
            {recall.key === recallKey && recall.status === 'done' && recall.mode ? (
              <span data-debug-id="command-palette-recall-mode" className="ml-auto inline-flex items-center gap-2 text-caption text-muted">
                <Badge tone={recall.mode === 'hybrid' ? 'info' : 'neutral'}>{recallModeLabel(recall.mode)}</Badge>
                {recallWarningText(recall.warnings) ? <span>{recallWarningText(recall.warnings)}</span> : null}
              </span>
            ) : null}
          </div>
        ) : null}

        {hasScope ? (
          <div data-debug-id="command-palette-scope" className="flex min-w-0 items-center gap-2 border-b border-subtle px-4 py-1.5 text-[11px] text-muted">
            <span className="shrink-0 text-faint">Scope</span>
            <div role="group" aria-label="Search scope" className="inline-flex min-w-0 items-center overflow-hidden rounded-md border border-subtle">
              <button
                type="button"
                tabIndex={-1}
                data-debug-id="command-palette-scope-chain"
                aria-pressed={scoped}
                onClick={() => setScoped(true)}
                title={scopeTitle}
                className={`max-w-[200px] truncate px-2 py-0.5 ${scoped ? 'bg-accent text-accent-fg' : 'text-muted hover:bg-neutral-soft hover:text-primary'}`}
              >
                <VaultText value={scope?.label} fallback="This chain" />
              </button>
              <button
                type="button"
                tabIndex={-1}
                data-debug-id="command-palette-scope-all"
                aria-pressed={!scoped}
                onClick={() => setScoped(false)}
                className={`shrink-0 px-2 py-0.5 ${!scoped ? 'bg-accent text-accent-fg' : 'text-muted hover:bg-neutral-soft hover:text-primary'}`}
              >
                All
              </button>
            </div>
          </div>
        ) : null}

        <div
          ref={listRef}
          id={listboxId}
          role="listbox"
          aria-label="Results"
          className="flex-1 overflow-y-auto p-2"
        >
          {sections.every((s) => s.rows.length === 0 && !s.status) || sections.length === 0 ? (
            <div data-debug-id="command-palette-empty" role="presentation" className="px-3 py-8 text-center text-sm text-muted">
              {emptyText}
            </div>
          ) : (
            sections.map((section) => (
              <div key={section.key} role="group" aria-label={section.label} className="mb-1">
                <div aria-hidden="true" className="flex items-center justify-between px-3 py-1">
                  <span data-debug-id={`command-palette-group-${section.label.toLowerCase().replace(/\s+/g, '-')}`} className="text-[10.5px] font-semibold uppercase tracking-[0.18em] text-faint"><VaultText value={section.label} /></span>
                  {section.more ? (
                    <button
                      type="button"
                      tabIndex={-1}
                      data-debug-id={`command-palette-more-${section.key}`}
                      onClick={() => { setCategory(section.more!.category); inputRef.current?.focus(); }}
                      className="text-label text-accent hover:underline"
                    >
                      All {section.more.count} results
                    </button>
                  ) : null}
                </div>
                {section.rows.length === 0 ? (
                  <SectionStatus section={section} recallError={recall.key === recallKey ? recall.error : ''} recallWaking={recall.key === recallKey && recall.waking === true} query={qTrim} />
                ) : section.rows.map((row) => {
                  const idx = flatIndex++;
                  return (
                    <PaletteRowView
                      key={row.key}
                      row={row}
                      index={idx}
                      active={idx === activeIndex}
                      currentPath={currentPath}
                      query={qTrim}
                      onActivate={() => activate(row)}
                      onHover={() => setActiveIndex(idx)}
                    />
                  );
                })}
              </div>
            ))
          )}
        </div>

        <div className="hidden items-center gap-3 border-t border-subtle px-4 py-2 text-caption text-faint sm:flex">
          <span className="flex items-center gap-1"><Kbd>↑↓</Kbd> move</span>
          <span className="flex items-center gap-1"><Kbd>↵</Kbd> open</span>
          <span className="flex items-center gap-1"><Kbd>tab</Kbd> category</span>
          <span data-debug-id="command-palette-search-source" className="ml-auto truncate">
            {category === 'recall' && recall.bridgeId && recall.key === recallKey ? 'Recall runs on your bridge; the Hub never sees the query' : 'Ninjy'}
          </span>
        </div>
      </div>
    </div>
  );
}

type PaletteRow =
  | { kind: 'command'; key: string; group: string; cmd: PaletteCommand }
  | { kind: 'conversation'; key: string; group: string; label: string; hint?: string; route: string; convo: PaletteConversation }
  | { kind: 'chain'; key: string; group: string; label: string; hint?: string; route: string; chainId: string; status?: string }
  | { kind: 'search'; key: string; group: string; hit: PaletteSearchHit }
  | { kind: 'recall'; key: string; group: string; item: PaletteRecallItem };

type PaletteSection = {
  key: string;
  label: string;
  rows: PaletteRow[];
  /** Async sections: loading, done or failed, shown when they have no rows. */
  status?: 'idle' | 'loading' | 'done' | 'error';
  more?: { count: number; category: PaletteCategory };
};

function SectionStatus({ section, recallError, recallWaking = false, query }: { section: PaletteSection; recallError: string; recallWaking?: boolean; query: string }) {
  let text = '';
  if (section.status === 'loading') text = section.key === 'recall' ? (recallWaking ? 'Waking your cloud bridge…' : 'Recalling on your bridge…') : 'Searching…';
  else if (section.status === 'error') text = section.key === 'recall' ? recallErrorMessage(recallError) : 'Search is unavailable right now.';
  else if (section.status === 'idle' && section.key === 'recall') text = `Type at least ${RECALL_MIN_CHARS} characters to recall.`;
  else if (section.status === 'done') text = section.key === 'recall' ? `Nothing on your bridge matches “${query}”.` : `No matches for “${query}”.`;
  if (!text) return null;
  return (
    <div
      role="presentation"
      data-debug-id={`command-palette-${section.key}-status`}
      data-reason={section.status === 'error' && section.key === 'recall' ? recallError || 'unavailable' : undefined}
      className="flex items-center gap-2 px-3 py-2 text-sm text-muted">
      {section.status === 'loading' ? <Spinner size="sm" label={text} /> : null}
      <span>{text}</span>
    </div>
  );
}

function PaletteRowView({ row, index, active, currentPath, query, onActivate, onHover }: {
  row: PaletteRow;
  index: number;
  active: boolean;
  currentPath: string;
  query: string;
  onActivate: () => void;
  onHover: () => void;
}) {
  const isCurrent = (row.kind === 'conversation' || row.kind === 'chain') && Boolean(currentPath && (currentPath === row.route || currentPath.startsWith(row.route + '/')));
  const highlight = active || isCurrent;
  return (
    <div
      role="option"
      id={optionId(index)}
      aria-selected={active}
      data-debug-id={`command-palette-result-${index}`}
      data-palette-index={index}
      onClick={onActivate}
      onMouseEnter={onHover}
      className={`flex w-full cursor-pointer items-start gap-3 rounded-lg px-3 py-2 text-left text-sm ${highlight ? 'bg-neutral-soft text-primary' : 'text-muted hover:bg-neutral-soft hover:text-primary'}`}
    >
      <RowBody row={row} query={query} />
    </div>
  );
}

function IconCell({ name }: { name: IconName }) {
  return <span aria-hidden="true" className="grid h-5 w-5 shrink-0 place-items-center text-muted opacity-80"><Icon name={name} size={16} /></span>;
}

/** Plaintext gets the query highlighted; an armored value is decrypted, never matched. */
function Highlighted({ text, query, className }: { text: string; query: string; className?: string }) {
  if (isVaultArmored(text)) return <VaultText value={text} as="span" className={className} />;
  const parts = highlightParts(text, query);
  return (
    <span className={className}>
      {parts.before}
      {parts.match ? <mark className="rounded-sm bg-accent-soft text-accent">{parts.match}</mark> : null}
      {parts.after}
    </span>
  );
}

function RowBody({ row, query }: { row: PaletteRow; query: string }) {
  switch (row.kind) {
    case 'command': {
      const cmd = row.cmd;
      return (
        <>
          <IconCell name={cmd.icon || (cmd.kind === 'navigate' ? 'arrow-right' : 'zap')} />
          <span className="min-w-0 flex-1 truncate font-medium text-primary">{cmd.label}</span>
          {cmd.hint ? <span className="hidden shrink-0 truncate self-center text-caption text-muted sm:inline">{cmd.hint}</span> : null}
          {cmd.badge ? <Kbd className="shrink-0 self-center">{cmd.badge}</Kbd> : null}
          <Badge className="shrink-0 self-center">{cmd.kind === 'navigate' ? 'Navigate' : 'Action'}</Badge>
        </>
      );
    }
    case 'conversation': {
      const tone = runtimeStatusToTone(row.convo.runtimeStatus || '');
      const busy = ['active', 'busy', 'working'].includes(String(row.convo.activityStatus || '').toLowerCase());
      const unread = Number(row.convo.unreadCount || 0);
      return (
        <>
          <span aria-hidden="true" className="grid h-5 w-5 shrink-0 place-items-center"><StatusDot tone={tone} pulse={tone === 'success' && busy} label="" /></span>
          <span className={`min-w-0 flex-1 truncate ${row.convo.isCoordinator ? 'text-warning' : 'text-primary'}`} title={row.convo.isCoordinator ? 'Coordinator' : undefined}>
            <VaultText value={row.label} as="span" />
          </span>
          {unread > 0 ? <span className="shrink-0 self-center rounded-full bg-accent px-1.5 text-center text-[10px] font-bold leading-4 text-accent-fg">{unread > 99 ? '99+' : unread}</span> : null}
          {row.hint ? <span className="shrink-0 truncate self-center pl-2 text-caption text-muted"><VaultText value={row.hint} /></span> : null}
        </>
      );
    }
    case 'chain': {
      const dot = chainStatusDot(row.status);
      return (
        <>
          <span aria-hidden="true" className="grid h-5 w-5 shrink-0 place-items-center"><StatusDot tone={dot.tone} pulse={dot.pulse} label={row.status || 'Chain'} /></span>
          <span className="flex min-w-0 flex-1 flex-col">
            <span className="truncate text-primary"><VaultText value={row.label} as="span" /></span>
            {row.hint ? <span className="truncate text-caption text-muted"><VaultText value={row.hint} /></span> : null}
          </span>
          {row.status ? <Badge className="shrink-0 self-center capitalize">{row.status.replace(/_/g, ' ')}</Badge> : null}
        </>
      );
    }
    case 'search': {
      const hit = row.hit;
      const meta = hit.type === 'message' && hit.position && hit.total ? `${hit.position} of ${hit.total}` : matchedFieldLabel(hit.matchedField);
      const preview = hit.preview && hit.preview !== hit.label ? hit.preview : '';
      return (
        <>
          <IconCell name={SEARCH_TYPE_LABELS[hit.type].icon} />
          <span className="flex min-w-0 flex-1 flex-col gap-0.5">
            <span className="flex min-w-0 items-baseline gap-2">
              <Highlighted text={hit.label || hit.id} query={query} className="truncate font-semibold text-primary" />
              {hit.sublabel ? <span className="truncate text-caption text-muted"><VaultText value={hit.sublabel} /></span> : null}
            </span>
            {preview ? <Highlighted text={preview} query={query} className="truncate text-caption text-muted" /> : null}
          </span>
          <span className="flex shrink-0 flex-col items-end gap-1">
            <Badge>{SEARCH_TYPE_LABELS[hit.type].one}</Badge>
            {meta ? <span className="text-caption text-faint">{meta}</span> : null}
          </span>
        </>
      );
    }
    case 'recall': {
      const s = row.item.source;
      const excerpt = cleanRecallExcerpt(row.item.excerpt || '');
      return (
        <>
          <IconCell name={recallKindIcon(s.kind)} />
          <span className="flex min-w-0 flex-1 flex-col gap-0.5">
            <span className="flex min-w-0 items-center gap-2">
              <Badge tone={recallKindTone(s.kind)} className="shrink-0">{recallKindLabel(s.kind)}</Badge>
              <Highlighted text={row.item.title || s.id} query={query} className="truncate font-semibold text-primary" />
            </span>
            {excerpt ? <Highlighted text={excerpt} query={query} className="line-clamp-2 text-caption text-muted" /> : null}
            <span className="flex min-w-0 items-center gap-2 text-caption text-faint">
              <span className="truncate font-mono">{s.id}</span>
              {s.updated_at ? <span className="shrink-0">{relativeTime(s.updated_at)}</span> : null}
            </span>
          </span>
        </>
      );
    }
  }
}

export default CommandPalette;
