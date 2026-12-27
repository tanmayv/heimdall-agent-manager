// TemplatesPanel — manage agent templates (personas) used at agent creation.
//
// Templates are DB-backed on the hub (GET/POST /api/v1/templates, plus PATCH and
// DELETE for user templates). The built-in "empty" template is read-only and
// cannot be edited/deleted. This panel exposes create / edit / delete so users
// can define their own personas (researcher, bug-fixer, …) that then appear in
// the create-agent template picker.

import { useEffect, useState } from 'react';
import {
  useListAgentTemplatesQuery,
  useCreateAgentTemplateMutation,
  useUpdateAgentTemplateMutation,
  useDeleteAgentTemplateMutation,
} from '../../api/endpoints/agents';

import { apiErrorText } from '../../api/cookieFetch';
import { Alert, Badge, Button, EmptyState, FormField, Icon, Input, Panel, Spinner, Text, Textarea } from '@ui';

function str(v: any): string { return String(v ?? '').trim(); }

type TemplateForm = { name: string; description: string; persona: string; instructions: string; memoryBudgetBytes: string };
const EMPTY: TemplateForm = { name: '', description: '', persona: '', instructions: '', memoryBudgetBytes: '' };

export default function TemplatesPanel() {
  const templatesQuery = useListAgentTemplatesQuery();
  const [createTemplate, createState] = useCreateAgentTemplateMutation();
  const [updateTemplate, updateState] = useUpdateAgentTemplateMutation();
  const [deleteTemplate] = useDeleteAgentTemplateMutation();

  const templates: any[] = (templatesQuery.data?.templates || []) as any[];

  // editingId: '' = none, 'new' = create form, else = existing template id.
  const [editingId, setEditingId] = useState('');
  const [form, setForm] = useState<TemplateForm>(EMPTY);
  const [error, setError] = useState('');
  const [listError, setListError] = useState('');
  const [confirmDeleteId, setConfirmDeleteId] = useState('');

  useEffect(() => { setError(''); }, [editingId]);

  function beginCreate() { setForm(EMPTY); setEditingId('new'); }
  function beginEdit(t: any) {
    setForm({ name: str(t.name), description: str(t.description), persona: str(t.persona), instructions: str(t.instructions), memoryBudgetBytes: t.memory_budget_bytes ? String(t.memory_budget_bytes) : '' });
    setEditingId(str(t.template_id || t.templateId || t.id));
  }
  function cancel() { setEditingId(''); setForm(EMPTY); }

  async function save() {
    setError('');
    if (!form.name.trim()) { setError('Name is required.'); return; }
    const memoryBudgetBytes = Number(form.memoryBudgetBytes);
    if (!Number.isSafeInteger(memoryBudgetBytes) || (memoryBudgetBytes !== 0 && memoryBudgetBytes < 21)) {
      setError('Enter a whole number of at least 21, or leave blank for the default memory budget.');
      return;
    }
    try {
      if (editingId === 'new') {
        await createTemplate({ name: form.name.trim(), description: form.description.trim(), persona: form.persona, instructions: form.instructions, memory_budget_bytes: memoryBudgetBytes }).unwrap();
      } else {
        await updateTemplate({ templateId: editingId, name: form.name.trim(), description: form.description.trim(), persona: form.persona, instructions: form.instructions, memory_budget_bytes: memoryBudgetBytes }).unwrap();
      }
      cancel();
    } catch (e: any) {
      setError(apiErrorText(e, 'Could not save the template. Try again.'));
    }
  }

  async function remove(id: string) {
    setListError('');
    try {
      await deleteTemplate({ templateId: id }).unwrap();
      setConfirmDeleteId('');
    } catch (e: any) {
      // Shown above the list: the editor (where `error` renders) is closed here.
      setListError(apiErrorText(e, 'Could not delete the template. Try again.'));
    }
  }

  // A settings page under the modal header (which owns the title and description):
  // a toolbar row, then the content. No PageShell, so the title is not printed twice.
  return (
    <div data-debug-id="settings-templates-panel" className="min-w-0 space-y-4">
      {/* Hidden while an editor is open: its Save is the one primary action. */}
      {editingId === '' ? (
        <div className="flex justify-end">
          <Button variant="primary" data-debug-id="settings-templates-new-btn" onClick={beginCreate} leading={<Icon name="plus" size={16} />}>
            New template
          </Button>
        </div>
      ) : null}
      {editingId === 'new' ? <TemplateEditor form={form} setForm={setForm} onSave={save} onCancel={cancel} saving={createState.isLoading} error={error} title="New template" /> : null}
      {listError ? <Alert tone="danger" data-debug-id="settings-templates-error">{listError}</Alert> : null}

      <div data-debug-id="settings-templates-list" className="space-y-3">
        {templatesQuery.isLoading ? (
          <div className="flex items-center gap-2"><Spinner size="sm" /><Text tone="muted">Loading templates…</Text></div>
        ) : templatesQuery.isError ? (
          <Alert tone="danger" title="Could not load templates" data-debug-id="settings-templates-load-error">{apiErrorText(templatesQuery.error, 'Check your connection and try again.')}</Alert>
        ) : templates.length === 0 ? (
          <EmptyState data-debug-id="settings-templates-empty" description="No templates yet." />
        ) : templates.map((t) => {
          const id = str(t.template_id || t.templateId || t.id);
          const isSystem = Boolean(t.is_system ?? t.isSystem);
          if (editingId === id) {
            return <TemplateEditor key={id} form={form} setForm={setForm} onSave={save} onCancel={cancel} saving={updateState.isLoading} error={error} title={`Edit ${str(t.name) || id}`} />;
          }
          return (
            <Panel key={id} data-debug-id={`settings-template-row-${id}`}>
              <div className="flex flex-wrap items-start justify-between gap-3">
                <div className="min-w-0 flex-1 space-y-1">
                  <div className="flex flex-wrap items-center gap-2">
                    <Text as="h3" role="title">{str(t.name) || id}</Text>
                    {isSystem ? <Badge>Built-in</Badge> : null}
                  </div>
                  {str(t.description) ? <Text as="p" role="body-sm" tone="muted">{t.description}</Text> : null}
                  {str(t.persona) ? <Text as="p" role="body-sm" tone="muted" className="line-clamp-2"><Text as="span" role="body-sm" tone="faint">Persona: </Text>{t.persona}</Text> : null}
                  {str(t.instructions) ? <Text as="p" role="body-sm" tone="muted" className="line-clamp-2"><Text as="span" role="body-sm" tone="faint">Instructions: </Text>{t.instructions}</Text> : null}
                  <Text as="p" role="code-sm" tone="faint">{id}</Text>
                </div>
                {!isSystem ? (
                  <div className="flex shrink-0 gap-2">
                    <Button variant="secondary" size="sm" data-debug-id={`settings-template-edit-btn-${id}`} onClick={() => beginEdit(t)}>Edit</Button>
                    {confirmDeleteId === id ? (
                      <>
                        <Button variant="danger" size="sm" data-debug-id={`settings-template-delete-confirm-${id}`} onClick={() => remove(id)}>Confirm delete</Button>
                        <Button variant="secondary" size="sm" data-debug-id={`settings-template-delete-cancel-${id}`} onClick={() => setConfirmDeleteId('')}>Cancel</Button>
                      </>
                    ) : (
                      <Button variant="danger" size="sm" data-debug-id={`settings-template-delete-btn-${id}`} onClick={() => setConfirmDeleteId(id)}>Delete</Button>
                    )}
                  </div>
                ) : null}
              </div>
            </Panel>
          );
        })}
      </div>
    </div>
  );
}

function TemplateEditor({ form, setForm, onSave, onCancel, saving, error, title }: { form: TemplateForm; setForm: (f: TemplateForm) => void; onSave: () => void; onCancel: () => void; saving: boolean; error: string; title: string }) {
  const set = (patch: Partial<TemplateForm>) => setForm({ ...form, ...patch });
  return (
    <Panel data-debug-id="settings-template-editor" className="space-y-3">
      <Text as="h3" role="title">{title}</Text>
      <div className="grid gap-3">
        <FormField label="Name" required>
          <Input data-debug-id="settings-template-name-input" value={form.name} onChange={(value) => set({ name: value })} width="full" placeholder="Researcher" />
        </FormField>
        <FormField label="Description">
          <Input data-debug-id="settings-template-description-input" value={form.description} onChange={(value) => set({ description: value })} width="full" placeholder="Short summary shown in the picker" />
        </FormField>
        <FormField label="Memory budget (bytes)" hint="Blank uses 12,000 bytes. Agents can override this value.">
          <Input type="number" min={0} data-debug-id="settings-template-memory-budget" value={form.memoryBudgetBytes} onChange={(value) => set({ memoryBudgetBytes: value })} aria-label="Memory budget (bytes)" width="full" />
        </FormField>
        <FormField label="Persona">
          <Textarea data-debug-id="settings-template-persona-input" value={form.persona} onChange={(v) => set({ persona: v })} rows={3} width="full" placeholder="Who the agent is and how it sounds." />
        </FormField>
        <FormField label="Instructions">
          <Textarea data-debug-id="settings-template-instructions-input" value={form.instructions} onChange={(v) => set({ instructions: v })} rows={4} width="full" placeholder="How the agent should work. Each agent's own instructions are added on top." />
        </FormField>
      </div>
      {error ? <Alert tone="danger" data-debug-id="settings-template-editor-error">{error}</Alert> : null}
      <div className="flex justify-end gap-2">
        <Button variant="secondary" data-debug-id="settings-template-cancel-btn" onClick={onCancel}>Cancel</Button>
        <Button variant="primary" data-debug-id="settings-template-save-btn" loading={saving} onClick={onSave}>Save</Button>
      </div>
    </Panel>
  );
}
