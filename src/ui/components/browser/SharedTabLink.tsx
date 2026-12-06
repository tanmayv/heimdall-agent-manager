import { useEffect, useState } from 'react';
import { useDispatch, useStore } from 'react-redux';
import { Button, Spinner, Text } from '@ui';
import { hydrateAuxPanes, openAuxTab, selectAuxPanesState, type AuxTreeId } from '../../store/auxPanesSlice';
import type { AuxContent } from '../../store/auxTabId';
import { buildRouteHash } from '../../utils/appLocation';
import { readAuxPanesState, writeAuxPanesState } from '../../utils/clientPersistence';
import { buildConversationHash } from '../../utils/conversationUrl';
import { BrowserApiError, getBrowserSession, type BrowserSession } from './browserApi.ts';
import { browserTabTitle, isBrowserSessionId } from './browserProtocol.ts';

/**
 * Where a shared-tab link (#/streams/<session_id>, printed by
 * `ham-ctl stream share`) leads: the sharing agent's conversation, with the
 * session in a Browser tab of its side panel. A person's own session has no
 * agent and so no conversation to open.
 */
export function sharedTabTarget(session: BrowserSession):
  { hash: string; treeId: AuxTreeId; content: AuxContent; title: string } | undefined {
  if (!session.instance) return undefined;
  return {
    hash: buildConversationHash([session.instance]),
    treeId: { kind: 'agent', agentInstanceId: session.instance },
    content: { type: 'browser', sessionId: session.sessionId, bridgeId: session.bridgeId },
    title: browserTabTitle(session) || 'Browser',
  };
}

type LinkState = 'opening' | 'missing' | 'error';

/**
 * #/streams/<id>: resolves a shared-tab link and moves on to the agent's
 * conversation with the Browser tab open. Shown only while that happens, or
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
      const target = sharedTabTarget(session);
      if (!target) {
        setState('missing');
        return;
      }
      // The workspace hydrates the side panel from storage when it mounts, so
      // the new tab goes into the stored state before navigating there.
      const stored = readAuxPanesState();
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
          <Text role="title">{state === 'missing' ? 'This shared tab is no longer open' : 'Could not open the shared tab'}</Text>
          <Text role="body-sm" tone="muted">
            {state === 'missing'
              ? 'The agent stopped sharing it, or the link belongs to another account.'
              : 'Check your connection and try again.'}
          </Text>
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
