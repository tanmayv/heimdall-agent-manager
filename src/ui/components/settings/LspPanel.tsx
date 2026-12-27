import { useState } from 'react';
import { useListBridgesQuery } from '../../api/endpoints/bridgeSupport';
import {
  useListLspServerConfigsQuery,
  useUpsertLspServerConfigMutation,
  useDeleteLspServerConfigMutation,
  type LspServerConfig,
} from '../../api/endpoints/settings';
import { apiErrorText } from '../../api/cookieFetch';
import { Alert, Badge, Button, EmptyState, FormField, Icon, Input, Panel, Select, Spinner, Text } from '@ui';

// REQ-LSP-CFG-2: Settings > LSP panel. Only rendered when the 'lsp' experiment flag is
// enabled — AppShell gates BOTH the nav entry (SettingsSubNav) and the /settings/lsp
// route itself, so a direct visit with the flag off gets not-found rather than this
// panel. Shows per-bridge LSP server configs with language defaults and directory
// overrides. Note that a config is keyed by (bridge_id, language, dir_prefix): the
// upsert replaces by that key, which is why both language and dir_prefix are locked
// while editing a row.

type FormState = {
  language: string;
  cmd: string;
  args: string;
  fileExtensions: string;
  // Hidden pass-through (REQ-LSP-CFG-4). root_markers is stored but nothing reads it
  // yet, so the field is not shown. It stays in form state because upsert replaces the
  // row wholesale, so dropping it here would wipe a stored value on any unrelated edit.
  // Surface it again when bridge-side root detection lands (after REQ-LSP-E2E-1).
  rootMarkers: string;
  dirPrefix: string;
  dirPattern: string;
};

const EMPTY_FORM: FormState = {
  language: '',
  cmd: '',
  args: '',
  fileExtensions: '',
  rootMarkers: '',
  dirPrefix: '',
  dirPattern: '',
};

// Strips trailing slashes and returns the normalized prefix (mirrors API normalization
// so the user sees the stored value before the round-trip).
function normalizePrefix(s: string): string {
  return s.replace(/\/+$/, '');
}

export default function LspPanel() {
  const bridgesQuery = useListBridgesQuery(undefined);
  const bridges: any[] = (bridgesQuery.data?.bridges || []).filter(
    (b: any) => String(b?.status || b?.runtime_status || '').toLowerCase() !== 'revoked' && !b?.revoked_at,
  );

  const [selectedBridgeId, setSelectedBridgeId] = useState('');
  const bridgeId = selectedBridgeId || (bridges[0] ? String(bridges[0]?.bridge_id || bridges[0]?.id || '') : '');

  const configsQuery = useListLspServerConfigsQuery(
    { bridgeId },
    { skip: !bridgeId },
  );
  const configs: LspServerConfig[] = configsQuery.data?.configs || [];

  const [upsert] = useUpsertLspServerConfigMutation();
  const [deleteConfig] = useDeleteLspServerConfigMutation();

  const [formOpen, setFormOpen] = useState(false);
  // editing stores the original (language, dirPrefix) key of the row being edited,
  // since upsert replaces by key (there is no PATCH).
  const [editing, setEditing] = useState<{ language: string; dirPrefix: string } | null>(null);
  const [form, setForm] = useState<FormState>(EMPTY_FORM);
  const [formBusy, setFormBusy] = useState(false);
  const [formError, setFormError] = useState('');
  const [deleteConfirmId, setDeleteConfirmId] = useState('');
  const [actionError, setActionError] = useState('');

  function openAdd() {
    setEditing(null);
    setForm(EMPTY_FORM);
    setFormError('');
    setFormOpen(true);
  }

  function openEdit(cfg: LspServerConfig) {
    setEditing({ language: cfg.language, dirPrefix: cfg.dir_prefix });
    setForm({
      language: cfg.language,
      cmd: cfg.cmd,
      args: cfg.args,
      fileExtensions: cfg.file_extensions,
      rootMarkers: cfg.root_markers,
      dirPrefix: cfg.dir_prefix,
      dirPattern: cfg.dir_pattern || cfg.dirPattern || '',
    });
    setFormError('');
    setFormOpen(true);
  }

  function closeForm() {
    setFormOpen(false);
    setEditing(null);
    setForm(EMPTY_FORM);
    setFormError('');
  }

  function setField<K extends keyof FormState>(key: K, value: string) {
    setForm((f) => ({ ...f, [key]: value }));
  }

  async function handleSubmit() {
    if (!form.language.trim() || !form.cmd.trim()) {
      setFormError('Language and command are required.');
      return;
    }
    const normalizedPrefix = normalizePrefix(form.dirPrefix.trim());
    setFormBusy(true);
    setFormError('');
    try {
      await upsert({
        bridgeId,
        language: form.language.trim(),
        cmd: form.cmd.trim(),
        args: form.args.trim(),
        fileExtensions: form.fileExtensions.trim(),
        rootMarkers: form.rootMarkers.trim(),
        dirPrefix: normalizedPrefix,
        dirPattern: form.dirPattern.trim(),
      }).unwrap();
      closeForm();
    } catch (err: any) {
      setFormError(apiErrorText(err, 'Save failed. Please try again.'));
    } finally {
      setFormBusy(false);
    }
  }

  async function handleDelete(cfg: LspServerConfig) {
    setActionError('');
    try {
      await deleteConfig({ bridgeId, configId: cfg.config_id }).unwrap();
      setDeleteConfirmId('');
    } catch (err: any) {
      setActionError(apiErrorText(err, 'Delete failed.'));
    }
  }

  // Group configs by language, then split into defaults (dir_prefix="" && dir_pattern="") and overrides.
  const byLanguage = new Map<string, { defaults: LspServerConfig[]; overrides: LspServerConfig[] }>();
  for (const cfg of configs) {
    if (!byLanguage.has(cfg.language)) byLanguage.set(cfg.language, { defaults: [], overrides: [] });
    const group = byLanguage.get(cfg.language)!;
    const hasPrefix = Boolean(cfg.dir_prefix && cfg.dir_prefix.trim());
    const hasPattern = Boolean((cfg.dir_pattern || cfg.dirPattern) && (cfg.dir_pattern || cfg.dirPattern)!.trim());
    if (!hasPrefix && !hasPattern) group.defaults.push(cfg);
    else group.overrides.push(cfg);
  }
  // Sort overrides by prefix length descending (longest first), then pattern overrides.
  for (const group of byLanguage.values()) {
    group.overrides.sort((a, b) => {
      const aPrefix = (a.dir_prefix || '').trim().length;
      const bPrefix = (b.dir_prefix || '').trim().length;
      if (aPrefix > 0 && bPrefix > 0) return bPrefix - aPrefix;
      if (aPrefix > 0 && bPrefix === 0) return -1;
      if (aPrefix === 0 && bPrefix > 0) return 1;
      const aPat = (a.dir_pattern || a.dirPattern || '').trim().length;
      const bPat = (b.dir_pattern || b.dirPattern || '').trim().length;
      return bPat - aPat;
    });
  }
  const languages = Array.from(byLanguage.keys()).sort();

  const addForm = (
    <Panel data-debug-id="settings-lsp-form" className="space-y-3">
      <div>
        <Text as="h3" role="title">{editing ? 'Edit config' : 'Add config'}</Text>
        {editing && (
          <Text as="p" role="body-sm" tone="muted" className="mt-1">
            Language and directory identify this config, so they can't be changed. To use another directory, delete this config and add a new one.
          </Text>
        )}
      </div>
      <div className="grid gap-3 sm:grid-cols-2">
        <FormField
          label="Language"
          required
          hint="Comma-separated language IDs, such as go, cpp or typescript. Use * for all languages."
          className="sm:col-span-2"
        >
          <Input
            data-debug-id="settings-lsp-form-language"
            value={form.language}
            onChange={(v) => setField('language', v)}
            placeholder="go, cpp, java"
            width="full"
            disabled={Boolean(editing)}
          />
        </FormField>
        <FormField label="Command" required className="sm:col-span-2">
          <Input
            data-debug-id="settings-lsp-form-cmd"
            value={form.cmd}
            onChange={(v) => setField('cmd', v)}
            placeholder="gopls"
            width="full"
          />
        </FormField>
        <FormField label="Arguments">
          <Input
            data-debug-id="settings-lsp-form-args"
            value={form.args}
            onChange={(v) => setField('args', v)}
            placeholder="-rpc.trace"
            width="full"
          />
        </FormField>
        <FormField
          label="File extensions"
          hint="Comma-separated, such as .go, .cc or .java."
        >
          <Input
            data-debug-id="settings-lsp-form-extensions"
            value={form.fileExtensions}
            onChange={(v) => setField('fileExtensions', v)}
            placeholder=".go, .cc, .java, .proto"
            width="full"
          />
        </FormField>
        <FormField
          label="Directory override"
          hint={
            editing
              ? undefined
              : form.dirPrefix.trim()
                ? (normalizePrefix(form.dirPrefix.trim()) ? `Saved as ${normalizePrefix(form.dirPrefix.trim())}` : 'Saved as the language default.')
                : 'Leave empty to use this config for the whole language.'
          }
        >
          <Input
            data-debug-id="settings-lsp-form-dir-prefix"
            value={form.dirPrefix}
            onChange={(v) => setField('dirPrefix', v)}
            placeholder="/home/user/project"
            width="full"
            disabled={Boolean(editing)}
          />
        </FormField>
        <FormField
          label="Directory pattern"
          hint="A glob for file paths: * matches within one folder, ** across folders."
        >
          <Input
            data-debug-id="settings-lsp-form-dir-pattern"
            value={form.dirPattern}
            onChange={(v) => setField('dirPattern', v)}
            placeholder="/google/src/cloud/*/*/google3/**"
            width="full"
          />
        </FormField>
      </div>
      {formError ? (
        <Alert tone="danger" data-debug-id="settings-lsp-form-error">{formError}</Alert>
      ) : null}
      <div className="flex justify-end gap-2">
        <Button variant="secondary" size="sm" data-debug-id="settings-lsp-form-cancel" onClick={closeForm}>
          Cancel
        </Button>
        <Button
          variant="primary"
          size="sm"
          data-debug-id="settings-lsp-form-submit"
          onClick={() => void handleSubmit()}
          loading={formBusy}
        >
          {editing ? 'Save changes' : 'Add config'}
        </Button>
      </div>
    </Panel>
  );

  // A settings page under the modal header (which owns the title and description):
  // a toolbar row, then the content. No PageShell, so the title is not printed twice.
  return (
    <div data-debug-id="settings-lsp-panel" className="min-w-0 space-y-4">
      {bridges.length > 0 ? (
        <div className="flex flex-wrap items-end justify-between gap-3">
          {bridges.length > 1 ? (
            <FormField label="Bridge" className="min-w-0 flex-1 sm:max-w-xs">
              <Select
                data-debug-id="settings-lsp-bridge-picker"
                aria-label="Bridge"
                width="full"
                value={bridgeId}
                onChange={setSelectedBridgeId}
                options={bridges.map((b: any) => {
                  const id = String(b?.bridge_id || b?.id || '');
                  return { value: id, text: String(b?.label || b?.machine_hostname || b?.hostname || id) };
                })}
              />
            </FormField>
          ) : (
            <Text as="p" role="body-sm" tone="muted" className="min-w-0">
              Bridge: <Text as="span" role="body-sm">{String(bridges[0]?.label || bridges[0]?.machine_hostname || bridges[0]?.hostname || bridgeId)}</Text>
            </Text>
          )}
          {/* Hidden while the form is open: its own submit is the one primary action. */}
          {!formOpen ? (
            <Button
              variant="primary"
              data-debug-id="settings-lsp-add-btn"
              onClick={openAdd}
              leading={<Icon name="plus" size={16} />}
            >
              Add config
            </Button>
          ) : null}
        </div>
      ) : null}

      {bridgesQuery.isFetching && bridges.length === 0 ? (
        <div className="flex items-center gap-2"><Spinner size="sm" /><Text tone="muted">Loading bridges…</Text></div>
      ) : bridgesQuery.isError && bridges.length === 0 ? (
        <Alert tone="danger" title="Could not load your bridges" data-debug-id="settings-lsp-bridges-error">{apiErrorText(bridgesQuery.error, 'Check your connection and try again.')}</Alert>
      ) : bridges.length === 0 ? (
        <EmptyState
          data-debug-id="settings-lsp-no-bridges"
          description="No bridges connected. Add a bridge in Settings › Bridges first."
        />
      ) : (
        <>
          {formOpen ? addForm : null}
          {actionError ? (
            <Alert tone="danger" data-debug-id="settings-lsp-action-error">{actionError}</Alert>
          ) : null}

          <Text as="p" role="body-sm" tone="muted" data-debug-id="settings-lsp-resolution-note">
            When a file opens, the longest matching directory override wins, then a matching directory pattern, then the language default. Each language lists its configs in that order.
          </Text>

          {configsQuery.isFetching && configs.length === 0 ? (
            <div className="flex items-center gap-2"><Spinner size="sm" /><Text tone="muted">Loading configs…</Text></div>
          ) : configsQuery.isError ? (
            <Alert tone="danger" title="Could not load configs" data-debug-id="settings-lsp-load-error">{apiErrorText(configsQuery.error, 'Check your connection and try again.')}</Alert>
          ) : configs.length === 0 && !configsQuery.isFetching ? (
            <EmptyState
              data-debug-id="settings-lsp-empty"
              description="No language servers on this bridge yet."
            />
          ) : (
            <div className="space-y-6">
              {languages.map((lang) => {
                const { defaults, overrides } = byLanguage.get(lang)!;
                // Resolution order: overrides are tried longest-prefix-first, then pattern
                // overrides, and the language default is the fallback, so it renders last.
                const all = [...overrides, ...defaults];
                return (
                  <div key={lang} data-debug-id={`settings-lsp-lang-${lang}`} className="space-y-2">
                    {lang.includes(',') ? (
                      <div className="flex flex-wrap items-center gap-1.5">
                        {lang.split(',').map((l) => l.trim()).filter(Boolean).map((l) => (
                          <Badge key={l} data-debug-id={`settings-lsp-lang-tag-${l}`}>{l}</Badge>
                        ))}
                      </div>
                    ) : (
                      <Text as="h3" role="overline" tone="faint">{lang}</Text>
                    )}
                    {all.map((cfg) => {
                      const isOverride = cfg.dir_prefix !== '';
                      const pattern = cfg.dir_pattern || cfg.dirPattern || '';
                      const isDeleting = deleteConfirmId === cfg.config_id;
                      return (
                        <Panel key={cfg.config_id} padding="sm" data-debug-id={`settings-lsp-config-${cfg.config_id}`}>
                          <div className="flex flex-wrap items-start justify-between gap-2">
                            <div className="min-w-0 flex-1">
                              <div className="flex flex-wrap items-center gap-2">
                                <Text as="span" role="code" className="break-all">{cfg.cmd}</Text>
                                {isOverride ? (
                                  <Badge tone="info" data-debug-id={`settings-lsp-config-override-badge-${cfg.config_id}`}>Override</Badge>
                                ) : pattern ? (
                                  <Badge tone="info" data-debug-id={`settings-lsp-config-pattern-badge-${cfg.config_id}`}>Pattern</Badge>
                                ) : (
                                  <Badge data-debug-id={`settings-lsp-config-default-badge-${cfg.config_id}`}>Language default</Badge>
                                )}
                              </div>
                              <dl className="mt-1 grid grid-cols-[auto_minmax(0,1fr)] gap-x-2 gap-y-0.5">
                                {cfg.args ? <ConfigDetail label="Arguments" value={cfg.args} /> : null}
                                {cfg.file_extensions ? <ConfigDetail label="Extensions" value={cfg.file_extensions} /> : null}
                                {isOverride ? <ConfigDetail label="Directory" value={cfg.dir_prefix} /> : null}
                                {pattern ? <ConfigDetail label="Pattern" value={pattern} /> : null}
                              </dl>
                            </div>
                            <div className="flex shrink-0 items-center gap-1">
                                  {isDeleting ? (
                                    <>
                                      <Button
                                        variant="danger"
                                        size="sm"
                                        data-debug-id={`settings-lsp-config-delete-confirm-${cfg.config_id}`}
                                        onClick={() => void handleDelete(cfg)}
                                      >
                                        Confirm delete
                                      </Button>
                                      <Button
                                        variant="secondary"
                                        size="sm"
                                        data-debug-id={`settings-lsp-config-delete-cancel-${cfg.config_id}`}
                                        onClick={() => setDeleteConfirmId('')}
                                      >
                                        Cancel
                                      </Button>
                                    </>
                                  ) : (
                                    <>
                                      <Button
                                        variant="secondary"
                                        size="sm"
                                        data-debug-id={`settings-lsp-config-edit-${cfg.config_id}`}
                                        onClick={() => openEdit(cfg)}
                                      >
                                        Edit
                                      </Button>
                                      <Button
                                        variant="danger"
                                        size="sm"
                                        data-debug-id={`settings-lsp-config-delete-${cfg.config_id}`}
                                        onClick={() => { setDeleteConfirmId(cfg.config_id); setActionError(''); }}
                                      >
                                        Delete
                                      </Button>
                                    </>
                                  )}
                            </div>
                          </div>
                        </Panel>
                      );
                    })}
                  </div>
                );
              })}
            </div>
          )}
        </>
      )}
    </div>
  );
}

function ConfigDetail({ label, value }: { label: string; value: string }) {
  return <>
    <dt><Text as="span" role="caption" tone="muted">{label}</Text></dt>
    <dd className="min-w-0"><Text as="code" role="code-sm" className="break-all">{value}</Text></dd>
  </>;
}
