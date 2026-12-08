import { useEffect, useState } from 'react';
import { useDispatch, useStore } from 'react-redux';
import { Button, Spinner, Text } from '@ui';
import {
  auxStripKey,
  hydrateAuxPanes,
  openAuxTab,
  selectAuxPanesState,
  selectCurrentAuxTreeId,
  type AuxPanesState,
  type AuxTreeId,
} from '../../store/auxPanesSlice';
import type { AuxContent } from '../../store/auxTabId';
import { selectMainLeafIds } from '../../store/workspaceLayoutSlice';
import { buildRouteHash } from '../../utils/appLocation';
import { readAuxPanesState, writeAuxPanesState } from '../../utils/clientPersistence';
import { buildConversationHash } from '../../utils/conversationUrl';
import { chainIdFromTargetId } from '../../utils/paneTarget';
import { BrowserApiError, getBrowserSession, type BrowserSession } from './browserApi.ts';
import { browserTabTitle, isBrowserSessionId } from './browserProtocol.ts';

/** A side panel a link can open a tab in: its tab strip and the route that shows it. */
export interface SharedTabPlace { hash: string; treeId: AuxTreeId }

/**
 * Where a shared-tab link (#/streams/<session_id>, from `ham-ctl browser open`
 * or a Browser tab's Copy link button) leads. An agent's session opens in the
 * agent's conversation, as before. A person's own session has no agent, so it
 * opens in `place`: the workspace the person has open (see
 * {@link personTabPlace}); without one it leads nowhere.
 */
export function sharedTabTarget(session: BrowserSession, place?: SharedTabPlace):
  { hash: string; treeId: AuxTreeId; content: AuxContent; title: string } | undefined {
  const content: AuxContent = { type: 'browser', sessionId: session.sessionId, bridgeId: session.bridgeId };
  const title = browserTabTitle(session) || 'Browser';
  if (session.instance) {
    return {
      hash: buildConversationHash([session.instance]),
      treeId: { kind: 'agent', agentInstanceId: session.instance },
      content,
      title,
    };
  }
  return place ? { ...place, content, title } : undefined;
}

/**
 * The side panel for a person's own session:
 * 1. the current workspace (the focused conversation), as a link clicked in
 *    the app is followed from there;
 * 2. otherwise (a fresh window has no workspace) a conversation whose stored
 *    side panel already holds this tab, where the person left it;
 * 3. otherwise none: there is no conversation to open the panel in.
 */
export function personTabPlace(state: unknown, stored: AuxPanesState | null, sessionId: string): SharedTabPlace | undefined {
  const current = selectCurrentAuxTreeId(state);
  if (current) {
    return {
      treeId: current,
      hash: buildConversationHash(selectMainLeafIds(state), { focusedId: auxStripKey(current) }),
    };
  }
  for (const [key, pane] of Object.entries(stored?.agentPanes || {})) {
    if (!pane?.tabs?.some((tab) => tab?.content?.type === 'browser' && tab.content.sessionId === sessionId)) continue;
    const chainId = chainIdFromTargetId(key);
    return { treeId: chainId ? { kind: 'chain', chainId } : { kind: 'agent', agentInstanceId: key }, hash: buildConversationHash([key]) };
  }
  return undefined;
}

type LinkState = 'opening' | 'missing' | 'no-workspace' | 'error';

const LINK_COPY: Record<Exclude<LinkState, 'opening'>, { title: string; detail: string }> = {
  missing: {
    title: 'This shared tab is no longer open',
    detail: 'The tab was closed or stopped being shared, or the link belongs to another account.',
  },
  'no-workspace': {
    title: 'Open a conversation first',
    detail: 'This tab opens in a conversation\'s side panel. Open a conversation, then open the link again.',
  },
  error: { title: 'Could not open the shared tab', detail: 'Check your connection and try again.' },
};

/**
 * #/streams/<id>: resolves a shared-tab link and moves on to a conversation
 * with the Browser tab open in its side panel. Shown only while that happens, or
 * when the link no longer leads anywhere.
 */
export default function SharedTabLinkPage({ sessionId }: { sessionId: string }) {
  const dispatch = useDispatch();
  const store = useStore();
  const [state, setState] = useState<LinkState>('opening');
  const [attempt, setAttempt] = useState(0);

  useEffect(() => {
    if (!isBrowserSessionId(sessionId)) {
      setState('missing');
      return;
    }
    setState('opening');
    const abort = new AbortController();
    getBrowserSession(sessionId, abort.signal).then((session) => {
      if (abort.signal.aborted) return;
      // The workspace hydrates the side panel from storage when it mounts, so
      // the new tab goes into the stored state before navigating there.
      const stored = readAuxPanesState<AuxPanesState>();
      const target = sharedTabTarget(session, session.instance ? undefined : personTabPlace(store.getState(), stored, session.sessionId));
      if (!target) {
        setState('no-workspace');
        return;
      }
      if (stored) dispatch(hydrateAuxPanes(stored));
      dispatch(openAuxTab({ treeId: target.treeId, content: target.content, title: target.title }));
      writeAuxPanesState(selectAuxPanesState(store.getState()));
      window.history.replaceState(null, '', target.hash);
      window.dispatchEvent(new window.PopStateEvent('popstate'));
    }).catch((error: unknown) => {
      if (abort.signal.aborted) return;
      // Not found and not yours read the same, so a link reveals nothing.
      const missing = error instanceof BrowserApiError && (error.status === 404 || error.status === 403);
      setState(missing ? 'missing' : 'error');
    });
    return () => abort.abort();
  }, [sessionId, attempt, dispatch, store]);

  const goHome = () => {
    window.history.replaceState(null, '', buildRouteHash('/home', ''));
    window.dispatchEvent(new window.PopStateEvent('popstate'));
  };

  return (
    <div data-debug-id="shared-tab-link" className="grid h-full place-items-center p-4 text-center">
      {state === 'opening' ? (
        <Spinner size="lg" label="Opening the shared tab" />
      ) : (
        <div className="flex max-w-sm flex-col items-center gap-3 rounded-[var(--radius-lg)] border border-subtle bg-surface-raised p-4" aria-live="polite">
          <Text role="title">{LINK_COPY[state].title}</Text>
          <Text role="body-sm" tone="muted">{LINK_COPY[state].detail}</Text>
          <div className="flex flex-wrap justify-center gap-2">
            {state === 'error' ? (
              <Button size="sm" variant="primary" onClick={() => setAttempt((n) => n + 1)} data-debug-id="shared-tab-retry">Try again</Button>
            ) : null}
            <Button size="sm" variant="secondary" onClick={goHome} data-debug-id="shared-tab-home">Go to Home</Button>
          </div>
        </div>
      )}
    </div>
  );
}
