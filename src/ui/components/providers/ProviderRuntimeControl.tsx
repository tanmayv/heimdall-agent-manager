import { useEffect, useRef, useState, type ReactNode } from 'react';
import { Button, IconButton, Text } from '@ui';
import ProviderIcon from './ProviderIcon';
import { apiErrorText } from '../../api/cookieFetch';
import { providerSetupApi, type BridgeProviderStatus, type ProviderSetupResponse } from './providerSetupApi';
import { ACP_NOT_CHECKED, acpAdapterSummary, acpDisabledReason, acpInstallTerminal, acpSystemRuntime, latestAcpInstall, type AcpInstallCommand, type RuntimeTransport } from './providerRuntime';
import { offersAcpRuntime, runtimeTransportOptionLabel, runtimeTransportTraits } from '../../api/runtimeTransport';

export const ACP_INSTALL_WAIT_MS = 150_000;

/** Debug id suffix of one profile's selector: the provider id for its default profile. */
export const runtimeProfileKey = (row: BridgeProviderStatus) =>
  !row.profile_id || row.profile_id === row.provider ? row.provider : `${row.provider}-${row.profile_id}`;

/**
 * One provider on one bridge, as a group in the bridge page's Providers card: a header
 * row (logo, name, the shared ACP adapter's status and its Check / Install actions)
 * and one row per profile. The transport is chosen per profile (G6): each row has its
 * own Runtime select showing the Hub's resolved value; picking the catalog default
 * (marked "(default)") clears the override. `renderLead` draws a row's name (the
 * bridge page makes it open the profile); `extraRows` are profiles without a status
 * row yet. `status` is the provider's default-profile row; the adapter block is
 * provider-wide and shown only from it (`providerWide` false hides it).
 */
export default function ProviderRuntimeControl({ setup, status, profiles, providerWide = true, disabledReason = '', onChange, renderLead, extraRows }: {
  setup: ProviderSetupResponse;
  status: BridgeProviderStatus;
  profiles?: BridgeProviderStatus[];
  providerWide?: boolean;
  disabledReason?: string;
  onChange: (setup: ProviderSetupResponse) => void;
  renderLead?: (row: BridgeProviderStatus) => ReactNode;
  extraRows?: ReactNode;
}) {
  const rows = profiles ?? [status];
  const provider = status.provider;
  const bridgeId = setup.bridge.bridge_id;
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const [timedOut, setTimedOut] = useState(false);
  const [submitted, setSubmitted] = useState<AcpInstallCommand | null>(null);
  const onChangeRef = useRef(onChange);
  onChangeRef.current = onChange;
  const latest = latestAcpInstall(setup.extension_commands, provider);
  const command = submitted
    ? setup.extension_commands?.find((c) => c.command_id === submitted.command_id) || submitted
    : latest;
  const active = Boolean(command && !acpInstallTerminal(command.status));
  const commandId = active ? command!.command_id : '';

  useEffect(() => {
    if (submitted && setup.extension_commands?.some((c) => c.command_id === submitted.command_id)) setSubmitted(null);
  }, [submitted, setup.extension_commands]);

  useEffect(() => {
    setTimedOut(false);
  }, [commandId]);

  // Poll only an active tracked command, including one recovered after navigation.
  // The independent deadline also stops waiting if a status request never returns.
  useEffect(() => {
    if (!commandId || timedOut) return;
    let cancelled = false;
    let poll: ReturnType<typeof setTimeout>;
    const deadline = setTimeout(() => { setTimedOut(true); }, ACP_INSTALL_WAIT_MS);
    const check = async () => {
      try {
        const result = await providerSetupApi.get(bridgeId, true, true);
        if (!cancelled) {
          onChangeRef.current(result);
          setError('');
        }
      } catch (e) {
        if (!cancelled) setError('Could not refresh adapter installation status: ' + apiErrorText(e));
      }
      if (!cancelled) poll = setTimeout(() => void check(), 1000);
    };
    void check();
    return () => { cancelled = true; clearTimeout(deadline); clearTimeout(poll); };
  }, [bridgeId, commandId, timedOut]);

  async function checkStatus() {
    setBusy(true);
    setError('');
    try {
      // Re-detect on the bridge (Node.js, npm, CLI version) rather than re-read a
      // possibly stale row, so a newly installed tool shows up without a restart.
      onChangeRef.current(await providerSetupApi.redetect(setup, provider));
      // Checking is an explicit retry of the bounded wait, not another install.
      setTimedOut(false);
    } catch (e) { setError(apiErrorText(e)); }
    finally { setBusy(false); }
  }

  async function change(row: BridgeProviderStatus, transport: RuntimeTransport | null) {
    setBusy(true);
    setError('');
    try {
      onChangeRef.current(await providerSetupApi.setTransport(setup, provider, transport, row.profile_id || provider));
    } catch (e) {
      setError(apiErrorText(e));
      // Selecting ACP can start an automatic install without saving the setting.
      try { onChangeRef.current(await providerSetupApi.get(bridgeId, true, true)); } catch { /* keep the original error */ }
    } finally { setBusy(false); }
  }

  async function install() {
    setBusy(true);
    setError('');
    try {
      const result = await providerSetupApi.installAdapter(setup, provider);
      setSubmitted({ command_id: result.command_id, bridge_id: bridgeId, provider,
        kind: 'install_acp_adapter', status: 'queued', message: '', progress_percent: 0 });
      setTimedOut(false);
    } catch (e) { setError(apiErrorText(e)); }
    finally { setBusy(false); }
  }

  const singleReason = status.transports.length === 1 ? `This provider supports only ${status.transports[0].toUpperCase()}.` : '';
  const reason = disabledReason || singleReason;
  // The Hub's verdict decides; the bridge's report only supplies display text.
  const verdict = status.acp_availability || ACP_NOT_CHECKED;
  const acpReason = acpDisabledReason(verdict, status.acp_adapter);
  // Each profile has its own verdict: a profile can be unable to run ACP while the install is ready.
  const rowAcpReason = (row: BridgeProviderStatus) => acpDisabledReason(row.acp_availability || ACP_NOT_CHECKED, row.acp_adapter);
  // A missing host prerequisite is fixed by the user; the action re-detects it.
  const prerequisite = verdict.reason === 'adapter_missing_node' || verdict.reason === 'adapter_missing_npm';
  const adapterError = status.acp_adapter?.error || '';
  const installCommand = status.acp_adapter?.install_command || '';
  const offersAcp = offersAcpRuntime(status.transports);
  const installable = providerWide && offersAcp && (verdict.fix === 'install_adapter' || verdict.fix === 'check_now');
  const failed = command?.status === 'failed' || command?.status === 'cancelled';
  // Descriptor data (Hub) or the bridge report, never the provider id (G9).
  const system = status.acp_runtime_kind === 'system' || acpSystemRuntime(status.acp_adapter);
  const help = `Chosen per ${status.display_name} profile on this bridge. Applies on the next launch; running agents keep their runtime.`;
  return (
    <div className="min-w-0">
      <div className="flex min-w-0 flex-wrap items-start gap-3 bg-surface-raised/40 px-4 py-3">
        <ProviderIcon provider={provider} size={20} className="mt-0.5" />
        <div className="min-w-0 flex-1">
          <Text as="div" role="title">{status.display_name}</Text>
          {providerWide && offersAcp ? <div data-debug-id={`providers-acp-status-${provider}`} role="status" className="space-y-1 break-words text-xs text-muted">
            <p>{acpAdapterSummary(status.acp_adapter)}</p>
            {/* The bridge's own error is shown once; the install command appears once too. */}
            {acpReason && acpReason !== adapterError ? <p>{acpReason}</p> : null}
            {adapterError ? <p className="text-danger">{installCommand && adapterError.endsWith(installCommand)
              ? <>{adapterError.slice(0, -installCommand.length)}<code data-debug-id={`providers-acp-install-command-${provider}`} className="break-all">{installCommand}</code></>
              : adapterError}</p> : null}
            {installCommand && !adapterError.endsWith(installCommand) ? <p>Run on the bridge host: <code data-debug-id={`providers-acp-install-command-${provider}`} className="break-all">{installCommand}</code></p> : null}
            {status.acp_adapter?.diagnostic ? <pre data-debug-id={`providers-acp-diagnostic-${provider}`} className="max-h-40 overflow-auto whitespace-pre-wrap rounded bg-surface-raised p-2 text-xs">{status.acp_adapter.diagnostic}</pre> : null}
            {command ? <p className={failed ? 'text-danger' : ''}>{system ? 'Check' : 'Installation'}: {command.status}{command.message ? ` · ${command.message}` : ''}</p> : null}
            {active && !timedOut ? <progress aria-label={system ? 'ACP CLI check progress' : 'ACP adapter installation progress'} max={100} value={Math.max(0, Math.min(100, command?.progress_percent || 0))} /> : null}
            {timedOut ? <p role="alert">{system ? 'The CLI check' : 'Installation status'} did not finish within 150 seconds. Check again to refresh; the bridge may still be {system ? 'checking' : 'installing'}.</p> : null}
            {command?.status === 'succeeded' && !runtimeTransportTraits(status.effective_transport).acpRuntime && !system ? <p>Adapter installed. Select ACP to use it on the next launch.</p> : null}
          </div> : null}
        </div>
        {installable ? <Button size="sm" variant="secondary" data-debug-id={`providers-acp-install-${provider}`}
          title={disabledReason || acpReason || undefined}
          disabled={Boolean(disabledReason) || !setup.acp_runtime_supported || busy || active}
          onClick={() => void install()}>{system || prerequisite ? 'Re-check' : 'Install adapter'}</Button> : null}
        {providerWide && offersAcp ? <IconButton icon="refresh" size="sm" label="Check again" data-debug-id={`providers-acp-check-${provider}`}
          disabled={busy} onClick={() => void checkStatus()} /> : null}
      </div>
      {rows.map((row) => {
        const key = runtimeProfileKey(row);
        const rowReason = rowAcpReason(row);
        const name = row.label || row.profile_id || row.display_name;
        return <div key={key} className="flex min-w-0 flex-wrap items-center gap-3 border-t border-subtle px-4 py-2.5">
          <div className="min-w-0 flex-1">{renderLead ? renderLead(row) : <Text as="span" role="body">{name}</Text>}</div>
          <select aria-label={`${name} runtime`} title={reason || help}
            data-debug-id={`providers-runtime-select-${key}`}
            value={row.effective_transport ?? ''} disabled={Boolean(reason) || busy || (active && !timedOut)}
            onChange={(e) => void change(row, e.target.value === row.default_transport ? null : e.target.value as RuntimeTransport)}
            className="min-h-8 rounded-md border border-subtle bg-surface px-2 text-sm text-primary disabled:opacity-50">
            {/* No resolved value from the Hub: show that, never a guess. */}
            {row.effective_transport === null ? <option value="" disabled>Unknown</option> : null}
            {row.transports.map((transport) => <option key={transport} value={transport}
              disabled={runtimeTransportTraits(transport).acpRuntime && Boolean(rowReason)} title={runtimeTransportTraits(transport).acpRuntime ? rowReason : undefined}>
              {runtimeTransportOptionLabel(transport, status.acp_protocol)}{transport === row.default_transport && row.transports.length > 1 ? ' (default)' : ''}</option>)}
          </select>
          {rows.length > 1 && row.acp_availability && row.acp_availability.reason !== verdict.reason && rowReason
            ? <p data-debug-id={`providers-runtime-profile-acp-${key}`} className="w-full text-xs text-muted">{rowReason}</p> : null}
        </div>;
      })}
      {extraRows}
      {error ? <p role="alert" className="break-words border-t border-subtle px-4 py-2 text-xs text-danger">{error}</p> : null}
    </div>
  );
}

/**
 * One profile's runtime select on its own (the profile page's Settings card). Same
 * rules as the provider group's per-profile select: the Hub's resolved value, the
 * profile's own ACP verdict, and the catalog default clears the override.
 */
export function ProfileRuntimeSelect({ setup, row, disabledReason = '', onChange }: {
  setup: ProviderSetupResponse;
  row: BridgeProviderStatus;
  disabledReason?: string;
  onChange: (setup: ProviderSetupResponse) => void;
}) {
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const rowReason = acpDisabledReason(row.acp_availability || ACP_NOT_CHECKED, row.acp_adapter);
  const installing = Boolean(latestAcpInstall(setup.extension_commands, row.provider) && !acpInstallTerminal(latestAcpInstall(setup.extension_commands, row.provider)!.status));
  const reason = disabledReason || (row.transports.length === 1 ? `This provider supports only ${row.transports[0].toUpperCase()}.` : '');
  async function change(transport: RuntimeTransport | null) {
    setBusy(true);
    setError('');
    try {
      onChange(await providerSetupApi.setTransport(setup, row.provider, transport, row.profile_id || row.provider));
    } catch (e) { setError(apiErrorText(e)); }
    finally { setBusy(false); }
  }
  return (
    <div className="space-y-1">
      <select aria-label="Runtime" data-debug-id={`profile-runtime-${runtimeProfileKey(row)}`} title={reason || 'Applies on the next launch; running agents keep their runtime.'}
        value={row.effective_transport ?? ''} disabled={Boolean(reason) || busy || installing}
        onChange={(e) => void change(e.target.value === row.default_transport ? null : e.target.value as RuntimeTransport)}
        className="min-h-9 rounded-md border border-subtle bg-surface px-2 text-sm text-primary disabled:opacity-50">
        {row.effective_transport === null ? <option value="" disabled>Unknown</option> : null}
        {row.transports.map((transport) => <option key={transport} value={transport}
          disabled={runtimeTransportTraits(transport).acpRuntime && Boolean(rowReason)}>
          {runtimeTransportOptionLabel(transport, row.acp_protocol)}{transport === row.default_transport && row.transports.length > 1 ? ' (default)' : ''}</option>)}
      </select>
      {rowReason && offersAcpRuntime(row.transports) ? <p className="text-xs text-muted">{rowReason}</p> : null}
      {error ? <p role="alert" className="text-xs text-danger">{error}</p> : null}
    </div>
  );
}
