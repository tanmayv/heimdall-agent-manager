import { useState } from 'react';
import { Toggle } from '@ui';
import {
  useFetchExperimentsQuery,
  useFetchTelemetryDefaultEnabledQuery,
  useSaveTelemetryDefaultEnabledMutation,
  useSetExperimentMutation,
} from '../../api/endpoints/settings';
import { useAuthUser } from '../auth/AuthUserContext';
import { PRODUCT_ANALYTICS_FLAG_KEY } from '../../analytics/consent';
import type { AnalyticsPlatform } from '../../analytics/analytics';
import { setInstallConsent, useAnalyticsConsentState } from '../../analytics/useAnalyticsConsent';

// REQ-TEL: Settings → Telemetry is the only place telemetry is managed. Both switches are off
// until the user turns them on. docs/analytics.md, docs/bridge-telemetry.md.

export const PRODUCT_ANALYTICS_HELP = 'Usage events (app opened, sign-in, first bridge, provider, chain and agent) with your account id, sent to PostHog through web.ninjy.ai. Never content.';
export const PRODUCT_ANALYTICS_DESKTOP_HELP = ' On the desktop app this install must be switched on too.';
export const BRIDGE_TELEMETRY_HELP = 'CPU, memory and disk usage, recall and search counts and timings (never query text) and diagnostic logs, sent from all your bridges to this Hub.';

function errorText(err: any, fallback: string): string {
  return String(err?.message || err?.data?.error || err?.error || fallback);
}

interface RowProps {
  id: string;
  label: string;
  help: string;
  checked: boolean;
  disabled: boolean;
  error: string;
  loadError?: string;
  onChange: (checked: boolean) => void;
}

function TelemetryRow({ id, label, help, checked, disabled, error, loadError, onChange }: RowProps) {
  return (
    <div data-debug-id={`settings-telemetry-${id}`} className="p-4">
      <div className="flex items-start justify-between gap-4">
        <div className="min-w-0">
          <label htmlFor={`settings-telemetry-${id}-toggle`} className="text-sm font-semibold text-primary">{label}</label>
          <p id={`settings-telemetry-${id}-help`} className="mt-1 text-xs text-muted">{help}</p>
        </div>
        <Toggle id={`settings-telemetry-${id}-toggle`} aria-label={label} aria-describedby={`settings-telemetry-${id}-help`}
          data-debug-id={`settings-telemetry-${id}-toggle`} className="shrink-0" mobileTouchTarget
          disabled={disabled} checked={checked} onChange={onChange} />
      </div>
      {loadError ? <p role="alert" className="mt-2 text-sm text-danger">{loadError}</p> : null}
      {error ? <p role="alert" className="mt-2 text-sm text-danger">{error}</p> : null}
    </div>
  );
}

function ProductAnalyticsRow({ platform: forced }: { platform?: AnalyticsPlatform }) {
  const userId = String(useAuthUser()?.user_id || '').trim();
  const experiments = useFetchExperimentsQuery(undefined, { skip: !userId });
  const { userFlag, installFlag, platform } = useAnalyticsConsentState(userId, forced);
  const [setExperiment, saving] = useSetExperimentMutation();
  const [error, setError] = useState('');
  const desktop = platform === 'electron';
  const checked = userFlag && (!desktop || installFlag);

  async function toggle(enabled: boolean) {
    setError('');
    // Off takes effect on this install at once, before the Hub answers.
    if (!enabled && desktop) setInstallConsent(userId, false);
    try {
      await setExperiment({ key: PRODUCT_ANALYTICS_FLAG_KEY, enabled }).unwrap();
      if (enabled && desktop) setInstallConsent(userId, true);
    } catch (err: any) {
      setError(errorText(err, 'Failed to update product analytics'));
    }
  }

  return (
    <TelemetryRow id="analytics" label="Product analytics" help={PRODUCT_ANALYTICS_HELP + (desktop ? PRODUCT_ANALYTICS_DESKTOP_HELP : '')}
      checked={checked} error={error} onChange={(next) => void toggle(next)}
      disabled={!userId || !experiments.data || experiments.isError || saving.isLoading}
      loadError={experiments.isError ? 'Unable to load the product analytics setting.' : ''} />
  );
}

function BridgeTelemetryRow() {
  const query = useFetchTelemetryDefaultEnabledQuery();
  const [save, saving] = useSaveTelemetryDefaultEnabledMutation();
  const [error, setError] = useState('');
  async function toggle(enabled: boolean) {
    if (!enabled && !window.confirm('Turn off bridge telemetry and delete the metrics stored for all your bridges?')) return;
    setError('');
    try {
      await save({ enabled, confirmDelete: !enabled }).unwrap();
    } catch (err: any) {
      setError(errorText(err, 'Failed to update bridge telemetry'));
    }
  }
  return (
    <TelemetryRow id="bridges" label="Bridge telemetry" help={BRIDGE_TELEMETRY_HELP}
      checked={query.data?.enabled ?? false} error={error} onChange={(next) => void toggle(next)}
      disabled={!query.data || query.isError || saving.isLoading}
      loadError={query.isError ? 'Unable to load the bridge telemetry setting.' : ''} />
  );
}

/** Settings → Telemetry: product analytics and bridge telemetry, both off by default. */
export default function TelemetryPanel({ platform }: { platform?: AnalyticsPlatform } = {}) {
  return (
    <section data-debug-id="settings-telemetry" className="divide-y divide-subtle rounded-xl border border-subtle bg-surface">
      <ProductAnalyticsRow platform={platform} />
      <BridgeTelemetryRow />
    </section>
  );
}
