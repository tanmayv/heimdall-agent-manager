import { Icon, Input, Text } from '@ui';
import { useAppPackageQuery, useListAppsQuery } from '../../../api/endpoints/apps';
import { useListBridgesQuery, type Bridge } from '../../../api/endpoints/bridgeSupport';
import type { VoiceLocation } from '../../../api/voice';
import { VoiceCheckbox, VoiceField, VoiceSelect, voiceGrid } from './VoiceFields';
import { defaultLocation } from './voiceForm';

const locations = [
  ['app', 'Ninjy app'], ['bridge', 'Bridge and port'], ['url', 'Custom URL'],
] as const;

function bridgesFrom(rows: Bridge[]) {
  return rows.flatMap(bridge => {
    const id = bridge.bridge_id || bridge.id;
    return !id || bridge.revoked_at || bridge.status?.toLowerCase() === 'revoked' ? [] :
      [{ id, name: bridge.label || bridge.machine_hostname || id }];
  });
}

export function VoiceLocationEditor({ value, onChange }: { value: VoiceLocation; onChange: (loc: VoiceLocation) => void }) {
  const appId = value.kind === 'app' ? value.app_id : '';
  const env = value.kind === 'app' ? value.env : 'prod';
  const apps = useListAppsQuery(undefined, { skip: value.kind !== 'app' });
  const app = apps.data?.find(item => item.app_id === appId);
  const envChoices = app?.envs.map(item => item.name) ?? [];
  const run = app?.envs.find(item => item.name === env)?.run;
  const appPackage = useAppPackageQuery({ appId, env, commit: run?.commit || undefined }, { skip: !appId });
  // currentData is scoped to this app and environment. Do not show choices from the preceding selection.
  const services = (appPackage.currentData?.processes ?? []).filter(process => process.port === 'http');
  const bridgeQuery = useListBridgesQuery(undefined, { skip: value.kind === 'app' });
  const bridges = bridgesFrom(bridgeQuery.data?.bridges ?? []);
  const bridgePicker = (id: string, name: string, onBridge: (id: string) => void) =>
    <VoiceField label={name}><VoiceSelect required value={id} onChange={e => onBridge(e.target.value)}
      data-debug-id="voice-location-bridge-id">
      <option value="" disabled>{bridgeQuery.isFetching ? 'Loading bridges…' : 'Choose a bridge'}</option>
      {id && !bridges.some(bridge => bridge.id === id) && <option value={id}>{id} (saved)</option>}
      {bridges.map(bridge => <option key={bridge.id} value={bridge.id}>{bridge.name}</option>)}
    </VoiceSelect></VoiceField>;

  return <div className="space-y-3">
    <fieldset className="min-w-0 space-y-1">
      <legend className="mb-1 text-label text-primary">Location</legend>
      <div className="flex flex-wrap gap-2">
        {locations.map(([kind, title]) => <label key={kind} className="relative cursor-pointer">
          <input type="radio" name="voice-location" value={kind} checked={value.kind === kind}
            onChange={() => onChange(defaultLocation(kind))} className="peer sr-only"
            data-debug-id={'voice-location-kind-' + kind} />
          <span className="inline-flex min-h-11 items-center gap-2 rounded-[var(--radius-md)] border border-subtle px-3 text-label text-muted hover:bg-neutral-soft peer-checked:border-strong peer-checked:bg-neutral-soft peer-checked:text-primary peer-checked:[&>svg]:visible peer-focus-visible:outline peer-focus-visible:outline-2 peer-focus-visible:outline-offset-2 peer-focus-visible:outline-focus md:min-h-8">
            <Icon name="check" size="sm" className="invisible shrink-0" />
            {title}
          </span>
        </label>)}
      </div>
    </fieldset>
    {value.kind === 'app' ? <>
      <div className={voiceGrid}>
        <VoiceField label="App"><VoiceSelect required value={value.app_id} data-debug-id="voice-location-app"
          onChange={e => {
            const id = e.target.value;
            const choices = apps.data?.find(item => item.app_id === id)?.envs ?? [];
            onChange({ kind: 'app', app_id: id, env: choices.some(item => item.name === 'prod') ? 'prod' : choices[0]?.name ?? 'prod', service: '' });
          }}>
          <option value="" disabled>{apps.isFetching ? 'Loading apps…' : 'Choose an app'}</option>
          {value.app_id && !app && <option value={value.app_id}>{value.app_id} (saved)</option>}
          {apps.data?.filter(item => !item.deleting).map(item => <option key={item.app_id} value={item.app_id}>{item.name}</option>)}
        </VoiceSelect></VoiceField>
        <VoiceField label="Environment"><VoiceSelect disabled={!appId} value={value.env} data-debug-id="voice-location-environment"
          onChange={e => onChange({ ...value, env: e.target.value === 'dev' ? 'dev' : 'prod', service: '' })}>
          {(!envChoices.length || envChoices.includes('prod') || value.env === 'prod') && <option value="prod">Production</option>}
          {(!envChoices.length || envChoices.includes('dev') || value.env === 'dev') && <option value="dev">Development</option>}
        </VoiceSelect></VoiceField>
        <VoiceField label="HTTP service"><VoiceSelect required value={value.service} disabled={!appId || (appPackage.isFetching && !appPackage.currentData)}
          data-debug-id="voice-location-service" onChange={e => onChange({ ...value, service: e.target.value })}>
          <option value="" disabled>{appPackage.isFetching ? 'Loading services…' : 'Choose a service'}</option>
          {value.service && !services.some(item => item.name === value.service) && <option value={value.service}>{value.service} (saved)</option>}
          {services.map(item => <option key={item.name} value={item.name}>{item.name}</option>)}
        </VoiceSelect></VoiceField>
      </div>
      {apps.isError ? <Text role="body-sm" tone="muted">Couldn’t load apps.</Text> :
        appId && !appPackage.isFetching && !services.length &&
        <Text role="body-sm" tone="muted">{appPackage.isError ? 'Couldn’t load HTTP services for this environment.' : 'No HTTP services were found for this environment.'}</Text>}
    </> : value.kind === 'bridge' ? <div className={voiceGrid}>
      {bridgePicker(value.bridge_id, 'Bridge', bridge_id => onChange({ ...value, bridge_id }))}
      <VoiceField label="Port"><Input required width="full" type="number" min={1} max={65535}
        value={value.port ? String(value.port) : ''} data-debug-id="voice-location-port"
        onChange={port => onChange({ ...value, port: Number(port) })} /></VoiceField>
      <VoiceField label="Host"><Input width="full" value={value.host} placeholder="127.0.0.1"
        data-debug-id="voice-location-host" onChange={host => onChange({ ...value, host })} /></VoiceField>
      <VoiceField label="Scheme"><VoiceSelect value={value.scheme} data-debug-id="voice-location-scheme"
        onChange={e => onChange({ ...value, scheme: e.target.value === 'https' ? 'https' : 'http' })}>
        <option value="http">HTTP</option><option value="https">HTTPS</option>
      </VoiceSelect></VoiceField>
    </div> : <div className={voiceGrid}>
      <VoiceField label="Provider URL"><Input required width="full" type="url" value={value.url} placeholder="https://voice.example"
        data-debug-id="voice-location-url" onChange={url => onChange({ ...value, url, allow_plain_http: /^http:\/\//i.test(url) && value.allow_plain_http })} /></VoiceField>
      {bridgePicker(value.run_from_bridge_id, 'Run from bridge', run_from_bridge_id => onChange({ ...value, run_from_bridge_id }))}
      {/^http:\/\//i.test(value.url.trim()) && <VoiceCheckbox checked={value.allow_plain_http} required
        data-debug-id="voice-location-allow-http" onChange={allow_plain_http => onChange({ ...value, allow_plain_http })}>
        Allow plain HTTP for this provider
      </VoiceCheckbox>}
    </div>}
    {value.kind !== 'app' && bridgeQuery.isError && <Text role="body-sm" tone="muted">Couldn’t load bridges.</Text>}
  </div>;
}
