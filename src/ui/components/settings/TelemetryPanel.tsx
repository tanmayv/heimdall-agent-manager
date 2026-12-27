import { useEffect, useRef, useState, type ReactNode } from 'react';
import { Alert, Button, Panel, Toggle } from '@ui';
import { SETTINGS_TAP_TARGET, SettingsRow } from './SettingsRow';
import { settingsErrorText } from './settingsErrorText';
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
    } catch (err) {
      setError(settingsErrorText(err, 'Could not change product analytics. Check your connection, then try again.'));
    }
  }

  return (
    <TelemetryRow id="analytics" label="Product analytics" help={PRODUCT_ANALYTICS_HELP + (desktop ? PRODUCT_ANALYTICS_DESKTOP_HELP : '')}
      checked={checked} error={error} onChange={(next) => void toggle(next)}
      disabled={!userId || !experiments.data || experiments.isError || saving.isLoading}
      loadError={experiments.isError ? 'Could not load this setting. Reopen Settings to try again.' : ''} />
  );
}

const BRIDGE_TOGGLE_ID = 'settings-telemetry-bridges-toggle';

function BridgeTelemetryRow() {
  const query = useFetchTelemetryDefaultEnabledQuery();
  const [save, saving] = useSaveTelemetryDefaultEnabledMutation();
  const [error, setError] = useState('');
  // Turning off deletes stored metrics, so it asks first (inline, like other destructive settings).
  const [confirmOff, setConfirmOff] = useState(false);
  const cancelRef = useRef<HTMLButtonElement>(null);
  // Keyboard and screen-reader users land on the confirmation, and go back to the switch after it.
  useEffect(() => { if (confirmOff) cancelRef.current?.focus(); }, [confirmOff]);
  function closeConfirm() {
    setConfirmOff(false);
    document.getElementById(BRIDGE_TOGGLE_ID)?.focus();
  }
  async function apply(enabled: boolean) {
    setError('');
    if (confirmOff) closeConfirm();
    try {
      await save({ enabled, confirmDelete: !enabled }).unwrap();
    } catch (err) {
      setError(settingsErrorText(err, 'Could not change bridge telemetry. Check your connection, then try again.'));
    }
  }
  return (
    <TelemetryRow id="bridges" label="Bridge telemetry" help={BRIDGE_TELEMETRY_HELP}
      checked={query.data?.enabled ?? false} error={error}
      onChange={(next) => { if (next) void apply(true); else if (confirmOff) closeConfirm(); else setConfirmOff(true); }}
      disabled={!query.data || query.isError || saving.isLoading}
      loadError={query.isError ? 'Could not load this setting. Reopen Settings to try again.' : ''}>
      {confirmOff ? (
        <div className="mt-3" data-debug-id="settings-telemetry-bridges-confirm">
          <Alert tone="warning" title="Turn off bridge telemetry?">
            The metrics stored for all your bridges are deleted.
            <div className="mt-2 flex flex-wrap gap-2">
              <Button size="sm" variant="danger" className={SETTINGS_TAP_TARGET} data-debug-id="settings-telemetry-bridges-confirm-btn" onClick={() => void apply(false)}>Turn off and delete</Button>
              <Button ref={cancelRef} size="sm" variant="ghost" className={SETTINGS_TAP_TARGET} data-debug-id="settings-telemetry-bridges-cancel-btn" onClick={closeConfirm}>Cancel</Button>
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
