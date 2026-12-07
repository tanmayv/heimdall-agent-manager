import { useState } from 'react';
import { Toggle } from '@ui';
import { useFetchTelemetryDefaultEnabledQuery, useSaveTelemetryDefaultEnabledMutation } from '../../api/endpoints/settings';

/** Account-wide telemetry default (Settings › Account); a bridge page can override it. */
export default function TelemetrySettings() {
  const query = useFetchTelemetryDefaultEnabledQuery();
  const [save, saving] = useSaveTelemetryDefaultEnabledMutation();
  const [error, setError] = useState('');
  async function toggle(enabled: boolean) {
    if (!enabled && !window.confirm('Turn off telemetry and delete stored metrics for bridges that use the account setting?')) return;
    setError('');
    try {
      await save({ enabled, confirmDelete: !enabled }).unwrap();
    } catch (err: any) {
      setError(String(err?.message || 'Failed to update telemetry'));
    }
  }
  return (
    <section data-debug-id="settings-global-telemetry" className="rounded-xl border border-subtle bg-surface p-5">
      <div className="flex items-center justify-between gap-4">
        <div className="min-w-0">
          <label htmlFor="settings-global-telemetry-toggle" className="text-sm font-semibold text-primary">Telemetry</label>
          <p id="settings-global-telemetry-help" className="mt-1 text-xs text-muted">CPU, memory and disk usage, recall and search counts and timings (never query text), and bridge diagnostic logs. A bridge can override this on its page.</p>
        </div>
        <Toggle id="settings-global-telemetry-toggle" aria-label="Telemetry" aria-describedby="settings-global-telemetry-help" data-debug-id="settings-global-telemetry-toggle"
          disabled={!query.data || query.isError || saving.isLoading}
          checked={query.data?.enabled ?? false} onChange={(checked) => void toggle(checked)} />
      </div>
      {query.isError ? <p role="alert" className="mt-2 text-sm text-danger">Unable to load the telemetry setting.</p> : null}
      {error ? <p role="alert" className="mt-2 text-sm text-danger">{error}</p> : null}
    </section>
  );
}
