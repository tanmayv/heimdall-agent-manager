// Starts and stops PostHog from the signed-in user's consent (consent.ts, docs/analytics.md).
// Mounted once by the AuthGate for an authenticated user; nothing before sign-in.

import { useEffect, useState } from 'react';
import { useFetchExperimentsQuery } from '../api/endpoints/settings';
import { analytics, detectPlatform, stopAnalytics, type Analytics, type AnalyticsClient, type AnalyticsPlatform } from './analytics';
import {
  analyticsConsented,
  INSTALL_CONSENT_KEY,
  readInstallConsent,
  userAnalyticsFlag,
  writeInstallConsent,
} from './consent';

const INSTALL_CONSENT_EVENT = 'ninjy-analytics:install-consent';

function localStore(): Storage | null {
  try { return typeof window === 'undefined' ? null : window.localStorage; } catch { return null; }
}

export function installConsent(): boolean {
  return readInstallConsent(localStore());
}

/** Records this install's choice (desktop) and tells the mounted consent hook. */
export function setInstallConsent(enabled: boolean): void {
  writeInstallConsent(localStore(), enabled);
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
  start: (target: Analytics) => Promise<boolean> = startAnalytics,
): Promise<boolean> {
  if (!consented) {
    stopAnalytics(target);
    return Promise.resolve(false);
  }
  if (target.currentUserId && target.currentUserId !== userId) stopAnalytics(target);
  return start(target).then((on) => {
    if (on) target.identify(userId);
    return on;
  });
}

function startAnalytics(target: Analytics): Promise<boolean> {
  return target.start({
    env: import.meta.env,
    loadClient: async () => (await import('posthog-js')).default as unknown as AnalyticsClient,
  });
}

/** Whether this install's flag is on, kept current across tabs and the Telemetry page. */
export function useInstallConsent(): boolean {
  const [enabled, setEnabled] = useState(installConsent);
  useEffect(() => {
    const refresh = () => setEnabled(installConsent());
    const onStorage = (event: StorageEvent) => { if (event.key === null || event.key === INSTALL_CONSENT_KEY) refresh(); };
    window.addEventListener(INSTALL_CONSENT_EVENT, refresh);
    window.addEventListener('storage', onStorage);
    return () => {
      window.removeEventListener(INSTALL_CONSENT_EVENT, refresh);
      window.removeEventListener('storage', onStorage);
    };
  }, []);
  return enabled;
}

/** The effective analytics choice for `userId` on this platform (false until the flag loads). */
export function useAnalyticsConsentState(userId: string, platform: AnalyticsPlatform = detectPlatform()) {
  const { data, isError } = useFetchExperimentsQuery(undefined, { skip: !userId });
  const installFlag = useInstallConsent();
  const userFlag = !isError && userAnalyticsFlag(data?.flags);
  return { userFlag, installFlag, platform, consented: analyticsConsented({ userId, userFlag, platform, installFlag }) };
}

/** Starts PostHog only while the signed-in user (and, on desktop, this install) opted in. */
export function useAnalyticsConsent(userId: string): void {
  const { consented } = useAnalyticsConsentState(userId);
  useEffect(() => {
    void applyAnalyticsConsent(consented, userId);
  }, [consented, userId]);
  // Signing out or switching accounts unmounts the gate: stop and clear.
  useEffect(() => () => stopAnalytics(), []);
}
