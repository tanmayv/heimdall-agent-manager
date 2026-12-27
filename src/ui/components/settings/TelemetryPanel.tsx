import { useState, type ReactNode } from 'react';
import { Alert, Button, Panel, Toggle } from '@ui';
import { apiErrorText } from '../../api/cookieFetch';
import { SettingsRow } from './SettingsRow';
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

interface RowProps {
  id: string;
  label: string;
  help: string;
  checked: boolean;
  disabled: boolean;
  error: string;
  loadError?: string;
  onChange: (checked: boolean) => void;
  children?: ReactNode;
}

function TelemetryRow({ id, label, help, checked, disabled, error, loadError, onChange, children }: RowProps) {
  const controlId = `settings-telemetry-${id}-toggle`;
  return (
    <SettingsRow data-debug-id={`settings-telemetry-${id}`} controlId={controlId} label={label} description={help}
      control={<Toggle id={controlId} aria-label={label} aria-describedby={`${controlId}-help`}
        data-debug-id={controlId} mobileTouchTarget
        disabled={disabled} checked={checked} onChange={onChange} />}>
      {loadError ? <div className="mt-2"><Alert tone="danger">{loadError}</Alert></div> : null}
      {error ? <div className="mt-2"><Alert tone="danger">{error}</Alert></div> : null}
      {children}
    </SettingsRow>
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
      setError(apiErrorText(err, 'Could not change product analytics. Try again.'));
    }
  }

  return (
    <TelemetryRow id="analytics" label="Product analytics" help={PRODUCT_ANALYTICS_HELP + (desktop ? PRODUCT_ANALYTICS_DESKTOP_HELP : '')}
      checked={checked} error={error} onChange={(next) => void toggle(next)}
      disabled={!userId || !experiments.data || experiments.isError || saving.isLoading}
      loadError={experiments.isError ? 'Could not load this setting. Reopen Settings to try again.' : ''} />
  );
}

function BridgeTelemetryRow() {
  const query = useFetchTelemetryDefaultEnabledQuery();
  const [save, saving] = useSaveTelemetryDefaultEnabledMutation();
  const [error, setError] = useState('');
  // Turning off deletes stored metrics, so it asks first (inline, like other destructive settings).
  const [confirmOff, setConfirmOff] = useState(false);
  async function apply(enabled: boolean) {
    setError('');
    setConfirmOff(false);
    try {
      await save({ enabled, confirmDelete: !enabled }).unwrap();
    } catch (err: any) {
      setError(apiErrorText(err, 'Could not change bridge telemetry. Try again.'));
    }
  }
  return (
    <TelemetryRow id="bridges" label="Bridge telemetry" help={BRIDGE_TELEMETRY_HELP}
      checked={query.data?.enabled ?? false} error={error}
      onChange={(next) => { if (next) void apply(true); else setConfirmOff(true); }}
      disabled={!query.data || query.isError || saving.isLoading || confirmOff}
      loadError={query.isError ? 'Could not load this setting. Reopen Settings to try again.' : ''}>
      {confirmOff ? (
        <div className="mt-3" data-debug-id="settings-telemetry-bridges-confirm">
          <Alert tone="warning" title="Turn off bridge telemetry?">
            The metrics stored for all your bridges are deleted.
            <div className="mt-2 flex flex-wrap gap-2">
              <Button size="sm" variant="danger" data-debug-id="settings-telemetry-bridges-confirm-btn" onClick={() => void apply(false)}>Turn off and delete</Button>
              <Button size="sm" variant="ghost" data-debug-id="settings-telemetry-bridges-cancel-btn" onClick={() => setConfirmOff(false)}>Cancel</Button>
            </div>
          </Alert>
        </div>
      ) : null}
    </TelemetryRow>
  );
}

/** Settings → Telemetry: product analytics and bridge telemetry, both off by default. */
export default function TelemetryPanel({ platform }: { platform?: AnalyticsPlatform } = {}) {
  return (
    <Panel data-debug-id="settings-telemetry">
      <div className="divide-y divide-subtle">
        <ProductAnalyticsRow platform={platform} />
        <BridgeTelemetryRow />
      </div>
    </Panel>
  );
}
