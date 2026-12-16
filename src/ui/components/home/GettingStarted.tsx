// Overview "Getting started" checklist (FTF W01/W02). A brand-new account has no
// bridge and no conversation, so the analytics widgets are all zeros and the
// header's "New conversation" leads to a dead end. Until the first bridge exists
// (and then until the user dismisses it) the Overview leads with three steps, each
// reflecting live state: recovery key -> bridge -> first conversation.
//
// Existing users are unaffected: the checklist only starts for an account with no
// non-revoked bridge, and the "started" mark is kept per user in localStorage so
// it survives the moment step 2 completes (the user sees it tick) until dismissed.

import { createContext, useContext, useEffect, useState } from 'react';
import { Button, ButtonLink, Icon, Text } from '@ui';
import { useListBridgesQuery } from '../../api/endpoints/bridgeSupport';
import { useListSidebarConversationsQuery } from '../../api/endpoints/sidebar';
import { recoveryKeySettingsHref, useHasRecoveryKey } from '../devices/RecoveryKeyRequired';
import { BRIDGE_DOWNLOAD_URL, bridgeSettingsHref, noBridgeRows } from '../chat/launcher/NoBridgeOnline';

/** True on the Overview while the account has no usable bridge (widgets tone down empty stats). */
export const HomeFirstRunContext = createContext(false);
export function useHomeFirstRun(): boolean { return useContext(HomeFirstRunContext); }

export type GettingStartedStepId = 'recovery_key' | 'bridge' | 'conversation';

export interface GettingStartedStep {
  id: GettingStartedStepId;
  title: string;
  detail: string;
  done: boolean;
  href: string;
  cta: string;
  /** A secondary link next to the main action. */
  extra?: { href: string; label: string; external?: boolean };
}

export interface GettingStartedFacts {
  hasRecoveryKey: boolean;
  bridges: ReadonlyArray<any> | null | undefined;
  conversationCount: number;
}

export function gettingStartedSteps({ hasRecoveryKey, bridges, conversationCount }: GettingStartedFacts): GettingStartedStep[] {
  return [
    {
      id: 'recovery_key',
      title: 'Create your recovery key',
      detail: 'It keeps you in your encrypted vault if you lose this device. A bridge can only be added once it exists.',
      done: hasRecoveryKey,
      href: recoveryKeySettingsHref(),
      cta: 'Set up recovery key',
    },
    {
      id: 'bridge',
      title: 'Add a bridge',
      detail: 'A bridge runs agents on one of your machines. The desktop app sets it up for you; servers can use a one-line installer.',
      done: noBridgeRows(bridges).length > 0,
      href: bridgeSettingsHref(),
      cta: 'Add a bridge',
      extra: { href: BRIDGE_DOWNLOAD_URL, label: 'Download the desktop app', external: true },
    },
    {
      id: 'conversation',
      title: 'Start your first conversation',
      detail: 'Pick an agent and ask it something. It runs on your bridge.',
      done: conversationCount > 0,
      href: '#/new?intent=agent',
      cta: 'New conversation',
    },
  ];
}

export type GettingStartedMark = '' | 'active' | 'dismissed';

export function gettingStartedStorageKey(userId: string): string {
  return `heimdall.home.getting-started.${userId || 'anonymous'}`;
}

/**
 * Show the checklist? Never while the bridge list is loading (no flash for existing
 * users) or after a dismissal; always for an account with no usable bridge; and
 * afterwards only while the user's "started" mark is set.
 */
export function shouldShowGettingStarted({ bridgesLoaded, bridges, mark }: { bridgesLoaded: boolean; bridges: ReadonlyArray<any> | null | undefined; mark: GettingStartedMark }): boolean {
  if (mark === 'dismissed' || !bridgesLoaded) return false;
  return noBridgeRows(bridges).length === 0 || mark === 'active';
}

function readMark(key: string): GettingStartedMark {
  try {
    const value = window.localStorage.getItem(key);
    return value === 'active' || value === 'dismissed' ? value : '';
  } catch { return ''; }
}

function writeMark(key: string, value: GettingStartedMark) {
  try { window.localStorage.setItem(key, value); } catch { /* Private mode: the checklist simply restarts. */ }
}

export interface GettingStartedModel {
  show: boolean;
  /** No usable bridge yet: keep "New conversation" from being the dominant action. */
  firstRun: boolean;
  steps: GettingStartedStep[];
  dismiss: () => void;
}

export function useGettingStarted(userId: string): GettingStartedModel {
  const hasRecoveryKey = useHasRecoveryKey();
  const bridgesQuery = useListBridgesQuery(undefined);
  // Same arguments as the sidebar, so this shares its cache and live invalidation.
  const conversationsQuery = useListSidebarConversationsQuery({ limit: 30 });
  const key = gettingStartedStorageKey(userId);
  const [mark, setMark] = useState<GettingStartedMark>(() => readMark(key));
  useEffect(() => { setMark(readMark(key)); }, [key]);

  const bridges = bridgesQuery.data?.bridges;
  const bridgesLoaded = Boolean(bridgesQuery.data) && !bridgesQuery.isError;
  const firstRun = bridgesLoaded && noBridgeRows(bridges).length === 0;
  const show = shouldShowGettingStarted({ bridgesLoaded, bridges, mark });

  useEffect(() => {
    if (show && mark === '') { writeMark(key, 'active'); setMark('active'); }
  }, [show, mark, key]);

  return {
    show,
    firstRun,
    steps: gettingStartedSteps({ hasRecoveryKey, bridges, conversationCount: conversationsQuery.data?.length ?? 0 }),
    dismiss: () => { writeMark(key, 'dismissed'); setMark('dismissed'); },
  };
}

export function GettingStartedCard({ steps, onDismiss }: { steps: GettingStartedStep[]; onDismiss: () => void }) {
  const doneCount = steps.filter((step) => step.done).length;
  const allDone = doneCount === steps.length;
  const nextId = steps.find((step) => !step.done)?.id;
  return <section data-debug-id="home-getting-started" data-getting-started-done={doneCount} className="home-getting-started home-card" aria-labelledby="home-getting-started-title">
    <header className="home-getting-started-header">
      <div>
        <Text as="h2" id="home-getting-started-title" role="heading">{allDone ? 'You’re all set' : 'Get started with Ninjy'}</Text>
        <Text role="body-sm" tone="muted">{allDone ? 'Your machine is connected and your first conversation has started.' : `${doneCount} of ${steps.length} done. Three steps to your first agent conversation.`}</Text>
      </div>
      <Button variant="ghost" size="sm" data-debug-id="home-getting-started-dismiss" onClick={onDismiss}>{allDone ? 'Done' : 'Hide'}</Button>
    </header>
    <ol className="home-getting-started-steps">
      {steps.map((step, index) => {
        const next = step.id === nextId;
        return <li key={step.id} data-debug-id={`home-getting-started-step-${step.id}`} data-step-done={step.done ? 'true' : 'false'} data-step-next={next ? 'true' : undefined}
          className={`home-getting-started-step${step.done ? ' is-done' : ''}${next ? ' is-next' : ''}`}>
          <span className="home-getting-started-marker" aria-hidden="true">{step.done ? <Icon name="check" size="sm" /> : index + 1}</span>
          <div className="home-getting-started-body">
            <Text as="h3" role="title" className="m-0">{step.title}<span className="sr-only">{step.done ? ' (done)' : ' (to do)'}</span></Text>
            {!step.done ? <Text role="body-sm" tone="muted" className="m-0">{step.detail}</Text> : null}
          </div>
          {!step.done ? <div className="home-getting-started-actions">
            {step.extra ? <ButtonLink href={step.extra.href} variant="ghost" size="sm" {...(step.extra.external ? { target: '_blank', rel: 'noopener' } : {})} data-debug-id={`home-getting-started-${step.id}-extra`}>{step.extra.label}</ButtonLink> : null}
            <ButtonLink href={step.href} variant={next ? 'primary' : 'secondary'} size="sm" data-debug-id={`home-getting-started-${step.id}-action`}>{step.cta}</ButtonLink>
          </div> : null}
        </li>;
      })}
    </ol>
  </section>;
}
