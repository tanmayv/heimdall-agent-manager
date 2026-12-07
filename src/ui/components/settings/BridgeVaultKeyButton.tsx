import { useState } from 'react';
import { useSelector } from 'react-redux';
import { Button, Text } from '@ui';
import { selectDeviceVault } from '../../store/deviceVaultSlice';
import { sendKeyToBridge } from '../../services/deviceVault';

/**
 * Manual vault key delivery for one bridge, always offered: a bridge holding an older
 * key reports nothing, and a reload clears the recorded delivery failures.
 */
export default function BridgeVaultKeyButton({ bridgeId }: { bridgeId: string }) {
  const failure = useSelector(selectDeviceVault).bridgeKeyFailures[bridgeId] || '';
  const [busy, setBusy] = useState(false);
  const [result, setResult] = useState('');
  const [error, setError] = useState('');
  async function send() {
    setBusy(true);
    setResult('');
    setError('');
    try {
      const res = await sendKeyToBridge(bridgeId);
      if (res.failed.length) setError(res.failed[0].error);
      else setResult(res.succeeded.length ? 'Key sent.' : 'This bridge is not approved to receive keys.');
    } catch (err) {
      setError(String((err as Error)?.message || err));
    } finally {
      setBusy(false);
    }
  }
  const shownError = error || (!result ? failure : '');
  return (
    <div className="flex flex-wrap items-center gap-3">
      <Button size="sm" variant="secondary" data-debug-id={`settings-bridge-send-key-${bridgeId}`} loading={busy} onClick={() => void send()}>Send vault key</Button>
      {shownError ? <Text role="body-sm" tone="danger" data-debug-id={`settings-bridge-send-key-error-${bridgeId}`}>Key delivery failed: {shownError}</Text>
        : result ? <Text role="body-sm" tone="muted">{result}</Text> : null}
    </div>
  );
}
