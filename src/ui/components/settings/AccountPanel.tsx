import { useDispatch } from 'react-redux';
import React, { useEffect, useRef, useState } from 'react';
import { Alert, Avatar, Badge, Button, Panel, ProgressBar, SectionHeader, Spinner, StatusPill, Text } from '@ui';
import type { SettingsUser } from './SettingsModal';
import { describeEntitlements, describeUsage } from '../../utils/accountEntitlements';
import { accountBillingApi, useCreateAccountCheckoutMutation, useCreateAccountPortalMutation } from '../../api/endpoints/accountBilling';
import { redirectToCheckout, validatePortalUrl } from '../../services/paddleCheckout';
import { desktopCapabilities } from '../../bridge/desktopBridge';
import { useAuthAccounts } from '../auth/AuthUserContext';
import { SETTINGS_TAP_TARGET } from './SettingsRow';
import { settingsErrorText } from './settingsErrorText';

const POPUP_BLOCKED = 'Allow pop-ups to open subscription management.';
const isPopupBlocked = (err: unknown) => err instanceof Error && err.message === POPUP_BLOCKED;

// Warn from 80%, full at 100% (budgets Q6).
const USAGE_TONES = {
  ok: { text: 'muted', bar: 'accent' },
  warn: { text: 'warning', bar: 'warning' },
  full: { text: 'danger', bar: 'danger' },
} as const;

export default function AccountPanel({ user }: { user: SettingsUser | null }) {
  const { accounts, switchAccount, addAccount, signOutAccount } = useAuthAccounts();
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);
  // The offer whose checkout is opening ('' for none): only that button spins.
  const [upgradeOffer, setUpgradeOffer] = useState('');
  const activeUser = useRef(user?.user_id);
  const checkoutAbort = useRef(new AbortController());
  activeUser.current = user?.user_id;
  useEffect(() => {
    activeUser.current = user?.user_id;
    const controller = new AbortController();
    checkoutAbort.current = controller;
    setError(''); setBusy(false); setUpgradeOffer('');
    return () => { controller.abort(); activeUser.current = undefined; };
  }, [user?.user_id]);
  const billingQuery = accountBillingApi.endpoints.getAccountBilling.useQueryState(user?.user_id || '', { skip: !user?.user_id });
  const dispatch = useDispatch();
  const [createCheckout] = useCreateAccountCheckoutMutation();
  const [createPortal] = useCreateAccountPortalMutation();
  const subscription = billingQuery.currentData;

  async function upgrade(offerId: string) {
    if (!subscription) return;
    const owner = user?.user_id;
    const signal = checkoutAbort.current.signal;
    let leaving = false;
    setBusy(true); setUpgradeOffer(offerId); setError('');
    try {
      const result = await createCheckout(offerId).unwrap();
      if (signal.aborted || activeUser.current !== owner) return;
      // Leave the authenticated origin for Paddle's approved checkout page. On
      // return, checkout_pending keeps this panel polling until the webhook
      // fulfills the subscription.
      window.sessionStorage.setItem('heimdall:checkout-user', owner || '');
      redirectToCheckout(result);
      leaving = true;
    } catch (err) { if (!signal.aborted && activeUser.current === owner) setError(settingsErrorText(err, 'Could not open checkout. Check your connection, then try again.')); }
    finally { if (!leaving && activeUser.current === owner) { setBusy(false); setUpgradeOffer(''); } }
  }

  async function manageSubscription() {
    const owner = user?.user_id;
    setBusy(true); setError('');
    // Open synchronously so browsers do not block the portal after an API roundtrip.
    const { openExternal } = desktopCapabilities();
    const tab = openExternal ? null : window.open('about:blank', '_blank');
    if (tab) tab.opener = null;
    try {
      if (!openExternal && !tab) throw new Error(POPUP_BLOCKED);
      const result = await createPortal().unwrap();
      if (activeUser.current !== owner) { tab?.close(); return; }
      const url = validatePortalUrl(result.url);
      if (openExternal) await openExternal(url);
      else if (tab) tab.location.href = url;
    } catch (err) { tab?.close(); if (activeUser.current === owner) setError(settingsErrorText(err, 'Could not open subscription management. Check your connection, then try again.', isPopupBlocked)); }
    finally { if (activeUser.current === owner) setBusy(false); }
  }
  // The local session list is the source of truth; until it loads, show the signed-in user
  // (without actions) so the page never shows an empty account list.
  const sessionsKnown = accounts.length > 0;
  const rows = sessionsKnown ? accounts
    : user?.user_id ? [{ user_id: user.user_id, display_name: user.display_name, name: user.name, email: user.email, active: true }] : [];

  return (
    <div data-debug-id="account-panel" className="space-y-6 text-left">
      <Panel data-debug-id="account-panel-sessions">
        <SectionHeader title="Signed-in accounts" className="mb-3"
          actions={<Button data-debug-id="account-panel-add-account" variant="secondary" size="sm" className={SETTINGS_TAP_TARGET} onClick={addAccount}>Add account</Button>} />
        <ul className="divide-y divide-subtle">
          {rows.map(account => {
            const name = account.display_name || account.name || account.user_id;
            return <li key={account.user_id} className="flex flex-wrap items-center justify-between gap-3 py-3 first:pt-0 last:pb-0">
              <div className="flex min-w-0 items-center gap-3">
                <Avatar name={name} size="sm" />
                <div className="min-w-0">
                  <div className="flex flex-wrap items-center gap-2">
                    <Text as="span" role="body" className="break-words font-medium">{name}</Text>
                    {account.active && <StatusPill tone="success">Active</StatusPill>}
                  </div>
                  {account.email ? <Text as="p" role="body-sm" tone="muted" className="break-words">{account.email}</Text> : null}
                </div>
              </div>
              {sessionsKnown && <div className="flex gap-2">
                {!account.active && <Button data-debug-id={`account-panel-switch-${account.user_id}`} variant="secondary" size="sm" className={SETTINGS_TAP_TARGET} onClick={() => void switchAccount(account.user_id)}>Switch</Button>}
                <Button data-debug-id={`account-panel-logout-${account.user_id}`} variant="ghost" size="sm" className={SETTINGS_TAP_TARGET} onClick={() => void signOutAccount({ userId: account.user_id })}>Sign out</Button>
              </div>}
            </li>;
          })}
        </ul>
        {accounts.length > 1 && <div className="mt-3 border-t border-subtle pt-3">
          <Button data-debug-id="account-panel-logout-all" variant="ghost" size="sm" className={SETTINGS_TAP_TARGET} onClick={() => void signOutAccount({ all: true })}>Sign out of all accounts</Button>
        </div>}
        <dl className="mt-4 space-y-2 border-t border-subtle pt-4">
          <div className="flex flex-wrap justify-between gap-2">
            <dt><Text as="span" role="body-sm" tone="muted">Account ID</Text></dt>
            <dd className="min-w-0 break-all"><Text as="code" role="code-sm">{user?.user_id || 'Unknown'}</Text></dd>
          </div>
          <div className="flex flex-wrap justify-between gap-2">
            <dt><Text as="span" role="body-sm" tone="muted">Sign-in provider</Text></dt>
            <dd><Text as="span" role="body-sm">Authentik</Text></dd>
          </div>
        </dl>
      </Panel>

      <Panel data-debug-id="account-subscription">
        <SectionHeader title="Subscription" className="mb-3"
          actions={subscription?.environment === 'sandbox' ? <Badge>Sandbox</Badge> : undefined} />
        {billingQuery.isLoading && <div role="status" className="flex items-center gap-2"><Spinner size="sm" /><Text as="span" role="body-sm" tone="muted">Loading your plan…</Text></div>}
        {billingQuery.isError && <Alert tone="danger" title="Could not load your plan">
          Check your connection, then try again.
          <div className="mt-2"><Button data-debug-id="account-billing-retry" variant="secondary" size="sm" className={SETTINGS_TAP_TARGET} onClick={() => dispatch(accountBillingApi.util.invalidateTags(['planLimitReached']))}>Try again</Button></div>
        </Alert>}
        {subscription && <>
          <div className="flex flex-wrap items-center justify-between gap-3">
            <div className="min-w-0">
              <Text as="p" role="title">{subscription.plan_label}</Text>
              <Text as="p" role="body-sm" tone="muted" className="mt-0.5">{describeEntitlements(subscription.entitlements)}</Text>
            </div>
            {subscription.manage_subscription_enabled && <Button data-debug-id="account-manage-subscription" variant="secondary" size="sm" className={SETTINGS_TAP_TARGET} loading={busy && !upgradeOffer} disabled={busy} onClick={() => void manageSubscription()}>Manage subscription</Button>}
          </div>
          {subscription.renews_at && !subscription.cancels_at && subscription.status !== 'canceled' && subscription.status !== 'paused' && <Text as="p" role="body-sm" tone="muted" className="mt-3">Renews {new Date(subscription.renews_at).toLocaleDateString()}</Text>}
          {subscription.cancels_at && <Text as="p" role="body-sm" tone="muted" className="mt-3">Cancels {new Date(subscription.cancels_at).toLocaleDateString()}</Text>}
          {subscription.status === 'past_due' && <div className="mt-3"><Alert tone="danger">Payment needs attention. Update your payment method to keep your subscription active.</Alert></div>}
          {subscription.status === 'paused' && <Text as="p" role="body-sm" tone="muted" className="mt-3">Subscription paused.</Text>}
          {subscription.checkout_pending && <div role="status" className="mt-3"><Text as="p" role="body-sm" tone="muted">Checkout started. Your plan updates here once payment is confirmed.</Text></div>}
          {!subscription.checkout_enabled && <Text as="p" role="body-sm" tone="muted" className="mt-3">Upgrades are not available yet.</Text>}
          {(subscription.offers || []).map((offer) => <div key={offer.offer_id} className="mt-4 flex flex-wrap items-center justify-between gap-3 border-t border-subtle pt-4">
            <div className="min-w-0">
              <Text as="h3" role="body" className="font-medium">{offer.plan_label}</Text>
              <Text as="p" role="body-sm" tone="muted" className="mt-0.5">{describeEntitlements(offer.entitlements)}</Text>
            </div>
            <Button data-debug-id={`account-upgrade-${offer.offer_id}`} variant="primary" size="sm" className={SETTINGS_TAP_TARGET} loading={upgradeOffer === offer.offer_id} disabled={busy || !subscription.checkout_enabled} onClick={() => void upgrade(offer.offer_id)}>{`Upgrade to ${offer.plan_label}`}</Button>
          </div>)}
        </>}
        {error && <div className="mt-3"><Alert tone="danger">{error}</Alert></div>}
      </Panel>

      {subscription?.usage && subscription.usage.length > 0 && <Panel data-debug-id="account-usage">
        <SectionHeader title="Usage" description="What your account stores on the Hub, including encryption overhead." className="mb-4" />
        <div className="space-y-4">
          {subscription.usage.map((row) => {
            const view = describeUsage(row);
            const full = view.percent !== null && view.percent >= 100;
            const tone = full ? USAGE_TONES.full : view.warn ? USAGE_TONES.warn : USAGE_TONES.ok;
            return <div key={row.resource} data-debug-id={`account-usage-${row.resource}`}>
              <div className="flex flex-wrap items-baseline justify-between gap-2">
                <Text as="span" role="body">{row.label}</Text>
                <Text as="span" role="body-sm" tone={tone.text}>{view.text}{view.warn ? (full ? ' · Limit reached' : ' · Nearly full') : ''}</Text>
              </div>
              {view.percent !== null && <ProgressBar className="mt-2" size="sm" label={row.label} value={view.percent} tone={tone.bar} />}
            </div>;
          })}
        </div>
      </Panel>}
    </div>
  );
}
