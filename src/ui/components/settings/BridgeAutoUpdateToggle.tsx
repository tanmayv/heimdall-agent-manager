import { useEffect, useState } from 'react';
import { apiErrorText, cookieJsonFetch, cookieMutation } from '../../api/cookieFetch';
import { sealBridgeOp } from '../../api/sealedOp';
import { Text, Toggle } from '@ui';

export default function BridgeAutoUpdateToggle({ bridgeId, online }: { bridgeId: string; online: boolean }) {
  const [enabled, setEnabled] = useState<boolean | null>(null);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const path = `/bridges/${encodeURIComponent(bridgeId)}/auto-update`;
  useEffect(() => {
    let active = true;
    setEnabled(null);
    setError('');
    if (online) {
      void cookieJsonFetch(path).then((reply: any) => {
        const data = reply?.data ?? reply;
        if (active && typeof data?.enabled === 'boolean') setEnabled(data.enabled);
      }).catch((err) => { if (active) setError(apiErrorText(err, 'Could not load the automatic update setting. Reopen this page to try again.')); });
    }
    return () => { active = false; };
  }, [path, online]);

  async function save(value: boolean) {
    setSaving(true);
    setError('');
    try {
      // The bridge applies the setting from this device's seal only.
      const sealed_op = await sealBridgeOp(bridgeId, 'auto_update_config', bridgeId, { enabled: value });
      const reply: any = await cookieMutation(path, 'PUT', { enabled: value, sealed_op });
      const data = reply?.data ?? reply;
      if (typeof data?.enabled !== 'boolean') throw new Error('The bridge did not confirm the change. Try again.');
      setEnabled(data.enabled);
    } catch (err) {
      setError(apiErrorText(err, 'Could not save the automatic update setting. Try again.'));
    } finally {
      setSaving(false);
    }
  }

  return <div className="flex flex-col gap-1" data-debug-id={`settings-bridge-auto-update-${bridgeId}`}>
    <div className="flex items-center justify-between gap-3">
      <Text as="span" role="label">
        {/* The toggle's accessible name is exactly this visible label (WCAG 2.5.3). */}
        <span id={`settings-bridge-auto-update-label-${bridgeId}`}>Automatic updates</span>{!online ? <Text as="span" role="caption" tone="muted"> · connect the bridge to change this</Text> : enabled === null && !error ? <Text as="span" role="caption" tone="muted"> · loading…</Text> : null}
      </Text>
      <Toggle size="sm" aria-labelledby={`settings-bridge-auto-update-label-${bridgeId}`}
        aria-describedby={`settings-bridge-auto-update-help-${bridgeId}`}
        data-debug-id={`settings-bridge-auto-update-toggle-${bridgeId}`}
        checked={enabled === true} disabled={!online || enabled === null || saving}
        onChange={(checked) => void save(checked)} />
    </div>
    <Text as="p" role="caption" tone="muted" id={`settings-bridge-auto-update-help-${bridgeId}`}>
      Checks about every 6 hours and installs when no agents are running.
    </Text>
    {error ? <div role="alert"><Text as="p" role="caption" tone="danger" data-debug-id={`settings-bridge-auto-update-error-${bridgeId}`}>{error}</Text></div> : null}
  </div>;
}
