/**
 * SkillFormPage — `/skills/new` (optionally `?import=1`) and `/skills/:slug/edit`
 * (docs/plans/skills-catalog-and-usage.md §6.4).
 * ------------------------------------------------------------------
 * One page creates, imports and edits. The name (slug) is the only plaintext the Hub
 * sees; title, description, body and extra files are sealed in this browser on save,
 * so saving needs an unlocked vault. Import parses a SKILL.md, a folder or a .zip
 * locally (`skillImport.ts`) and only fills the form.
 */
import React from 'react';
import {
  Alert,
  Button,
  FormField,
  Icon,
  IconButton,
  Input,
  PageShell,
  Tabs,
  Text,
  Textarea,
} from '@ui';
import { useSelector } from 'react-redux';
import Markdown from '../Markdown';
import { ApiError, apiErrorText } from '../../api/cookieFetch';
import { useCreateSkillMutation, useGetSkillQuery, useListSkillsQuery, useUpdateSkillMutation } from '../../api/endpoints/skills';
import type { SkillFile } from '../../api/skillCatalog';
import { selectActiveVaultKey, selectIsVaultUnlocked } from '../../store/vaultSlice';
import { getRouteSearch } from '../../utils/appLocation';
import { isVaultArmored } from '../../utils/vaultContent';
import { SKILL_VAULT_LOCKED_MESSAGE, decryptSkillRecord, parseSkillFiles } from '../../utils/vaultSkills';
import { SkillImportError, importSkillFromFiles, importSkillMarkdown, type ImportedSkill } from './skillImport';
import {
  isSkillReadOnly,
  navigateTo,
  skillDetailHref,
  skillLimitErrors,
  skillListHref,
  validateSkillFilePath,
  validateSkillSlug,
} from './skillModel';

interface FormState {
  slug: string;
  title: string;
  description: string;
  body: string;
  files: SkillFile[];
}

const EMPTY_FORM: FormState = { slug: '', title: '', description: '', body: '', files: [] };

type FieldErrors = Partial<Record<'slug' | 'body' | 'files' | 'form', string>>;

/** Map a Hub refusal to the field it is about. Codes are domain/skill.odin's. */
export function skillServerError(err: unknown): FieldErrors {
  const code = (err as ApiError | { code?: string })?.code || '';
  const message = apiErrorText(err, "That didn't save.");
  switch (code) {
    case 'slug_invalid':
    case 'slug_taken':
      return { slug: message };
    case 'revision_conflict':
      return { form: 'This skill changed since you opened it. Reload the page to edit the latest revision.' };
    case 'skill_not_sealed':
      return { form: 'The Hub refused unsealed text. Unlock the vault and save again.' };
    case 'skill_too_large':
      return { body: message };
    default:
      return { form: message };
  }
}

export default function SkillFormPage({ slug: editSlug }: { slug?: string }) {
  const editing = Boolean(editSlug);
  const importRequested = React.useMemo(() => new URLSearchParams(getRouteSearch().replace(/^\?/, '')).get('import') === '1', []);
  const unlocked = useSelector(selectIsVaultUnlocked);
  const activeKey = useSelector(selectActiveVaultKey);

  const listQuery = useListSkillsQuery(undefined, { skip: editing });
  const skillQuery = useGetSkillQuery({ slug: editSlug || '' }, { skip: !editing });
  const record = skillQuery.data;

  const [form, setForm] = React.useState<FormState>(EMPTY_FORM);
  const [seeded, setSeeded] = React.useState(!editing);
  const [sealedOnLoad, setSealedOnLoad] = React.useState(false);
  const [errors, setErrors] = React.useState<FieldErrors>({});
  const [importOpen, setImportOpen] = React.useState(importRequested && !editing);
  const [imported, setImported] = React.useState(false);
  const [importWarnings, setImportWarnings] = React.useState<string[]>([]);
  const [importError, setImportError] = React.useState('');
  const [pasted, setPasted] = React.useState('');
  const [bodyView, setBodyView] = React.useState<'write' | 'preview'>('write');
  const [saving, setSaving] = React.useState<'install' | 'plain' | ''>('');
  const [createSkill] = useCreateSkillMutation();
  const [updateSkill] = useUpdateSkillMutation();
  const fileInput = React.useRef<HTMLInputElement | null>(null);
  const folderInput = React.useRef<HTMLInputElement | null>(null);

  // Seed an edit once, decrypting with the unlocked vault. While locked, nothing is
  // seeded: putting ciphertext in the fields would save it back as "plaintext".
  React.useEffect(() => {
    if (!editing || !record || seeded) return;
    let active = true;
    void (async () => {
      const plain = activeKey ? await decryptSkillRecord(record, activeKey) : record;
      const files = parseSkillFiles(plain.files);
      const stillSealed = [plain.title, plain.description, plain.body].some((value) => isVaultArmored(value)) || files === null;
      if (!active) return;
      if (stillSealed) {
        setSealedOnLoad(true);
        return;
      }
      setSealedOnLoad(false);
      setForm({ slug: record.slug, title: plain.title, description: plain.description, body: plain.body, files: files || [] });
      setSeeded(true);
    })();
    return () => {
      active = false;
    };
  }, [editing, record, seeded, activeKey]);

  const takenSlugs = React.useMemo(() => new Set((listQuery.data || []).filter((row) => row.source !== 'builtin').map((row) => row.slug)), [listQuery.data]);
  const builtinSlugs = React.useMemo(() => new Set((listQuery.data || []).filter((row) => row.source === 'builtin').map((row) => row.slug)), [listQuery.data]);
  const slugError = editing ? '' : (form.slug ? validateSkillSlug(form.slug, takenSlugs, builtinSlugs) : '');
  const limitErrors = skillLimitErrors(form.body, form.files);
  const fileErrors = form.files.map((file, index) => {
    const pathError = validateSkillFilePath(file.path);
    if (pathError) return pathError;
    return form.files.findIndex((other) => other.path === file.path) !== index ? 'Another file already uses this path.' : '';
  });

  function update<K extends keyof FormState>(key: K, value: FormState[K]) {
    setForm((prev) => ({ ...prev, [key]: value }));
  }

  function applyImport(skill: ImportedSkill) {
    setForm((prev) => ({
      slug: editing ? prev.slug : skill.slug || prev.slug,
      title: skill.title || prev.title,
      description: skill.description || prev.description,
      body: skill.body,
      files: skill.files.length ? skill.files : prev.files,
    }));
    setImportWarnings(skill.warnings);
    setImportError('');
    setImported(true);
    setImportOpen(false);
  }

  async function importFiles(list: FileList | null) {
    if (!list || list.length === 0) return;
    try {
      applyImport(await importSkillFromFiles(list));
    } catch (err) {
      setImportError(err instanceof SkillImportError ? err.message : "Couldn't read that import.");
    }
  }

  function validate(): boolean {
    const next: FieldErrors = {};
    if (!editing) {
      const message = validateSkillSlug(form.slug, takenSlugs, builtinSlugs);
      if (message) next.slug = message;
    }
    if (!form.body.trim()) next.body = 'The body is required. It is the SKILL.md your agents read.';
    if (limitErrors.length) next.body = limitErrors.join(' ');
    if (fileErrors.some(Boolean)) next.files = 'Fix the extra file paths marked below.';
    setErrors(next);
    return Object.keys(next).length === 0;
  }

  async function save(mode: 'install' | 'plain') {
    if (!unlocked || !activeKey) {
      setErrors({ form: SKILL_VAULT_LOCKED_MESSAGE });
      return;
    }
    if (!validate()) return;
    setSaving(mode);
    try {
      if (editing && record) {
        await updateSkill({
          slug: record.slug,
          expectedRevision: record.current_revision,
          title: form.title,
          description: form.description,
          body: form.body,
          files: form.files,
        }).unwrap();
        navigateTo(skillDetailHref(record.slug));
        return;
      }
      const created = await createSkill({
        slug: form.slug,
        source: imported ? 'imported' : 'user',
        title: form.title,
        description: form.description,
        body: form.body,
        files: form.files,
        ...(mode === 'install' ? { install: { slug: form.slug, scope_kind: 'global', scope_id: '', enabled: true, pinned_revision: 0 } } : {}),
      }).unwrap();
      navigateTo(skillDetailHref(created.slug || form.slug, mode === 'install' ? 'installs' : undefined));
    } catch (err) {
      setErrors(skillServerError(err));
    } finally {
      setSaving('');
    }
  }

  const heading = editing ? 'Edit skill' : 'New skill';
  const crumbs = editing
    ? [{ label: 'Skills', href: skillListHref() }, { label: editSlug || '', href: skillDetailHref(editSlug || '') }, { label: heading }]
    : [{ label: 'Skills', href: skillListHref() }, { label: heading }];

  if (editing && skillQuery.isLoading) {
    return <PageShell rhythm="banded" title={heading} breadcrumbs={crumbs} loading />;
  }
  if (editing && (skillQuery.isError || !record)) {
    return (
      <PageShell rhythm="banded" title={heading} breadcrumbs={crumbs}>
        <Alert tone="danger" title="Couldn't load this skill" data-debug-id="skill-form-load-error">{apiErrorText(skillQuery.error)}</Alert>
      </PageShell>
    );
  }
  if (editing && record && isSkillReadOnly(record)) {
    return (
      <PageShell rhythm="banded" title={heading} breadcrumbs={crumbs}>
        <Alert tone="info" title="This skill can't be edited here" data-debug-id="skill-form-read-only">
          {record.source === 'builtin' ? 'Built-in skills ship with Heimdall.' : 'Memory skills are edited on the Memory page.'}
        </Alert>
      </PageShell>
    );
  }
  const lockedEdit = editing && !seeded;

  return (
    <PageShell rhythm="banded" width="content" title={heading} breadcrumbs={crumbs}>
      <div data-debug-id="skill-form-page" className="flex w-full max-w-3xl min-w-0 flex-col gap-4">
        {!unlocked ? (
          <Alert tone="warning" title="The vault is locked" data-debug-id="skill-form-vault-locked">
            {lockedEdit
              ? 'This skill is sealed. Unlock the vault on this device to edit it.'
              : SKILL_VAULT_LOCKED_MESSAGE}
          </Alert>
        ) : null}
        {lockedEdit && unlocked && sealedOnLoad ? (
          <Alert tone="danger" title="This skill can't be decrypted on this device" data-debug-id="skill-form-undecryptable">
            Its text is sealed with a key this device does not hold.
          </Alert>
        ) : null}
        {errors.form ? <Alert tone="danger" title="That didn't save" data-debug-id="skill-form-error">{errors.form}</Alert> : null}

        {lockedEdit ? null : (
          <>
            {!editing ? (
              <section className="flex flex-col gap-3 rounded-[var(--radius-lg)] border border-subtle bg-surface p-4" data-debug-id="skill-import-panel">
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <Text as="div" role="title">Import</Text>
                  <Button size="sm" variant="ghost" data-debug-id="skill-import-toggle" aria-expanded={importOpen} onClick={() => setImportOpen((open) => !open)}>
                    {importOpen ? 'Hide' : 'Paste or upload a SKILL.md'}
                  </Button>
                </div>
                {importOpen ? (
                  <div className="flex flex-col gap-3">
                    <Text role="body-sm" tone="muted">
                      Paste a SKILL.md, or upload a SKILL.md, a skill folder or a .zip. It is read in this browser; frontmatter name and description fill the fields below.
                    </Text>
                    <Textarea
                      value={pasted}
                      onChange={setPasted}
                      rows={6}
                      width="full"
                      className="font-mono"
                      placeholder={'---\nname: my-skill\ndescription: When to use this skill\n---\n\n# Instructions'}
                      data-debug-id="skill-import-paste"
                    />
                    <div className="flex flex-wrap gap-2">
                      <Button size="sm" variant="secondary" disabled={!pasted.trim()} data-debug-id="skill-import-paste-apply" onClick={() => applyImport(importSkillMarkdown(pasted))}>
                        Use pasted text
                      </Button>
                      <Button size="sm" variant="secondary" leading={<Icon name="file" size="sm" />} data-debug-id="skill-import-file-btn" onClick={() => fileInput.current?.click()}>
                        Upload SKILL.md or .zip
                      </Button>
                      <Button size="sm" variant="secondary" leading={<Icon name="folder" size="sm" />} data-debug-id="skill-import-folder-btn" onClick={() => folderInput.current?.click()}>
                        Upload a folder
                      </Button>
                    </div>
                    <input
                      ref={fileInput}
                      type="file"
                      accept=".md,.markdown,.zip,text/markdown,application/zip"
                      className="hidden"
                      data-debug-id="skill-import-file-input"
                      onChange={(event) => { void importFiles(event.target.files); event.target.value = ''; }}
                    />
                    <input
                      ref={(node) => {
                        folderInput.current = node;
                        // React has no typed prop for directory pickers.
                        if (node) node.setAttribute('webkitdirectory', '');
                      }}
                      type="file"
                      multiple
                      className="hidden"
                      data-debug-id="skill-import-folder-input"
                      onChange={(event) => { void importFiles(event.target.files); event.target.value = ''; }}
                    />
                    {importError ? <Alert tone="danger" title="Couldn't import" data-debug-id="skill-import-error">{importError}</Alert> : null}
                  </div>
                ) : null}
                {imported && importWarnings.length ? (
                  <Alert tone="warning" title="Imported with notes" data-debug-id="skill-import-warnings">
                    <ul className="m-0 pl-4">{importWarnings.map((warning) => <li key={warning}>{warning}</li>)}</ul>
                  </Alert>
                ) : null}
              </section>
            ) : null}

            <FormField
              label="Name"
              required={!editing}
              error={errors.slug || slugError}
              hint={editing
                ? 'The name cannot change after a skill is created.'
                : 'Lowercase letters, digits and hyphens. It becomes the skill folder name. The name is visible to the Hub; everything else is sealed.'}
            >
              <Input
                value={form.slug}
                onChange={(next) => update('slug', next.trim().toLowerCase())}
                width="full"
                disabled={editing}
                invalid={Boolean(errors.slug || slugError)}
                className="font-mono"
                placeholder="my-skill"
                data-debug-id="skill-form-slug"
              />
            </FormField>

            <FormField label="Title" hint="Optional. A short human name for this skill.">
              <Input value={form.title} onChange={(next) => update('title', next)} width="full" placeholder="My skill" data-debug-id="skill-form-title" />
            </FormField>

            <FormField label="Description" hint="One line that tells an agent when to use this skill.">
              <Input value={form.description} onChange={(next) => update('description', next)} width="full" data-debug-id="skill-form-description" />
            </FormField>

            <FormField label="Body" required error={errors.body} hint="The SKILL.md body in Markdown, without frontmatter.">
              <div className="flex w-full flex-col gap-2">
                <Tabs value={bodyView} onChange={(next) => setBodyView(next as 'write' | 'preview')} variant="segmented">
                  <Tabs.List label="Body view">
                    <Tabs.Tab value="write" data-debug-id="skill-form-body-write">Write</Tabs.Tab>
                    <Tabs.Tab value="preview" data-debug-id="skill-form-body-preview">Preview</Tabs.Tab>
                  </Tabs.List>
                  <Tabs.Panel value="write" className="pt-2">
                    <Textarea
                      value={form.body}
                      onChange={(next) => update('body', next)}
                      rows={14}
                      width="full"
                      invalid={Boolean(errors.body)}
                      className="font-mono"
                      data-debug-id="skill-form-body"
                    />
                  </Tabs.Panel>
                  <Tabs.Panel value="preview" className="pt-2">
                    <div className="min-h-24 rounded-[var(--radius-md)] border border-subtle bg-surface p-3" data-debug-id="skill-form-body-rendered">
                      {form.body.trim() ? <Markdown source={form.body} /> : <Text role="body-sm" tone="muted">Nothing to preview yet.</Text>}
                    </div>
                  </Tabs.Panel>
                </Tabs>
              </div>
            </FormField>

            <section className="flex flex-col gap-3" data-debug-id="skill-form-files">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <Text as="div" role="title">Extra files</Text>
                <Button
                  size="sm"
                  variant="secondary"
                  leading={<Icon name="plus" size="sm" />}
                  data-debug-id="skill-form-file-add"
                  onClick={() => update('files', [...form.files, { path: '', content: '' }])}
                >
                  Add file
                </Button>
              </div>
              <Text role="body-sm" tone="muted">Optional scripts or references, stored beside SKILL.md. Text only, up to 16 files and 1 MiB in total.</Text>
              {errors.files ? <Alert tone="danger" title="Check the extra files">{errors.files}</Alert> : null}
              {form.files.map((file, index) => (
                <div key={index} className="flex flex-col gap-2 rounded-[var(--radius-md)] border border-subtle bg-surface p-3" data-debug-id={`skill-form-file-${index}`}>
                  <div className="flex items-start gap-2">
                    <div className="min-w-0 flex-1">
                      <FormField label="Path" error={file.path || errors.files ? fileErrors[index] : ''}>
                        <Input
                          value={file.path}
                          onChange={(next) => update('files', form.files.map((f, i) => (i === index ? { ...f, path: next.trim() } : f)))}
                          width="full"
                          className="font-mono"
                          placeholder="scripts/run.sh"
                          data-debug-id={`skill-form-file-path-${index}`}
                        />
                      </FormField>
                    </div>
                    <IconButton
                      icon="trash"
                      label={`Remove ${file.path || 'this file'}`}
                      variant="ghost"
                      size="sm"
                      data-debug-id={`skill-form-file-remove-${index}`}
                      onClick={() => update('files', form.files.filter((_, i) => i !== index))}
                    />
                  </div>
                  <Textarea
                    value={file.content}
                    onChange={(next) => update('files', form.files.map((f, i) => (i === index ? { ...f, content: next } : f)))}
                    rows={6}
                    width="full"
                    className="font-mono"
                    aria-label={`Content of ${file.path || 'this file'}`}
                    data-debug-id={`skill-form-file-content-${index}`}
                  />
                </div>
              ))}
            </section>

            {editing && record ? (
              <Alert tone="info" title={`Saving creates revision ${record.current_revision + 1}`} data-debug-id="skill-form-revision-note">
                Agents that follow the latest revision receive it on their next launch. Installs pinned to a revision keep theirs.
              </Alert>
            ) : null}

            <div className="flex flex-wrap items-center gap-2">
              {editing ? (
                <Button
                  variant="primary"
                  loading={saving === 'plain'}
                  disabled={Boolean(saving) || !unlocked}
                  leading={<Icon name="save" size="sm" />}
                  data-debug-id="skill-form-save"
                  onClick={() => void save('plain')}
                >
                  Save changes
                </Button>
              ) : (
                <>
                  <Button
                    variant="primary"
                    loading={saving === 'install'}
                    disabled={Boolean(saving) || !unlocked}
                    leading={<Icon name="save" size="sm" />}
                    data-debug-id="skill-form-save-install"
                    onClick={() => void save('install')}
                  >
                    Save and install for all agents
                  </Button>
                  <Button
                    variant="secondary"
                    loading={saving === 'plain'}
                    disabled={Boolean(saving) || !unlocked}
                    data-debug-id="skill-form-save-only"
                    onClick={() => void save('plain')}
                  >
                    Save without installing
                  </Button>
                </>
              )}
              <Button
                variant="ghost"
                data-debug-id="skill-form-cancel"
                onClick={() => navigateTo(editing ? skillDetailHref(editSlug || '') : skillListHref())}
              >
                Cancel
              </Button>
            </div>
          </>
        )}
      </div>
    </PageShell>
  );
}
