/**
 * MemoryFormPage — `/memory/new` and `/memory/:id/edit`.
 * ------------------------------------------------------------------
 * One page serves create and edit (REQ-UI-9). Spec: `docs/ui-rebuild/memory.md` §7,
 * as amended by A1.1 — a memory the USER writes is born `active`, so nothing here
 * says "starts as a proposal", and "Save & approve" appears only when editing an
 * existing `pending` proposal an AGENT raised.
 *
 * Content edits leave an untouched audience alone. Legacy targets can only be
 * replaced by a separate, explicitly approved action card.
 */
import React from 'react';
import {
  Alert,
  Button,
  FormField,
  Icon,
  Input,
  Modal,
  ModalBody,
  ModalFooter,
  PageShell,
  Select,
  Text,
  Textarea,
} from '@ui';
import {
  ScopeCatalogNote,
  targetingFromRecord,
  useMemoryScopeCatalog,
  type ScopeCatalogEntry,
} from '@ui';
import { useSelector } from 'react-redux';
import { cardErrorText, useCreateCardMutation } from '../../api/endpoints/cards';
import { getRouteSearch } from '../../utils/appLocation';
import { selectActiveVaultKey } from '../../store/vaultSlice';
import { isVaultArmored, decryptVaultText } from '../../utils/vaultContent';
import {
  memoryErrorText,
  useApproveMemoryMutation,
  useCreateMemoryMutation,
  useGetMemoryQuery,
  useUpdateMemoryMutation,
} from '../../api/endpoints/memory';
import {
  MEMORY_TYPE_OPTIONS,
  TITLE_MAX_LENGTH,
  editCrumbs,
  editGateMessage,
  hasLegacyMemoryScope,
  isEditable,
  mapServerError,
  memoryListHref,
  memoryStatus,
  memoryTitle,
  memoryViewHref,
  navigateTo,
  newCrumbs,
  type MemoryFormField,
} from './memoryModel';

interface FormState {
  title: string;
  type: string;
  description: string;
  body: string;
  evidence: string;
  scope: '' | 'project' | 'global';
  projectId: string;
  templateId: string;
  agentId: string;
}

const EMPTY_FORM: FormState = {
  title: '',
  type: 'fact',
  description: '',
  body: '',
  evidence: '',
  scope: '',
  projectId: '',
  templateId: '',
  agentId: '',
};

/**
 * Catalog entries are Combobox options (`title`); Select reads `label`, so passing
 * them straight through rendered raw ids. `anyLabel` adds the "no narrowing" row.
 * A stored id the loaded catalog no longer has (an archived agent, say) stays
 * visible as "Not found" so the user can see it and choose another, instead of
 * a blank trigger that silently resends it.
 */
function selectOptions(entry: ScopeCatalogEntry, anyLabel?: string, current?: string) {
  const rows = entry.options.map((option) => ({ value: option.value, label: option.title }));
  if (current && !entry.loading && !entry.failed && !entry.byId.has(current)) {
    rows.push({ value: current, label: `Not found (${current})` });
  }
  return anyLabel ? [{ value: '', label: anyLabel }, ...rows] : rows;
}

/* ------------------------------------------------------------------ *
 * The unsaved-changes guard (REQ-UI-21)
 * ------------------------------------------------------------------ */

/**
 * Raises a confirm before a dirty form is abandoned — by a breadcrumb, an in-app
 * link, the browser's back button or a reload.
 *
 * In-app navigation is hash-based, so an intercepted click is enough for links;
 * `popstate` needs the other half: the browser has ALREADY moved by the time we
 * hear about it, so the guard pushes the form's own URL back on and remembers
 * where the user was going.
 */
function useUnsavedChangesGuard(dirty: boolean) {
  const [pendingHref, setPendingHref] = React.useState('');
  const dirtyRef = React.useRef(dirty);
  dirtyRef.current = dirty;
  const selfHref = React.useRef('');

  React.useEffect(() => {
    selfHref.current = window.location.href;
  }, []);

  React.useEffect(() => {
    if (!dirty) return undefined;

    const onBeforeUnload = (event: BeforeUnloadEvent) => {
      event.preventDefault();
      event.returnValue = '';
    };

    const onClick = (event: MouseEvent) => {
      if (event.defaultPrevented || event.button !== 0 || event.metaKey || event.ctrlKey) return;
      const anchor = (event.target as HTMLElement | null)?.closest?.('a[href]') as HTMLAnchorElement | null;
      if (!anchor) return;
      const href = anchor.getAttribute('href') || '';
      if (!href.startsWith('#')) return;
      if (window.location.hash === href) return;
      event.preventDefault();
      setPendingHref(href);
    };

    const onPopState = () => {
      if (!dirtyRef.current) return;
      const attempted = window.location.hash;
      window.history.pushState(window.history.state, '', selfHref.current);
      setPendingHref(attempted);
    };

    window.addEventListener('beforeunload', onBeforeUnload);
    document.addEventListener('click', onClick, true);
    window.addEventListener('popstate', onPopState);
    return () => {
      window.removeEventListener('beforeunload', onBeforeUnload);
      document.removeEventListener('click', onClick, true);
      window.removeEventListener('popstate', onPopState);
    };
  }, [dirty]);

  return {
    pendingHref,
    keepEditing: () => setPendingHref(''),
    discard: () => {
      const href = pendingHref;
      dirtyRef.current = false;
      setPendingHref('');
      if (href) navigateTo(href);
    },
    /** Leave deliberately (a successful save), without the guard interfering. */
    leaveTo: (href: string) => {
      dirtyRef.current = false;
      navigateTo(href);
    },
  };
}

/* ------------------------------------------------------------------ *
 * The page
 * ------------------------------------------------------------------ */

export default function MemoryFormPage({ memoryId }: { memoryId?: string }) {
  const editing = Boolean(memoryId);
  const catalog = useMemoryScopeCatalog();

  const memoryQuery = useGetMemoryQuery({ memoryId: memoryId || '' }, { skip: !memoryId });
  const record = memoryQuery.data;
  const recordStatus = memoryStatus(record);
  const targeting = targetingFromRecord(record || {});
  const legacy = hasLegacyMemoryScope(targeting);
  const contextProject = new URLSearchParams(getRouteSearch()).get('project') || '';
  // Only pending/active records may be edited — a RECORD-level gate, not a
  // field-level one (content_service.odin:168-188).
  const gated = editing && Boolean(record) && !isEditable(recordStatus);

  const [form, setForm] = React.useState<FormState>(() => ({ ...EMPTY_FORM, scope: contextProject ? 'project' : '', projectId: contextProject }));
  const [dirty, setDirty] = React.useState(false);
  const [errors, setErrors] = React.useState<Partial<Record<MemoryFormField, string>>>({});
  const [scopeDirty, setScopeDirty] = React.useState(false);
  const [migrationRequested, setMigrationRequested] = React.useState(false);
  const [createCard, migration] = useCreateCardMutation();
  const [saving, setSaving] = React.useState<'save' | 'approve' | ''>('');

  const titleRef = React.useRef<HTMLInputElement | null>(null);
  const typeRef = React.useRef<HTMLButtonElement | null>(null);
  const bodyRef = React.useRef<HTMLTextAreaElement | null>(null);
  const scopeRef = React.useRef<HTMLDivElement | null>(null);

  const [createMemory] = useCreateMemoryMutation();
  const [updateMemory] = useUpdateMemoryMutation();
  const [approveMemory] = useApproveMemoryMutation();

  // Key material lives only as a non-extractable CryptoKey (REQ-VAULT-HARDEN-1):
  // state.vault.rawVaultKeyHex is never assigned, so the old selectRawVaultKeyHex
  // always returned null and this seed never decrypted. Gate on the real key.
  const activeKey = useSelector(selectActiveVaultKey);

  // Seed from the record once it arrives. Keyed on identity, never on the whole
  // record: re-seeding on a cache refresh would clobber edits in progress.
  React.useEffect(() => {
    let active = true;
    if (!record) return;

    const populate = async () => {
      let title = String(record.title || '');
      let description = String(record.description || '');
      let body = String(record.body || '');
      let evidence = String(record.evidence || '');

      if (activeKey) {
        if (isVaultArmored(title)) {
          try { title = await decryptVaultText(title, activeKey); } catch {}
        }
        if (isVaultArmored(description)) {
          try { description = await decryptVaultText(description, activeKey); } catch {}
        }
        if (isVaultArmored(body)) {
          try { body = await decryptVaultText(body, activeKey); } catch {}
        }
        if (isVaultArmored(evidence)) {
          try { evidence = await decryptVaultText(evidence, activeKey); } catch {}
        }
      }

      if (active) {
        setForm({
          title,
          type: String(record.type || 'fact'),
          description,
          body,
          evidence,
          scope: legacy ? (targeting.projectIds.length === 1 ? 'project' : '') : (targeting.projectIds.length === 1 ? 'project' : 'global'),
          projectId: targeting.projectIds.length === 1 ? targeting.projectIds[0] : '',
          templateId: targeting.templateIds.length === 1 ? targeting.templateIds[0] : '',
          agentId: targeting.agentIds.length === 1 ? targeting.agentIds[0] : '',
        });
        setDirty(false);
        setScopeDirty(false);
      }
    };

    populate();
    return () => {
      active = false;
    };
  }, [record?.memoryId, activeKey]);

  const guard = useUnsavedChangesGuard(dirty && !gated);

  function update<K extends keyof FormState>(key: K, value: FormState[K]) {
    setForm((prev) => ({ ...prev, [key]: value }));
    setDirty(true);
  }

  /** Client-side validation. Every rule here is the server's except the title cap. */
  function validate(): boolean {
    const next: Partial<Record<MemoryFormField, string>> = {};
    if (form.title.trim().length > TITLE_MAX_LENGTH) {
      next.title = `Title must be ${TITLE_MAX_LENGTH} characters or fewer.`;
    }
    if (!(MEMORY_TYPE_OPTIONS as readonly string[]).includes(form.type)) {
      next.type = 'Choose a memory type.';
    }
    if (!form.body.trim()) {
      next.body = 'Body is required — this is the text your agents will read.';
    }
    if ((!editing || (scopeDirty && !legacy)) && !scopeSelected()) {
      next.scope = 'Choose a project or explicitly choose global scope.';
    }
    setErrors(next);
    // The first failing field is focused and scrolled into view.
    if (next.title) titleRef.current?.focus();
    else if (next.type) typeRef.current?.focus();
    else if (next.body) bodyRef.current?.focus();
    return Object.keys(next).length === 0;
  }

  function applyServerError(err: unknown) {
    const mapped = mapServerError(memoryErrorText(err));
    setErrors({ [mapped.field]: mapped.message });
    if (mapped.field === 'body') bodyRef.current?.focus();
    else if (mapped.field === 'type') typeRef.current?.focus();
    else if (mapped.field === 'title') titleRef.current?.focus();
    else if (mapped.field === 'scope') scopeRef.current?.scrollIntoView({ block: 'center' });
  }

  async function save(mode: 'save' | 'approve') {
    if (!validate()) return;
    setSaving(mode);
    const payload = {
      title: form.title.trim(),
      description: form.description.trim(),
      body: form.body,
      evidence: form.evidence.trim(),
      type: form.type,
      ...(!legacy && (!editing || scopeDirty) && form.scope ? {
        scope: form.scope,
        projectId: form.scope === 'project' ? form.projectId : undefined,
        templateId: form.templateId || undefined,
        agentId: form.agentId || undefined,
      } : {}),
    };
    try {
      if (!editing) {
        // A1.1: a memory the user writes is in force immediately. `pending` is left
        // to mean exactly one thing — an agent proposed this and no human has
        // decided yet — which is what makes an empty Proposals tab the good state.
        const created = await createMemory({ ...payload, status: 'active' }).unwrap();
        const newId = String(created?.memory_id || created?.memoryId || '');
        guard.leaveTo(newId ? memoryViewHref(newId) : memoryListHref());
        return;
      }
      if (mode === 'approve') {
        // §7/F14: from a pending proposal, `POST …/approve` with the edited body
        // saves the edits AND approves in one call — "approve with my corrections".
        await approveMemory({ memoryId: memoryId as string, ...payload }).unwrap();
      } else {
        await updateMemory({ memoryId: memoryId as string, ...payload }).unwrap();
      }
      guard.leaveTo(memoryViewHref(memoryId as string));
    } catch (err) {
      applyServerError(err);
    } finally {
      setSaving('');
    }
  }

  if (editing && memoryQuery.isLoading) {
    return <PageShell rhythm="banded" title="Edit memory" breadcrumbs={editCrumbs('Loading…', memoryId || '')} loading />;
  }

  const heading = editing ? 'Edit memory' : 'New memory';
  // Prefer the seeded (already decrypted) title: memoryTitle(record) is the raw field,
  // which is armored whenever the vault encrypted it, and the crumb is a render path
  // like any other. Falls back to the record for the pre-seed frame and plaintext data.
  const crumbs = editing
    ? editCrumbs(form.title || memoryTitle(record), memoryId || '')
    : newCrumbs();

  function scopeSelected() {
    return form.scope === 'global' || (form.scope === 'project' && Boolean(form.projectId));
  }

  function setScope<K extends 'scope' | 'projectId' | 'templateId' | 'agentId'>(key: K, value: FormState[K]) {
    setForm((prev) => ({ ...prev, [key]: value }));
    setScopeDirty(true);
    if (!legacy) setDirty(true);
    setMigrationRequested(false);
  }

  async function suggestMigration() {
    if (!record || !memoryId || !scopeSelected()) return;
    const updatedAt = record.updatedAt || record.updated_at;
    if (!updatedAt) return;
    const projectId = form.scope === 'project' ? form.projectId : undefined;
    const place = projectId ? `project ${projectId}` : 'all projects';
    const role = form.templateId ? `role ${form.templateId}` : 'any role';
    const agent = form.agentId ? `, agent ${form.agentId} only` : '';
    try {
      await createCard({
        title: 'Migrate legacy memory ' + memoryId,
        rationale: 'The existing audience remains in effect until you approve this migration.',
        scope: 'memory',
        provider: 'memory_scope_migration',
        source_refs: [memoryId],
        operations: [{
          op: 'memory.rescope',
          label: `Apply this memory to ${place} for ${role}${agent}`,
          memory_id: memoryId,
          expected_updated_at: updatedAt,
          scope: form.scope,
          project_id: projectId,
          template_id: form.templateId || undefined,
          agent_id: form.agentId || undefined,
        }],
      }).unwrap();
      setMigrationRequested(true);
    } catch (error) {
      setErrors({ scope: cardErrorText(error) });
    }
  }

  return (
    <PageShell
      rhythm="banded"
      width="content"
      title={heading}
      breadcrumbs={crumbs}
    >
      <div data-debug-id="memory-form-page" className="flex w-full max-w-3xl min-w-0 flex-col gap-4">
        {gated ? (
          <Alert tone="warning" title="This memory can't be edited">
            <div className="flex flex-col items-start gap-3">
              <span>{editGateMessage(recordStatus)}</span>
              <Button
                variant="primary"
                data-debug-id="memory-form-restore"
                onClick={async () => {
                  try {
                    await approveMemory({ memoryId: memoryId as string }).unwrap();
                    navigateTo(memoryViewHref(memoryId as string));
                  } catch (err) {
                    setErrors({ form: memoryErrorText(err) });
                  }
                }}
              >
                {recordStatus === 'rejected' ? 'Approve' : 'Restore'}
              </Button>
            </div>
          </Alert>
        ) : null}

        {errors.form ? <Alert tone="danger" title="That didn't save">{errors.form}</Alert> : null}

        <FormField
          label="Title"
          error={errors.title}
          hint={`Optional. ${TITLE_MAX_LENGTH} characters or fewer — it is the row label, the breadcrumb and the search result.`}
        >
          <Input
            ref={titleRef}
            value={form.title}
            onChange={(next) => update('title', next)}
            width="full"
            disabled={gated}
            invalid={Boolean(errors.title)}
            data-debug-id="memory-form-title"
            placeholder="A short name for this memory"
          />
        </FormField>

        <FormField label="Type" required error={errors.type}>
          <Select
            ref={typeRef}
            value={form.type}
            onChange={(next) => update('type', next)}
            width="full"
            disabled={gated}
            invalid={Boolean(errors.type)}
            data-debug-id="memory-form-type"
          >
            {MEMORY_TYPE_OPTIONS.map((type) => (
              <option key={type} value={type}>{type}</option>
            ))}
          </Select>
        </FormField>

        <FormField label="Description" hint="Optional. A one-line summary. Markdown.">
          <Textarea
            value={form.description}
            onChange={(next) => update('description', next)}
            rows={3}
            width="full"
            disabled={gated}
            data-debug-id="memory-form-description"
          />
        </FormField>

        <FormField label="Body" required error={errors.body} hint="Markdown. This is the text your agents receive.">
          <Textarea
            ref={bodyRef}
            value={form.body}
            onChange={(next) => update('body', next)}
            rows={12}
            width="full"
            disabled={gated}
            invalid={Boolean(errors.body)}
            data-debug-id="memory-form-body"
            className="font-mono"
          />
        </FormField>

        <FormField label="Evidence" hint="Optional. Links, notes or the source this came from. Markdown.">
          <Textarea
            value={form.evidence}
            onChange={(next) => update('evidence', next)}
            rows={4}
            width="full"
            disabled={gated}
            data-debug-id="memory-form-evidence"
          />
        </FormField>

        <section ref={scopeRef} data-debug-id="memory-form-scope" className="flex flex-col gap-3">
          <Text as="div" role="title">Scope</Text>
          {errors.scope ? <Alert tone="danger" title="Check this memory's scope">{errors.scope}</Alert> : null}

          {legacy && (
            <Alert tone="warning" title={scopeSelected() ? 'Legacy targeting' : 'Legacy targeting needs a destination'}>
              This memory keeps its existing audience until you approve a migration card.
            </Alert>
          )}

          <div className="grid gap-3 sm:grid-cols-2">
            <FormField label="Where is it true?">
              <Select width="full" value={form.scope} onChange={(value) => setScope('scope', value as FormState['scope'])}
                placeholder="Choose a scope" disabled={gated} data-debug-id="memory-form-scope-where">
                <option value="project">A project</option>
                <option value="global">Global</option>
              </Select>
            </FormField>
            {form.scope === 'project' && (
              <div>
                <FormField label="Project">
                  <Select width="full" value={form.projectId} onChange={(id) => setScope('projectId', id)}
                    options={selectOptions(catalog.projectIds, undefined, form.projectId)} placeholder="Choose a project" disabled={gated}
                    data-debug-id="memory-form-scope-project" />
                </FormField>
                <ScopeCatalogNote entry={catalog.projectIds} noun="projects" debugId="memory-form-scope-project-state" />
              </div>
            )}
            <div>
              <FormField label="Who is it for?">
                <Select width="full" value={form.templateId} onChange={(id) => setScope('templateId', id)}
                  options={selectOptions(catalog.templateIds, 'Any role', form.templateId)}
                  placeholder="Any role" disabled={gated} data-debug-id="memory-form-scope-role" />
              </FormField>
              <ScopeCatalogNote entry={catalog.templateIds} noun="roles" debugId="memory-form-scope-role-state" />
            </div>
            <div>
              <FormField label="Only for one agent?" hint="Optional. Narrows the memory to a single agent you own.">
                <Select width="full" value={form.agentId} onChange={(id) => setScope('agentId', id)}
                  options={selectOptions(catalog.agentIds, 'Any agent', form.agentId)}
                  placeholder="Any agent" disabled={gated} data-debug-id="memory-form-scope-agent" />
              </FormField>
              <ScopeCatalogNote entry={catalog.agentIds} noun="agents" debugId="memory-form-scope-agent-state" />
            </div>
          </div>

          {legacy && (
            <div>
              <Button variant="secondary" loading={migration.isLoading}
                disabled={gated || !scopeSelected() || migrationRequested || migration.isLoading}
                data-debug-id="memory-form-scope-create-migration" onClick={() => void suggestMigration()}>Create migration approval card</Button>
              {migrationRequested && <Text as="div" role="body-sm">Card created. Review it in Attention to apply the change.</Text>}
            </div>
          )}
        </section>

        <div className="flex flex-wrap items-center gap-2">
          <Button
            variant="primary"
            loading={saving === 'save'}
            disabled={gated || Boolean(saving)}
            data-debug-id="memory-form-submit"
            leading={<Icon name="save" size="sm" />}
            onClick={() => void save('save')}
          >
            {editing ? 'Save changes' : 'Create memory'}
          </Button>

          {/* Only an existing PENDING proposal offers this: it is the one case where
              a save and an approval are the same act. It never appears on create —
              a user's own memory is already active. */}
          {editing && recordStatus === 'pending' ? (
            <Button
              variant="primary"
              loading={saving === 'approve'}
              disabled={gated || Boolean(saving)}
              data-debug-id="memory-form-save-approve"
              onClick={() => void save('approve')}
            >
              Save &amp; approve
            </Button>
          ) : null}

          <Button
            variant="secondary"
            data-debug-id="memory-form-cancel"
            onClick={() => navigateTo(editing ? memoryViewHref(memoryId as string) : memoryListHref())}
          >
            Cancel
          </Button>
        </div>
      </div>

      {guard.pendingHref ? (
        <Modal
          open
          onOpenChange={(next) => { if (!next) guard.keepEditing(); }}
          title="Discard your changes to this memory?"
          size="sm"
          data-debug-id="memory-form-discard-modal"
        >
          <ModalBody>
            <Text role="body">Your edits haven&apos;t been saved yet.</Text>
          </ModalBody>
          <ModalFooter>
            <Button variant="secondary" data-debug-id="memory-form-keep-editing" onClick={guard.keepEditing}>Keep editing</Button>
            <Button variant="danger" data-debug-id="memory-form-discard" onClick={guard.discard}>Discard</Button>
          </ModalFooter>
        </Modal>
      ) : null}
    </PageShell>
  );
}
