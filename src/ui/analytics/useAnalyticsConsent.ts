// Starts and stops PostHog from the signed-in user's consent (consent.ts, docs/analytics.md).
// Mounted once by the AuthGate for an authenticated user; nothing before sign-in.

import { useEffect, useState } from 'react';
import { useFetchExperimentsQuery } from '../api/endpoints/settings';
import { analytics, detectPlatform, stopAnalytics, type Analytics, type AnalyticsClient, type AnalyticsPlatform } from './analytics';
import {
  analyticsConsented,
  installConsentKey,
  readInstallConsent,
  userAnalyticsFlag,
  writeInstallConsent,
} from './consent';

const INSTALL_CONSENT_EVENT = 'ninjy-analytics:install-consent';

function localStore(): Storage | null {
  try { return typeof window === 'undefined' ? null : window.localStorage; } catch { return null; }
}

export function installConsent(userId: string): boolean {
  return readInstallConsent(localStore(), userId);
}

/** Records this user's choice for this install (desktop) and tells the mounted consent hook. */
export function setInstallConsent(userId: string, enabled: boolean): void {
  writeInstallConsent(localStore(), userId, enabled);
  try { window.dispatchEvent(new Event(INSTALL_CONSENT_EVENT)); } catch { /* no window */ }
}

/**
 * Applies a consent decision. With consent, reads /posthog-config.json, loads posthog-js and
 * identifies the user (stopping first when a different user was identified, so two people
 * never merge). Without it, stops and clears.
 */
export function applyAnalyticsConsent(
  consented: boolean,
  userId: string,
  target: Analytics = analytics,
  start: (target: Analytics, platform?: AnalyticsPlatform) => Promise<boolean> = startAnalytics,
  platform?: AnalyticsPlatform,
): Promise<boolean> {
  if (!consented) {
    stopAnalytics(target);
    return Promise.resolve(false);
  }
  if (target.currentUserId && target.currentUserId !== userId) stopAnalytics(target);
  return start(target, platform).then((on) => {
    if (on) target.identify(userId);
    return on;
  });
}

function startAnalytics(target: Analytics, platform?: AnalyticsPlatform): Promise<boolean> {
  return target.start({
    env: import.meta.env,
    platform,
    loadClient: async () => (await import('posthog-js')).default as unknown as AnalyticsClient,
  });
}

/** Whether this user's flag for this install is on, kept current across tabs and the Telemetry page. */
export function useInstallConsent(userId: string): boolean {
  const [state, setState] = useState(() => ({ userId, enabled: installConsent(userId) }));
  useEffect(() => {
    const refresh = () => setState({ userId, enabled: installConsent(userId) });
    refresh();
    const onStorage = (event: StorageEvent) => { if (event.key === null || event.key === installConsentKey(userId)) refresh(); };
    window.addEventListener(INSTALL_CONSENT_EVENT, refresh);
    window.addEventListener('storage', onStorage);
    return () => {
      window.removeEventListener(INSTALL_CONSENT_EVENT, refresh);
      window.removeEventListener('storage', onStorage);
    };
  }, [userId]);
  // A different user than the state was read for: read again rather than reuse their flag.
  return state.userId === userId ? state.enabled : installConsent(userId);
}

/** The effective analytics choice for `userId` on this platform (false until the flag loads). */
export function useAnalyticsConsentState(userId: string, platform: AnalyticsPlatform = detectPlatform()) {
  const { data, isError, isFetching } = useFetchExperimentsQuery(undefined, { skip: !userId });
  const installFlag = useInstallConsent(userId);
  const userFlag = !isError && userAnalyticsFlag(data?.flags);
  // A settled answer only: right after an opt-in the cached answer is still the old 'off'.
  const settled = Boolean(data) && !isError && !isFetching;
  return { settled, userFlag, installFlag, platform, consented: analyticsConsented({ userId, userFlag, platform, installFlag }) };
}

/**
 * Starts PostHog only while the signed-in user (and, on desktop, this install) opted in.
 * On desktop a settled-and-off Hub flag also clears this user's install flag, so a later
 * opt-in on the web never resumes this install.
 */
export function useAnalyticsConsent(userId: string, platform: AnalyticsPlatform = detectPlatform()): void {
  const { consented, settled, userFlag, installFlag } = useAnalyticsConsentState(userId, platform);
  useEffect(() => {
    if (platform === 'electron' && settled && !userFlag && installFlag) setInstallConsent(userId, false);
  }, [platform, settled, userFlag, installFlag, userId]);
  useEffect(() => {
    void applyAnalyticsConsent(consented, userId, analytics, startAnalytics, platform);
  }, [consented, userId, platform]);
  // Signing out or switching accounts unmounts the gate: stop and clear.
  useEffect(() => () => stopAnalytics(), []);
}
