import { isBridgeConnected } from '../../utils/bridgeConnected.ts';
import { Fragment, useEffect, useRef, useState, type ReactNode } from 'react';
import { useDispatch, useSelector } from 'react-redux';
import { Alert, Button, Icon, IconButton, Panel, Spinner, Text, Toggle } from '@ui';
import { heimdallApi } from '../../api/heimdallApi';
import { apiErrorText, cookieMutation } from '../../api/cookieFetch';
import { selectIsVaultUnlocked } from '../../store/vaultSlice';
import { encryptVaultText } from '../../utils/vaultCrypto';
import { providerSetupApi, type BridgeProviderStatus, type ProviderSetupResponse } from './providerSetupApi';
import { GENERIC_PROFILE_FIELDS, type ProfileConfigDir, type ProfileFields } from '../../api/endpoints/bridgeSupport';
import ProviderRuntimeControl, { ProfileRuntimeSelect } from './ProviderRuntimeControl';
import ProviderIcon from './ProviderIcon';
import { offersAcpRuntime } from '../../api/runtimeTransport';
import {
  configDirectoryMode,
  generateConfigDirectory,
  type ConfigDirectoryMode,
  decodeProfileArgs,
  encodeProfileArgs,
  environmentForSave,
  generateProfileId,
  profileIdentityError,
  profileLabel,
  providerProfilesApi,
  type ProfileMetadata,
  type ProviderProfile,
  type ProfileEnv,
} from './providerProfiles';
import ProviderExtensionInstallAction from '../extension/ProviderExtensionInstallAction';
import BridgeContextWindows from '../settings/BridgeContextWindows';
import ProviderBinaryPath from './ProviderBinaryPath';
import { providerEnabledView } from './providerEnabledState';
import ProviderTestRunModal, { type ProviderTestTarget } from './ProviderTestRunModal';

const fieldClass =
  'min-w-0 w-full rounded-[var(--radius-md)] border border-subtle bg-[var(--color-border-subtle)] px-3 py-2 text-sm text-primary focus-visible:outline-none focus-visible:border-accent focus-visible:shadow-focus disabled:opacity-50';
const runtimeFieldClass = fieldClass + ' font-[family-name:var(--font-mono)]';
// Profile accents are serialized hex values, independent of the active theme.
const defaultAccent = '#9c9c9c';
const newProfile = (provider: string, used: string[]): ProviderProfile => ({
  profile_id: generateProfileId(provider, used),
  provider,
  label_enc: '',
  accent: defaultAccent,
  enabled: true,
  environment: [],
  config: {},
});

export function ProfileRuntimeEditor({
  profile,
  configDir = null,
  profileFields: declaredFields,
  onChange,
  disabled = false,
  onValidationChange,
  advancedExtra,
}: {
  profile: ProviderProfile;
  /** Hub-declared config directory for profile.provider (row.profile_config_dir); null hides it. */
  configDir?: ProfileConfigDir | null;
  /**
   * Hub-declared provider-specific fields for profile.provider (row.profile_fields).
   * null: the Hub predates them, so the generic fields show with a note; undefined: generic.
   */
  profileFields?: ProfileFields | null;
  onChange: (p: ProviderProfile) => void;
  disabled?: boolean;
  onValidationChange?: (error: string) => void;
  /** More rows for the Advanced section (the profile page adds identity and context windows). */
  advancedExtra?: ReactNode;
}) {
  const profileFields = declaredFields || GENERIC_PROFILE_FIELDS;
  const olderHub = declaredFields === null;
  const ownsConfigDir = configDir?.field === 'config_dir';
  const setsEnv = (rest: string) => (configDir?.env ? `Sets ${configDir.env}. ${rest}` : rest);
  const config = (key: keyof ProviderProfile['config'], value: unknown) =>
    onChange({ ...profile, config: { ...profile.config, [key]: value } });
  const row = (
    key: keyof ProviderProfile['config'],
    label: string,
    help: string,
    // A secret field is the profile's one bridge-stored secret, api_key
    // (profile_config_env_field on the bridge).
    secret = false,
    placeholder = '',
  ) => (
    <SettingRow label={label} help={help} htmlFor={'profile-config-' + key}>
      <input
        id={'profile-config-' + key}
        className={runtimeFieldClass}
        data-debug-id={'profile-config-' + key}
        type={secret ? 'password' : 'text'}
        autoComplete="off"
        disabled={disabled}
        value={String(profile.config[key] || '')}
        placeholder={
          secret && profile.config.api_key_redacted
            ? 'Stored secret, enter a new value to replace'
            : placeholder || undefined
        }
        onChange={(e) => {
          if (secret)
            onChange({
              ...profile,
              config: {
                ...profile.config,
                api_key: e.target.value,
                api_key_redacted: profile.config.api_key_redacted,
              },
            });
          else config(key, e.target.value);
        }}
      />
      {secret && profile.config.api_key_redacted ? (
        <Button
          size="sm"
          variant="ghost"
          disabled={disabled}
          className="text-danger"
          data-debug-id="profile-api-key-clear"
          onClick={() =>
            onChange({
              ...profile,
              config: { ...profile.config, api_key: '', api_key_redacted: false },
            })
          }
        >
          Clear stored secret
        </Button>
      ) : null}
    </SettingRow>
  );
  const [directoryMode, setDirectoryMode] = useState(() =>
    configDirectoryMode(profile.config.config_dir),
  );
  const randomDirectory = useRef(directoryMode === 'random' ? profile.config.config_dir || '' : '');
  const customDirectory = useRef(directoryMode === 'custom' ? profile.config.config_dir || '' : '');
  const directoryError =
    ownsConfigDir &&
    directoryMode === 'custom' &&
    !profile.config.config_dir?.trim()
      ? 'Enter a custom config directory.'
      : '';
  useEffect(() => {
    onValidationChange?.(directoryError);
  }, [directoryError, onValidationChange]);
  const changeDirectoryMode = (mode: ConfigDirectoryMode) => {
    if (directoryMode === 'custom') customDirectory.current = profile.config.config_dir || '';
    if (mode === 'random' && !randomDirectory.current)
      randomDirectory.current = generateConfigDirectory(profile.provider);
    setDirectoryMode(mode);
    config(
      'config_dir',
      mode === 'inherit'
        ? ''
        : mode === 'random'
          ? randomDirectory.current
          : customDirectory.current,
    );
  };
  const [args, setArgs] = useState(() => decodeProfileArgs(profile.config.launch_args));
  const changeArgs = (next: string[]) => {
    setArgs(next);
    config('launch_args', encodeProfileArgs(next, false));
  };
  const env = (index: number, patch: Partial<ProfileEnv>) =>
    onChange({
      ...profile,
      environment: profile.environment.map((e, i) => (i === index ? { ...e, ...patch } : e)),
    });
  const advancedRows = [
    configDir?.field === 'home_path'
      ? row('home_path', 'Home directory', setsEnv(
          configDir.generated && profile.profile_id !== profile.provider
            ? 'Leave blank for a private folder with its own sign-in.'
            : 'Leave blank to inherit.',
        ))
      : null,
    profileFields.shadow_home ? row('shadow_home_path', 'Shadow home', 'Optional private overlay with its own sign-in and state.') : null,
  ];
  return (
    <fieldset disabled={disabled} className="min-w-0 contents">
      {ownsConfigDir ? (
        <SettingRow label="Sign-in" htmlFor="profile-config-dir-mode" help={directoryMode === 'inherit'
          ? 'Uses the bridge’s own login and settings for this provider.'
          : directoryMode === 'random'
            ? 'A private folder is created on save. Sign in once for this profile.'
            : setsEnv('Use an absolute path, or ~ for the bridge home.')}>
          <select
            id="profile-config-dir-mode"
            className={fieldClass}
            data-debug-id="profile-config-dir-mode"
            value={directoryMode}
            onChange={(e) => changeDirectoryMode(e.target.value as ConfigDirectoryMode)}
          >
            <option data-debug-id="profile-config-dir-mode-inherit" value="inherit">Shared with the bridge</option>
            <option data-debug-id="profile-config-dir-mode-random" value="random">Separate</option>
            <option data-debug-id="profile-config-dir-mode-custom" value="custom">Custom folder</option>
          </select>
          {directoryMode !== 'inherit' ? (
            <input
              aria-label={directoryMode === 'random' ? 'Folder on the bridge' : 'Custom folder on the bridge'}
              className={runtimeFieldClass}
              data-debug-id="profile-config-config_dir"
              autoComplete="off"
              readOnly={directoryMode === 'random'}
              value={profile.config.config_dir || ''}
              required={directoryMode === 'custom'}
              aria-invalid={Boolean(directoryError)}
              onChange={(e) => config('config_dir', e.target.value)}
            />
          ) : null}
          {directoryError ? <p role="alert" className="text-xs text-danger">{directoryError}</p> : null}
        </SettingRow>
      ) : null}
      {profileFields.auth_methods.length ? (
        <SettingRow label="Authentication" htmlFor="profile-auth-method">
          <select
            id="profile-auth-method"
            className={fieldClass}
            data-debug-id="profile-auth-method"
            value={profile.config.auth_method || ''}
            onChange={(e) => config('auth_method', e.target.value)}
          >
            <option value="">Default</option>
            {profileFields.auth_methods.map((m) => (
              <option key={m}>{m}</option>
            ))}
          </select>
        </SettingRow>
      ) : null}
      {profileFields.env_fields.map((f) => (
        <Fragment key={f.field}>
          {row(f.field as keyof ProviderProfile['config'], f.label, f.help, f.secret)}
        </Fragment>
      ))}
      {row('binary_path', 'Executable', 'Optional. A command name or absolute path on this bridge.', false, 'Detected automatically')}
      {olderHub ? (
        <p role="note" className="border-t border-subtle px-4 py-3 text-xs text-muted" data-debug-id="profile-fields-older-hub">
          This Hub is older than the app; some provider-specific fields are unavailable.
        </p>
      ) : null}
      <details data-debug-id="profile-advanced" className="group border-t border-subtle">
        <summary className="flex cursor-pointer list-none items-center gap-2 px-4 py-3 text-sm font-medium text-primary">
          <Icon name="chevron-right" size="sm" className="text-muted transition-transform group-open:rotate-90" />
          Advanced
        </summary>
        <div>
          {advancedRows}
          {profileFields.launch_args ? (
            <SettingRow label="Launch arguments" help="One literal argument per row. No shell expansion; up to 32 arguments.">
              {args.map((arg, i) => (
                <div className="flex gap-2" key={i}>
                  <input
                    aria-label={'Argument ' + (i + 1)}
                    data-debug-id={'profile-arg-' + i}
                    className={runtimeFieldClass}
                    value={arg}
                    onChange={(e) => changeArgs(args.map((a, j) => (j === i ? e.target.value : a)))}
                  />
                  <IconButton icon="close" size="sm" label={'Remove argument ' + (i + 1)}
                    data-debug-id={'profile-arg-remove-' + i}
                    onClick={() => changeArgs(args.filter((_, j) => j !== i))} />
                </div>
              ))}
              <Button size="sm" variant="ghost" data-debug-id="profile-arg-add" disabled={args.length >= 32}
                onClick={() => changeArgs([...args, ''])}>Add argument</Button>
            </SettingRow>
          ) : null}
          <SettingRow label="Environment" help="Stored on this bridge only, never sent to the Hub. An empty replacement keeps a stored secret; Clear erases it.">
            {profile.environment.map((entry, i) => (
              <div key={i} className="space-y-2 rounded-lg border border-subtle p-2" data-debug-id={'profile-env-row-' + i}>
                <div className="grid gap-2 sm:grid-cols-2">
                  <input
                    aria-label={'Variable name ' + (i + 1)}
                    className={runtimeFieldClass}
                    data-debug-id={'profile-env-name-' + i}
                    placeholder="NAME"
                    value={entry.name}
                    disabled={disabled || Boolean(entry.value_redacted)}
                    onChange={(e) => env(i, { name: e.target.value })}
                  />
                  <input
                    aria-label={'Variable value ' + (i + 1)}
                    type={entry.sensitive ? 'password' : 'text'}
                    autoComplete="off"
                    className={runtimeFieldClass}
                    data-debug-id={'profile-env-value-' + i}
                    placeholder={entry.value_redacted ? 'Stored secret, enter a new value to replace' : 'Value'}
                    value={entry.value}
                    onChange={(e) => env(i, { value: e.target.value })}
                  />
                </div>
                <div className="flex flex-wrap items-center gap-3 text-xs">
                  <label className="flex items-center gap-1 text-muted">
                    <input
                      type="checkbox"
                      data-debug-id={'profile-env-sensitive-' + i}
                      checked={entry.sensitive}
                      disabled={disabled || Boolean(entry.value_redacted && !entry.value)}
                      onChange={(e) => env(i, { sensitive: e.target.checked, value_redacted: false })}
                    />
                    Secret
                  </label>
                  <span className="flex-1" />
                  {entry.value_redacted ? (
                    <Button size="sm" variant="ghost" className="text-danger" data-debug-id={'profile-env-clear-' + i}
                      onClick={() => env(i, { value: '', value_redacted: false, keep: false })}>Clear stored secret</Button>
                  ) : null}
                  <Button size="sm" variant="ghost" data-debug-id={'profile-env-remove-' + i}
                    onClick={() => onChange({ ...profile, environment: profile.environment.filter((_, j) => j !== i) })}>Remove</Button>
                </div>
              </div>
            ))}
            <Button size="sm" variant="ghost" data-debug-id="profile-env-add"
              onClick={() => onChange({ ...profile, environment: [...profile.environment, { name: '', value: '', sensitive: true }] })}>Add variable</Button>
          </SettingRow>
          {profileFields.custom_models ? (
            <SettingRow label="Custom models" htmlFor="profile-custom-models" help="One model ID per line, in addition to discovered models.">
              <textarea
                id="profile-custom-models"
                className={runtimeFieldClass}
                rows={3}
                data-debug-id="profile-custom-models"
                value={(profile.config.custom_models || []).join('\n')}
                onChange={(e) => config('custom_models', e.target.value.split('\n'))}
              />
            </SettingRow>
          ) : null}
          {advancedExtra}
        </div>
      </details>
    </fieldset>
  );
}

/** A label-left settings row, the layout every card on the bridge pages uses. */
export function SettingRow({ label, help, htmlFor, children }: { label: string; help?: string; htmlFor?: string; children: ReactNode }) {
  return (
    <div className="grid min-w-0 gap-1.5 border-t border-subtle px-4 py-3 sm:grid-cols-[9rem_minmax(0,1fr)] sm:items-start sm:gap-4">
      {htmlFor ? <label htmlFor={htmlFor} className="pt-1.5 text-sm text-muted">{label}</label> : <span className="pt-1.5 text-sm text-muted">{label}</span>}
      <div className="min-w-0 space-y-2">
        {children}
        {help ? <p className="text-xs text-muted">{help}</p> : null}
      </div>
    </div>
  );
}

/** A bridge's provider profiles and runtime settings, shown on that bridge's Settings page. */
export default function ProviderProfilesSurface({ bridge }: { bridge: any }) {
  const bridgeId = String(bridge?.bridge_id || bridge?.id || '');
  const unlocked = useSelector(selectIsVaultUnlocked);
  const editable = unlocked && isBridgeConnected(bridge) && bridge?.vault_status === 'unlocked';
  const editableRef = useRef(editable);
  editableRef.current = editable;
  const dispatch = useDispatch();
  const [profiles, setProfiles] = useState<ProfileMetadata[]>([]);
  const [statuses, setStatuses] = useState<BridgeProviderStatus[]>([]);
  const [providerSetup, setProviderSetup] = useState<ProviderSetupResponse | null>(null);
  const runtimeChanged = (result: ProviderSetupResponse) => {
    setProviderSetup(result);
    setStatuses(result.providers);
    dispatch(heimdallApi.util.invalidateTags([{ type: 'BridgeProviders', id: bridgeId }]));
  };
  const [labels, setLabels] = useState<Record<string, string>>({});
  const [selected, setSelected] = useState('');
  const [draft, setDraft] = useState<ProviderProfile | null>(null);
  const [label, setLabel] = useState('');
  const [step, setStep] = useState<number | null>(null);
  const [busy, setBusy] = useState(false);
  const [loaded, setLoaded] = useState(false);
  const [error, setError] = useState('');
  const [runtimeError, setRuntimeError] = useState('');
  const [confirmDelete, setConfirmDelete] = useState(false);
  const [savedDraft, setSavedDraft] = useState<ProviderProfile | null>(null);
  const [savedLabel, setSavedLabel] = useState('');
  const [testModelId, setTestModelId] = useState('');
  const [testTarget, setTestTarget] = useState<ProviderTestTarget | null>(null);
  const [revision, setRevision] = useState(0);
  const refresh = () => {
    setRevision((v) => v + 1);
    dispatch(heimdallApi.util.invalidateTags([{ type: 'BridgeProviders', id: bridgeId }]));
  };
  useEffect(() => {
    let cancelled = false;
    setLoaded(false);
    void Promise.all([providerProfilesApi.list(bridgeId), providerSetupApi.get(bridgeId, true)])
      .then(async ([metadata, status]) => {
        const rows = [...metadata];
        for (const s of status.providers)
          if (!rows.some((p) => p.profile_id === (s.profile_id || s.provider)))
            rows.push({
              profile_id: s.profile_id || s.provider,
              provider: s.provider,
              label_enc: s.label_enc || '',
              accent: s.accent || '',
              enabled: s.enabled,
              state: s.profile_state,
            });
        const names = await Promise.all(
          rows.map(async (p) => [
            p.profile_id,
            await profileLabel(
              p,
              p.profile_id === p.provider
                ? status.providers.find((s) => s.provider === p.provider)?.display_name
                : '',
            ),
          ]),
        );
        if (!cancelled) {
          setProfiles(rows);
          setStatuses(status.providers);
          setProviderSetup(status);
          setLabels(Object.fromEntries(names));
          setLoaded(true);
        }
      })
      .catch((e) => {
        if (!cancelled) {
          setError(apiErrorText(e));
          setLoaded(true);
        }
      });
    return () => {
      cancelled = true;
    };
  }, [bridgeId, revision, unlocked]);
  useEffect(() => {
    if (!editable) {
      setDraft(null);
      setSelected('');
      setStep(null);
      setLabel('');
    }
  }, [editable]);
  async function edit(p: ProfileMetadata) {
    setBusy(true);
    setError('');
    setDraft(null);
    setConfirmDelete(false);
    setSelected(p.profile_id);
    setTestModelId('');
    setStep(null);
    try {
      const full = await providerProfilesApi.operate(bridgeId, p.profile_id, 'get');
      if (full && editableRef.current) {
        // Edit persisted configuration; runtime availability is an independent projection.
        setDraft(full);
        setSavedDraft(full);
        setSavedLabel(labels[p.profile_id] || p.profile_id);
        setLabel(labels[p.profile_id] || p.profile_id);
      }
    } catch (e) {
      setError(apiErrorText(e));
    } finally {
      setBusy(false);
    }
  }
  async function save() {
    if (!draft) return;
    if (runtimeError) {
      setError(runtimeError);
      return;
    }
    setBusy(true);
    setError('');
    try {
      const identityError = profileIdentityError(
        draft.profile_id,
        label,
        draft.accent,
        step !== null ? profiles.map((p) => p.profile_id) : [],
        step !== null ? drivers : [],
      );
      if (
        identityError &&
        !(
          step === null &&
          draft.profile_id === draft.provider &&
          identityError.includes('reserved')
        )
      )
        throw new Error(identityError);
      await providerProfilesApi.operate(bridgeId, draft.profile_id, 'upsert', {
        ...draft,
        profile_id: undefined,
        label_enc: await encryptVaultText(label.trim()),
        environment: environmentForSave(draft.environment),
        config: {
          ...draft.config,
          api_key_redacted: Boolean(draft.config.api_key_redacted && !draft.config.api_key),
          launch_args: encodeProfileArgs(decodeProfileArgs(draft.config.launch_args)),
          custom_models: (draft.config.custom_models || []).map((s) => s.trim()).filter(Boolean),
        },
      });
      const saved = draft;
      setDraft(null);
      setLabel('');
      setSelected('');
      setStep(null);
      refresh();
      // The legacy enable setting can override registry metadata. Existing rows
      // need its enablement updated too; new custom profiles default to enabled.
      if (step === null && currentStatus && currentStatus.enabled !== saved.enabled) {
        try {
          if (saved.enabled)
            await cookieMutation(
              '/bridges/' + encodeURIComponent(bridgeId) + '/providers/discover',
              'POST',
              { stage: 'providers', providers: [saved.provider], profile_id: saved.profile_id },
            );
          await cookieMutation(
            '/bridges/' +
              encodeURIComponent(bridgeId) +
              '/providers/' +
              encodeURIComponent(saved.provider),
            'PUT',
            { enabled: saved.enabled, profile_id: saved.profile_id },
          );
        } catch (e) {
          setError('Profile saved, but enablement could not be updated: ' + apiErrorText(e));
        }
      }
      refresh();
      const id = saved.profile_id;
      // Fetch a redacted view after save so replacement secrets leave React state.
      const full = await providerProfilesApi.operate(bridgeId, id, 'get');
      if (full && editableRef.current) {
        setDraft(full);
        setSavedDraft(full);
        const savedName = await profileLabel(full);
        setLabel(savedName);
        setSavedLabel(savedName);
        setSelected(id);
      }
    } catch (e) {
      setError(apiErrorText(e));
    } finally {
      setBusy(false);
    }
  }
  async function removeOrReset() {
    if (!draft) return;
    setBusy(true);
    setError('');
    try {
      await providerProfilesApi.operate(
        bridgeId,
        draft.profile_id,
        draft.profile_id === draft.provider ? 'reset' : 'remove',
      );
      setDraft(null);
      setLabel('');
      setSelected('');
      setConfirmDelete(false);
      refresh();
    } catch (e: any) {
      setError(
        e?.code === 'profile_in_use'
          ? 'This profile is in use. Change the referenced agents and fleet rows before deleting it. ' +
              JSON.stringify(e.details || {})
          : apiErrorText(e),
      );
    } finally {
      setBusy(false);
    }
  }
  async function discover(stage: string) {
    setBusy(true);
    setError('');
    try {
      await cookieMutation(
        '/bridges/' + encodeURIComponent(bridgeId) + '/providers/discover',
        'POST',
        { stage, ...(draft ? { providers: [draft.provider], profile_id: draft.profile_id } : {}) },
      );
      refresh();
    } catch (e) {
      setError(apiErrorText(e));
    } finally {
      setBusy(false);
    }
  }
  const drivers = Array.from(new Set(statuses.map((s) => s.provider))).sort();
  const currentStatus = statuses.find(
    (s) => s.provider === draft?.provider && (s.profile_id || s.provider) === draft?.profile_id,
  );
  // Config-directory support is per provider, so any row of the provider (a new
  // profile has none of its own yet) carries it.
  const draftConfigDir =
    statuses.find((s) => s.provider === draft?.provider && s.profile_config_dir)?.profile_config_dir ?? null;
  // null (a row from a Hub without profile_fields) shows the older-Hub note;
  // no row at all leaves the generic fields.
  const draftProfileRow = statuses.find((s) => s.provider === draft?.provider);
  const draftProfileFields = draftProfileRow ? draftProfileRow.profile_fields : undefined;
  // Single fix for "profile enabled, disabled on this bridge": set the bridge flag only.
  async function enableOnBridge() {
    if (!draft) return;
    setBusy(true);
    setError('');
    try {
      await cookieMutation(
        '/bridges/' + encodeURIComponent(bridgeId) + '/providers/' + encodeURIComponent(draft.provider),
        'PUT',
        { enabled: true, profile_id: draft.profile_id },
      );
      refresh();
    } catch (e) {
      setError('Could not enable on this bridge: ' + apiErrorText(e));
    } finally {
      setBusy(false);
    }
  }
  const testModels = (currentStatus?.models || []).filter((m) => m.state === 'active');
  const testModel = testModels.find((m) => m.model_id === testModelId) || testModels[0];
  const draftChanged = Boolean(
    draft && (JSON.stringify(draft) !== JSON.stringify(savedDraft) || label !== savedLabel),
  );
  const editing = Boolean(draft || selected || step !== null);
  const closeEditor = () => {
    setDraft(null);
    setLabel('');
    setStep(null);
    setSelected('');
    setConfirmDelete(false);
    setRuntimeError('');
  };
  const humanState = (state: string) => (state === 'missing' ? 'Not found' : state.charAt(0).toUpperCase() + state.slice(1).replaceAll('_', ' '));
  // A row's one-word problem, if any: off, or a state other than present.
  const rowHint = (p: ProfileMetadata, s: BridgeProviderStatus | undefined) => {
    const ev = providerEnabledView(p.enabled, s?.enabled);
    if (!ev.enabled) return { text: p.enabled ? 'Off on this bridge' : 'Off', tone: 'muted' as const };
    const state = p.state && p.state !== 'ok' ? p.state : s?.state && s.state !== 'present' ? s.state : '';
    return state ? { text: humanState(state), tone: 'warning' as const } : null;
  };
  const lead = (p: ProfileMetadata) => {
    const s = statuses.find((row) => (row.profile_id || row.provider) === p.profile_id);
    const hint = rowHint(p, s);
    return (
      <button
        type="button"
        data-debug-id={'profile-select-' + p.profile_id}
        disabled={!editable || busy}
        onClick={() => void edit(p)}
        className="group flex w-full min-w-0 items-center gap-2 rounded text-left focus-visible:outline-none focus-visible:shadow-focus disabled:cursor-not-allowed"
      >
        <span className="h-2 w-2 shrink-0 rounded-full" style={{ backgroundColor: p.accent || 'var(--color-text-muted)' }} />
        <Text as="span" role="body" className="min-w-0 truncate group-enabled:group-hover:underline">{labels[p.profile_id] || p.profile_id}</Text>
        {hint ? <Text as="span" role="caption" tone={hint.tone}>{hint.text}</Text> : null}
        <Icon name="chevron-right" size="sm" className="ml-auto text-muted" />
      </button>
    );
  };
  const providerName = (driver: string) => statuses.find((s) => s.provider === driver)?.display_name || driver;
  const runtimeRow = draft && step === null
    ? statuses.find((s) => s.provider === draft.provider && (s.profile_id || s.provider) === draft.profile_id) : undefined;
  const enabled = draft ? providerEnabledView(draft.enabled, currentStatus?.enabled) : null;
  const statusWord = !draft ? '' : !draft.enabled ? 'Disabled'
    : currentStatus?.enabled === false ? 'Off on this bridge'
    : currentStatus?.state === 'present' ? 'Ready' : currentStatus?.state ? humanState(currentStatus.state) : 'Not checked';
  const statusTone = statusWord === 'Ready' ? 'bg-success' : statusWord === 'Disabled' || statusWord === 'Not checked' ? 'bg-strong' : 'bg-warning';
  async function checkAgain() {
    await discover('providers');
    await discover('models');
  }
  const lockedNote = !editable ? (
    <p className="rounded-lg bg-neutral-soft p-3 text-sm text-muted" data-debug-id="profile-locked">
      Connect and unseal this bridge, and unlock this device, to edit profiles.
    </p>
  ) : null;
  const errorNote = error ? <Alert tone="danger">{error}</Alert> : null;
  return (
    <div data-debug-id="provider-profiles" className="min-w-0 w-full space-y-3">
      {!editing ? <>
        <div className="flex flex-wrap items-center gap-2">
          <Text as="h2" role="heading" className="mr-auto">Providers</Text>
          <Button variant="ghost" size="sm" data-debug-id="profiles-refresh" disabled={!editable || busy} onClick={() => void discover('providers')}>Scan</Button>
          <Button
            variant="secondary"
            size="sm"
            data-debug-id="profile-add"
            disabled={!editable || busy || !drivers.length}
            onClick={() => {
              setDraft(newProfile(drivers[0], profiles.map((p) => p.profile_id)));
              setLabel('');
              setSelected('');
              setStep(0);
              setError('');
              setRuntimeError('');
              setConfirmDelete(false);
            }}
          >
            Add provider
          </Button>
        </div>
        {lockedNote}
        {errorNote}
        {!loaded ? <Spinner size="sm" /> : null}
        <Panel padding="none" className="overflow-hidden" data-debug-id="profiles-list">
          <div className="divide-y divide-subtle">
            {drivers.map((driver) => {
              const metas = profiles.filter((p) => p.provider === driver);
              const rows = statuses.filter((s) => s.provider === driver);
              // The provider-wide adapter block comes from the default-profile row only.
              const defaultRow = rows.find((s) => (s.profile_id || s.provider) === driver);
              const metaFor = (row: BridgeProviderStatus) => metas.find((p) => p.profile_id === (row.profile_id || row.provider));
              const orphans = metas.filter((p) => !rows.some((row) => (row.profile_id || row.provider) === p.profile_id));
              const orphanRows = orphans.map((p) => <div key={p.profile_id} className="border-t border-subtle px-4 py-2.5">{lead(p)}</div>);
              return providerSetup && rows.length ? (
                <ProviderRuntimeControl key={driver} setup={providerSetup} status={defaultRow || rows[0]} profiles={rows} providerWide={Boolean(defaultRow)}
                  disabledReason={!editable ? 'Connect and unseal this bridge, and unlock this device, to change its runtime.' : busy ? 'Finish the profile operation first.' : ''}
                  onChange={runtimeChanged}
                  renderLead={(row) => { const p = metaFor(row); return p ? lead(p) : <Text as="span" role="body">{row.label || row.profile_id || row.display_name}</Text>; }}
                  extraRows={orphanRows} />
              ) : (
                <div key={driver}>
                  <div className="flex items-center gap-3 px-4 py-3"><ProviderIcon provider={driver} size={20} /><Text role="title">{providerName(driver)}</Text></div>
                  {metas.map((p) => <div key={p.profile_id} className="border-t border-subtle px-4 py-2.5">{lead(p)}</div>)}
                </div>
              );
            })}
          </div>
          {loaded && !profiles.length ? <Text role="body" tone="muted" className="p-4">No providers reported yet. Scan when this bridge is connected and unlocked.</Text> : null}
        </Panel>
      </> : null}
      {editing ? <div className="min-w-0 space-y-5" data-debug-id="profile-editor">
        <Button variant="ghost" size="sm" data-debug-id="profile-back-to-list" disabled={busy} onClick={closeEditor}>
          <Icon name="chevron-left" size="sm" /> Providers
        </Button>
        {lockedNote}
        {draft ? <>
          {step !== null ? (
            <div className="space-y-4">
              <Text as="h2" role="heading">Add a provider</Text>
              <nav aria-label="Add provider progress" data-debug-id="profile-wizard-step">
                <ol className="flex items-center gap-3 text-sm">
                  {['Provider', 'Details'].map((name, index) => (
                    <li key={name} aria-current={index === step ? 'step' : undefined} className={'flex items-center gap-2 ' + (index === step ? 'text-primary' : 'text-muted')}>
                      <span aria-hidden="true" className={'flex h-6 w-6 items-center justify-center rounded-full border text-xs font-medium ' +
                        (index < step ? 'border-success text-success' : index === step ? 'border-accent text-accent' : 'border-subtle')}>{index < step ? <Icon name="check" size="sm" /> : index + 1}</span>
                      {name}
                    </li>
                  ))}
                </ol>
              </nav>
            </div>
          ) : (
            <div className="flex flex-wrap items-start gap-3">
              <ProviderIcon provider={draft.provider} size={28} className="mt-1" />
              <div className="min-w-0 flex-1">
                <Text as="h2" role="heading" className="truncate">{savedLabel || label || draft.profile_id}</Text>
                <Text role="code-sm" tone="muted">{draft.profile_id} · {providerName(draft.provider)}</Text>
              </div>
              <div className="flex flex-col items-end gap-1" data-debug-id="profile-enablement">
                <label className="flex items-center gap-2 text-sm text-primary">
                  {draft.enabled ? 'Enabled' : 'Disabled'}
                  <Toggle data-debug-id="profile-enabled" aria-label="Enabled" checked={draft.enabled}
                    disabled={busy || !editable} onChange={(value) => setDraft({ ...draft, enabled: value })} />
                </label>
                {savedDraft?.enabled !== draft.enabled ? <Text role="caption" tone="muted">Unsaved</Text> : null}
                {enabled?.fix === 'enable_on_bridge' ? <>
                  <Text role="caption" tone="warning" data-debug-id="profile-enabled-reason">{enabled.reason}</Text>
                  {savedDraft?.enabled === draft.enabled ? (
                    <Button size="sm" variant="secondary" data-debug-id="profile-enable-on-bridge" disabled={busy || !editable}
                      onClick={() => void enableOnBridge()}>{enabled.fixLabel}</Button>
                  ) : null}
                </> : null}
              </div>
            </div>
          )}
          {errorNote}
          {step === 0 ? (
            <div role="radiogroup" aria-label="Provider" className="grid grid-cols-1 gap-2 sm:grid-cols-2">
              {drivers.map((d) => (
                <button key={d} type="button" role="radio" aria-checked={draft.provider === d} data-debug-id={'profile-driver-' + d}
                  onClick={() => { setDraft(newProfile(d, profiles.map((p) => p.profile_id))); setLabel(''); }}
                  className={'flex items-center gap-3 rounded-xl border px-4 py-3 text-left transition-colors focus-visible:outline-none focus-visible:shadow-focus ' +
                    (draft.provider === d ? 'border-accent bg-surface-raised' : 'border-subtle bg-surface hover:bg-surface-raised')}>
                  <ProviderIcon provider={d} size={20} />
                  <Text as="span" role="title">{providerName(d)}</Text>
                </button>
              ))}
            </div>
          ) : null}
          {step === null ? (
            <Panel padding="none" className="overflow-hidden" data-debug-id="profile-status">
              <div className="flex flex-wrap items-start gap-3 px-4 py-3">
                <span aria-hidden="true" className={'mt-1.5 h-2.5 w-2.5 shrink-0 rounded-full ' + statusTone} />
                <div className="min-w-0 flex-1">
                  <Text role="title">{statusWord}</Text>
                  <Text role="body-sm" tone="muted">{currentStatus?.version_text || 'No version reported'}</Text>
                  <ProviderBinaryPath provider={draft.profile_id} status={currentStatus} overridePath={draft.config.binary_path || ''} />
                </div>
                <Button size="sm" variant="ghost" data-debug-id="profile-discover" disabled={busy || !draft.enabled} onClick={() => void checkAgain()}>Check again</Button>
              </div>
              <div className="flex flex-wrap items-center gap-2 border-t border-subtle px-4 py-3">
                <select
                  aria-label="Model to test"
                  className="min-h-9 rounded-md border border-subtle bg-surface px-2 text-sm text-primary disabled:opacity-50"
                  data-debug-id="profile-test-model"
                  disabled={busy || !testModels.length}
                  value={testModel?.model_id || ''}
                  onChange={(e) => setTestModelId(e.target.value)}
                >
                  {!testModels.length ? <option value="">No models yet: check again</option> : null}
                  {testModels.map((m) => <option key={m.model_id} value={m.model_id}>{m.label || m.model_id}</option>)}
                </select>
                <Button
                  size="sm"
                  variant="secondary"
                  data-debug-id="profile-test"
                  disabled={busy || draftChanged || !draft.enabled || !currentStatus?.enabled || currentStatus.state !== 'present' || !testModel}
                  onClick={() => {
                    if (!testModel || draftChanged) return;
                    setTestTarget({
                      provider: draft.provider,
                      profileId: draft.profile_id,
                      providerLabel: label,
                      modelId: testModel.model_id,
                      modelLabel: testModel.label || testModel.model_id,
                      binaryPath: '',
                    });
                  }}
                >
                  Test in terminal
                </Button>
                <Text role="caption" tone="muted">{draftChanged ? 'Save your changes before testing.' : 'Opens a live terminal, where you can also sign in.'}</Text>
              </div>
              <ProviderExtensionInstallAction
                layout="editor"
                bridgeId={bridgeId}
                provider={draft.provider}
                profileId={draft.profile_id}
                extension={currentStatus?.extension || null}
                online={editable}
                disabled={busy}
                onComplete={refresh}
                onRetryDiscovery={() => discover('providers')}
              />
            </Panel>
          ) : null}
          {step !== 0 ? (
            <Panel padding="none" className="overflow-hidden [&>:first-child]:border-t-0" data-debug-id="profile-settings">
              <SettingRow label="Name" htmlFor="profile-label">
                <input id="profile-label" className={fieldClass} data-debug-id="profile-label" value={label} maxLength={256} disabled={busy}
                  placeholder={step !== null ? 'For example: Work account' : undefined} onChange={(e) => setLabel(e.target.value)} />
              </SettingRow>
              {runtimeRow && providerSetup && offersAcpRuntime(runtimeRow.transports) ? (
                <SettingRow label="Runtime">
                  <ProfileRuntimeSelect setup={providerSetup} row={runtimeRow} onChange={runtimeChanged}
                    disabledReason={!editable ? 'Connect and unseal this bridge, and unlock this device, to change its runtime.' : busy ? 'Finish the profile operation first.' : ''} />
                </SettingRow>
              ) : null}
              <ProfileRuntimeEditor
                key={draft.profile_id}
                profile={draft}
                configDir={draftConfigDir}
                profileFields={draftProfileFields}
                onChange={setDraft}
                onValidationChange={setRuntimeError}
                disabled={busy}
                advancedExtra={<>
                  <SettingRow label="Profile ID" htmlFor="profile-id" help="Visible to the Hub; the name is encrypted.">
                    <input id="profile-id" className={runtimeFieldClass} data-debug-id="profile-id" value={draft.profile_id}
                      disabled={step === null || busy} onChange={(e) => setDraft({ ...draft, profile_id: e.target.value })} />
                  </SettingRow>
                  <SettingRow label="Colour" htmlFor="profile-accent">
                    <input id="profile-accent" type="color" data-debug-id="profile-accent" disabled={busy}
                      className="h-9 w-14 cursor-pointer rounded-md border border-subtle bg-surface p-1 focus-visible:outline-none focus-visible:shadow-focus disabled:opacity-50"
                      value={draft.accent || defaultAccent} onChange={(e) => setDraft({ ...draft, accent: e.target.value })} />
                  </SettingRow>
                  {step === null ? (
                    <SettingRow label="Context windows">
                      <div data-debug-id="profile-context-windows"><BridgeContextWindows bridgeId={bridgeId} online={isBridgeConnected(bridge)} provider={draft.provider} /></div>
                    </SettingRow>
                  ) : null}
                </>}
              />
            </Panel>
          ) : null}
          {confirmDelete ? (
            <Alert tone="danger" title={draft.profile_id === draft.provider ? 'Reset this provider to its defaults?' : 'Delete this profile?'}>
              {draft.profile_id === draft.provider
                ? 'Clears runtime, environment and name overrides. Enablement is kept.'
                : 'Deletes the profile and its stored secrets. Its folders on the bridge are kept.'}
              <div className="mt-3 flex flex-wrap gap-2">
                <Button size="sm" variant="danger" data-debug-id="profile-delete-confirm" disabled={busy} onClick={() => void removeOrReset()}>
                  {draft.profile_id === draft.provider ? 'Reset' : 'Delete'}
                </Button>
                <Button size="sm" variant="ghost" data-debug-id="profile-delete-cancel" disabled={busy} onClick={() => setConfirmDelete(false)}>Keep profile</Button>
              </div>
            </Alert>
          ) : null}
          <div className="flex flex-wrap items-center gap-2">
            {step === null ? (
              <Button variant="ghost" size="sm" className="text-danger" data-debug-id="profile-delete-reset" disabled={busy} onClick={() => setConfirmDelete(true)}>
                {draft.profile_id === draft.provider ? 'Reset to defaults' : 'Delete profile'}
              </Button>
            ) : step > 0 ? (
              <Button variant="ghost" data-debug-id="profile-back" disabled={busy} onClick={() => setStep(step - 1)}>Back</Button>
            ) : null}
            <span className="flex-1" />
            <Button variant="ghost" data-debug-id="profile-cancel" disabled={busy} onClick={closeEditor}>Cancel</Button>
            {step === 0 ? (
              <Button variant="primary" data-debug-id="profile-next" disabled={busy} onClick={() => setStep(1)}>Next</Button>
            ) : (
              <Button variant="primary" data-debug-id="profile-save" disabled={busy || !editable || (step === null && !draftChanged)} onClick={() => void save()}>
                {busy ? 'Saving…' : step !== null ? 'Add provider' : 'Save'}
              </Button>
            )}
          </div>
        </> : (
          <p className="text-sm text-muted">{busy ? 'Loading profile…' : 'Choose a profile to edit it.'}</p>
        )}
      </div> : null}
      {testTarget ? (
        <ProviderTestRunModal
          target={testTarget}
          setup={{ bridge: { bridge_id: bridgeId }, providers: statuses } as any}
          onClose={() => setTestTarget(null)}
        />
      ) : null}
    </div>
  );
}
