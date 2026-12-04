import { useEffect, useState } from 'react';
import { Button, Text } from '@ui';
import { apiErrorText, cookieJsonFetch, cookieMutation } from '../../api/cookieFetch';
import { HomeSelect } from './HomeSelect';

type Selection = { tier: string; model: string; idle_only: boolean };
type EmbeddingStatus = {
  config: Selection;
  status: string;
  models: { id: string; tier: string; dims: number; bytes: number }[];
};

const statusMessage: Record<string, string> = {
  disabled: 'Disabled. Uses lexical search.',
  locked: 'Vault locked.',
  unsupported: 'Local embedding backend not installed. Uses lexical search.',
  pending: 'Model will be verified and loaded on first use.',
  busy: 'Bridge busy or preparing the model.',
  ready: 'Model ready.',
  unavailable: 'Could not load the model. Uses lexical search.',
};

export function BridgeEmbeddingSettings({ bridgeId, online }: { bridgeId: string; online: boolean }) {
  const path = `/bridges/${encodeURIComponent(bridgeId)}/fleet/embedding`;
  const [current, setCurrent] = useState<EmbeddingStatus>();
  const [draft, setDraft] = useState<Selection>();
  const [refresh, setRefresh] = useState(0);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  useEffect(() => {
    let active = true;
    setError('');
    if (!online) {
      setCurrent(undefined);
      setDraft(undefined);
      return;
    }
    void cookieJsonFetch(path).then((reply) => {
      const data = (reply?.data ?? reply) as EmbeddingStatus;
      if (!data?.config || !Array.isArray(data.models)) throw new Error('Missing embedding status');
      if (active) {
        setCurrent(data);
        setDraft(data.config);
      }
    }).catch((err) => { if (active) setError(apiErrorText(err, 'Could not load embedding settings')); });
    return () => { active = false; };
  }, [online, path, refresh]);

  async function save() {
    if (!draft || saving) return;
    setSaving(true);
    setError('');
    try {
      const reply = await cookieMutation(path, 'PUT', draft);
      const data = (reply?.data ?? reply) as EmbeddingStatus;
      if (!data?.config) throw new Error('Bridge did not confirm the setting');
      setCurrent(data);
      setDraft(data.config);
    } catch (err) {
      setError(apiErrorText(err, 'Could not save embedding settings'));
    } finally {
      setSaving(false);
    }
  }

  const id = `home-fleet-embedding-${bridgeId}`;
  const edited = draft && current && (draft.model !== current.config.model || draft.idle_only !== current.config.idle_only);
  return <fieldset className="home-fleet-overrides" data-debug-id={id}>
    <legend><Text role="overline" tone="muted">Local search embeddings</Text></legend>
    {!online ? <Text role="caption" tone="muted">Connect this bridge to view or change its embedding settings.</Text> :
      <>
        {current && draft && <>
          <HomeSelect value={draft.model} size="sm" aria-label="Local embedding model" data-debug-id={`${id}-model`}
            disabled={saving} onChange={(model) => {
              const tier = current.models.find((entry) => entry.id === model)?.tier || 'none';
              setDraft({ ...draft, tier, model });
            }}>
            <option value="">None (lexical search)</option>
            {current.models.map((m) => <option key={m.id} value={m.id}>{m.tier} · {m.id} · {Math.ceil(m.bytes / 1e6)} MB</option>)}
          </HomeSelect>
          <label><input type="checkbox" checked={draft.idle_only} disabled={saving || draft.tier === 'none'}
            data-debug-id={`${id}-idle-only`} onChange={(e) => setDraft({ ...draft, idle_only: e.target.checked })} /> Only embed when the bridge is idle</label>
          <Text role="caption" tone="muted"><span role="status">{statusMessage[current.status] || 'Embedding status unavailable.'}</span></Text>
          <Button size="sm" variant="secondary" data-debug-id={`${id}-save`} disabled={!edited || saving} onClick={() => void save()}>Save embeddings</Button>
        </>}
        <Button size="sm" variant="ghost" data-debug-id={`${id}-refresh`} disabled={saving || !!edited} onClick={() => setRefresh((n) => n + 1)}>Refresh embedding status</Button>
      </>}
    {error && <Text role="caption" tone="warning"><span role="alert">{error}</span></Text>}
  </fieldset>;
}
