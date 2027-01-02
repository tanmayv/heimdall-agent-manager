// NewProjectModal — the one New project form: a name, what to work on, and context.
//
// A project needs only its name. Folder, repository, machine and agents belong to
// each task chain, and the project's coordinator sets them there itself. So this
// form has no fields for them: folders and files given here are context.
//
// The form keeps what was typed while its host stays mounted, so closing it by
// accident (Esc, backdrop) loses nothing; it empties after a project is made.

import { useId, useRef, useState, type DragEvent, type FormEvent } from 'react';
import { Alert, Button, FormField, Icon, IconButton, Input, Menu, Modal, Select, Spinner, Text, Textarea } from '@ui';
import { useCreateArtifactMutation } from '../../api/endpoints/artifacts';
import { useListBridgesQuery } from '../../api/endpoints/bridgeSupport';
import { projectErrorText, useCreateProjectMutation, useSetProjectBridgePathMutation } from '../../api/endpoints/projects';
import { artifactKindForFile, artifactLinkFromResponse, artifactMimeForFile, artifactUploadName } from '../../utils/artifactUpload';
import { composerBridgeIsOnline } from '../../utils/composerBridgeOptions';
import { deriveProjectSlug } from '../../utils/slug';
import { MAX_UPLOAD_BYTES, UPLOAD_TOO_LARGE_ERROR } from '../ArtifactUpload';
import BridgeDirectoryPicker from '../BridgeDirectoryPicker';
import { bridgeDisplayName } from '../chat/launcher/BridgeMenu';
import { DROPPED_FOLDER_MAX_FILES, folderPerMachine, projectBrief, readDrop, type ContextFolder, type ProjectStart } from './newProject';

type ContextFile = { localId: string; file: File; name: string; id?: string; error?: string };

export interface NewProjectModalProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  /** The project exists, its files are uploaded and its folders saved. */
  onCreated: (start: ProjectStart) => void | Promise<void>;
}

export function NewProjectModal({ open, onOpenChange, onCreated }: NewProjectModalProps) {
  const contextLabel = useId();
  const bridgesQuery = useListBridgesQuery(undefined, { skip: !open });
  const machines = (bridgesQuery.data?.bridges || []).filter((b: any) => !b.plan_disabled_at && composerBridgeIsOnline(b));
  const [createProject] = useCreateProjectMutation();
  const [createArtifact] = useCreateArtifactMutation();
  const [setBridgePath] = useSetProjectBridgePathMutation();

  const [name, setName] = useState('');
  const [work, setWork] = useState('');
  const [files, setFiles] = useState<ContextFile[]>([]);
  const [folders, setFolders] = useState<ContextFolder[]>([]);
  const [note, setNote] = useState('');
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);
  const [dragging, setDragging] = useState(false);
  const [browsing, setBrowsing] = useState(false);
  const [machine, setMachine] = useState('');
  // Set once the project exists: a retry after a failed upload must not make another.
  const [projectId, setProjectId] = useState('');
  const fileRef = useRef<HTMLInputElement>(null);

  const chosenMachine = machines.find((b: any) => b.bridge_id === machine) || machines[0];

  function addFiles(rows: Array<{ file: File; name: string }>) {
    setFiles(current => [...current, ...rows.map(row => ({
      localId: crypto.randomUUID(), file: row.file, name: row.name,
      error: row.file.size > MAX_UPLOAD_BYTES ? UPLOAD_TOO_LARGE_ERROR : undefined,
    }))]);
  }
  async function drop(event: DragEvent) {
    event.preventDefault();
    setDragging(false);
    if (busy) return;
    setNote('');
    try {
      const dropped = await readDrop(event.dataTransfer);
      addFiles(dropped.files);
      if (dropped.tooBig.length) setNote(`${dropped.tooBig.join(', ')} has more than ${DROPPED_FOLDER_MAX_FILES} files. Add it as a folder on a machine instead, so agents can open it there.`);
    } catch { setNote("That folder couldn't be read. Add its files, or add it as a folder on a machine."); }
  }

  async function submit(event: FormEvent) {
    event.preventDefault();
    if (busy || !name.trim() || files.some(f => f.error && f.file.size > MAX_UPLOAD_BYTES)) return;
    setBusy(true); setError('');
    try {
      let id = projectId;
      if (!id) {
        const created = await createProject({ name: name.trim(), slug: deriveProjectSlug(name, ''), description: projectBrief(work, folders) }).unwrap();
        id = String(created?.project_id || '');
        if (!id) throw new Error('The project was not created.');
        setProjectId(id);
      }
      for (const folder of folderPerMachine(folders)) await setBridgePath({ projectId: id, bridgeId: folder.bridgeId, path: folder.path }).unwrap();
      const uploaded = await Promise.all(files.map(async (row): Promise<ContextFile> => {
        if (row.id) return row;
        try {
          const title = row.name.includes('/') ? row.name : artifactUploadName(row.file, 'project-context');
          const result = await createArtifact({ file: row.file, name: title, mime: artifactMimeForFile(row.file), kind: artifactKindForFile(row.file), originKind: 'conversation_chat', projectId: id }).unwrap();
          const artifactId = artifactLinkFromResponse(result).replace(/^artifact:\/\//i, '');
          if (!artifactId) throw new Error('Upload did not return an artifact ID.');
          return { ...row, id: artifactId, error: undefined };
        } catch (e) { return { ...row, error: projectErrorText(e) || 'Upload failed.' }; }
      }));
      setFiles(uploaded);
      if (uploaded.some(f => !f.id)) { setError("The project is created, but some files didn't upload. Try again, or remove them to go on."); return; }
      await onCreated({ projectId: id, body: work.trim(), artifacts: uploaded.map(f => ({ id: f.id!, name: f.name })), bridgeId: folders[0]?.bridgeId || '', auto: Boolean(work.trim()) });
      setName(''); setWork(''); setFiles([]); setFolders([]); setNote(''); setProjectId('');
    } catch (e) { setError(projectErrorText(e) || 'Could not create the project.'); }
    finally { setBusy(false); }
  }

  const addItems = <>
    <Menu.Item leading={<Icon name="file" size="sm" />} data-debug-id="new-project-add-files" onClick={() => fileRef.current?.click()}>Files from this device</Menu.Item>
    <Menu.Item leading={<Icon name="folder" size="sm" />} data-debug-id="new-project-add-folder" disabled={!machines.length} onClick={() => { setMachine(chosenMachine?.bridge_id || ''); setBrowsing(true); }}>
      {machines.length ? 'Folder on a machine' : 'Folder on a machine (none online)'}
    </Menu.Item>
  </>;

  return <Modal open={open} onOpenChange={next => { if (!busy) onOpenChange(next); }} title={browsing ? 'Add a folder' : 'New project'} size="md" data-debug-id="new-project-modal">
    {browsing ? <Modal.Body className="flex flex-col gap-3">
      {machines.length > 1 ? <FormField label="Machine">
        <Select data-debug-id="new-project-machine" width="full" value={chosenMachine?.bridge_id || ''} onChange={setMachine}
          options={machines.map((b: any) => ({ value: b.bridge_id, text: bridgeDisplayName(b, b.bridge_id) }))} />
      </FormField> : null}
      {chosenMachine ? <BridgeDirectoryPicker
        key={chosenMachine.bridge_id}
        bridgeId={chosenMachine.bridge_id}
        bridgeLabel={bridgeDisplayName(chosenMachine, '') || undefined}
        debugId="new-project-browser"
        onPick={path => {
          const folder = { bridgeId: chosenMachine.bridge_id, machine: bridgeDisplayName(chosenMachine, 'this machine'), path: path.trim() };
          if (folder.path) setFolders(rows => rows.some(f => f.bridgeId === folder.bridgeId && f.path === folder.path) ? rows : [...rows, folder]);
          setBrowsing(false);
        }}
        onClose={() => setBrowsing(false)}
      /> : <Text role="body-sm" tone="muted" className="m-0">That machine went offline.</Text>}
      <Button variant="secondary" className="self-start" data-debug-id="new-project-browse-back" onClick={() => setBrowsing(false)}>Back</Button>
    </Modal.Body> : <form onSubmit={submit} data-debug-id="new-project-form"
      // The whole form takes a drop: one that misses the box must not open the file in the browser.
      onDragOver={event => { event.preventDefault(); setDragging(true); }}
      onDragLeave={event => { if (!event.currentTarget.contains(event.relatedTarget as Node | null)) setDragging(false); }}
      onDrop={event => void drop(event)}>
      <Modal.Body className="flex flex-col gap-4">
        {error ? <div role="alert" data-debug-id="new-project-error"><Alert tone="danger">{error}</Alert></div> : null}
        <FormField label="Name">
          <Input data-debug-id="new-project-name" value={name} onChange={setName} disabled={busy || Boolean(projectId)} placeholder="API performance" width="full" leading={<Icon name="folder" size="sm" />} />
        </FormField>
        <FormField label="What do you want to work on? (optional)">
          <Textarea data-debug-id="new-project-work" value={work} onChange={setWork} disabled={busy} placeholder="Redesign onboarding so more new users finish setup" rows={3} width="full" />
        </FormField>
        <section aria-labelledby={contextLabel} data-debug-id="new-project-context" className="rounded-[var(--radius-md)] border border-subtle p-3">
          <div className="flex items-center justify-between gap-2">
            <span id={contextLabel}><Text as="span" role="label">Context (optional)</Text></span>
            <Menu align="end" label="Add context" trigger={<IconButton icon="plus" size="sm" className="max-md:min-h-11 max-md:min-w-11" label="Add context" data-debug-id="new-project-add" disabled={busy} />}>{addItems}</Menu>
          </div>
          {files.length + folders.length ? <ul data-debug-id="new-project-context-list" className="m-0 mt-2 flex max-h-44 list-none flex-col gap-1 overflow-y-auto p-0">
            {folders.map(f => <ContextRow key={`${f.bridgeId}:${f.path}`} icon="folder" name={f.path} detail={`on ${f.machine}`} disabled={busy}
              debugId={`new-project-folder-${f.bridgeId}-${f.path}`} onRemove={() => setFolders(rows => rows.filter(row => row !== f))} />)}
            {files.map(f => <ContextRow key={f.localId} icon="file" name={f.name} detail={f.error || ''} failed={Boolean(f.error)} loading={busy && !f.id && !f.error} disabled={busy}
              debugId={`new-project-file-${f.localId}`} onRemove={() => setFiles(rows => rows.filter(row => row.localId !== f.localId))} />)}
          </ul> : null}
          <button type="button" data-debug-id="new-project-drop" disabled={busy} onClick={() => fileRef.current?.click()}
            className={`mt-2 flex min-h-20 w-full items-center justify-center rounded-[var(--radius-md)] border border-dashed px-3 py-4 text-center focus-visible:shadow-focus focus-visible:outline-none ${dragging ? 'border-accent bg-accent-soft' : 'border-strong hover:bg-neutral-soft'}`}>
            <Text as="span" role="body-sm" tone="muted">Drop in files or folders, or add manually</Text>
          </button>
          {note ? <div role="status" data-debug-id="new-project-note" className="mt-2"><Text as="span" role="body-sm" tone="muted">{note}</Text></div> : null}
          <input ref={fileRef} type="file" multiple className="hidden" data-debug-id="new-project-file-input" onChange={event => {
            addFiles(Array.from(event.target.files || []).map(file => ({ file, name: file.name }))); event.target.value = '';
          }} />
        </section>
      </Modal.Body>
      <Modal.Footer>
        <Button variant="secondary" data-debug-id="new-project-cancel" disabled={busy} onClick={() => onOpenChange(false)}>Cancel</Button>
        <Button type="submit" variant="primary" data-debug-id="new-project-create" loading={busy} disabled={!name.trim() || files.some(f => f.file.size > MAX_UPLOAD_BYTES)}>
          {projectId ? 'Try again' : 'Create project'}
        </Button>
      </Modal.Footer>
    </form>}
  </Modal>;
}

function ContextRow({ icon, name, detail, failed = false, loading = false, disabled, debugId, onRemove }: {
  icon: 'file' | 'folder'; name: string; detail: string; failed?: boolean; loading?: boolean; disabled: boolean; debugId: string; onRemove: () => void;
}) {
  return <li data-debug-id={debugId} className="flex min-w-0 items-center gap-2 rounded-[var(--radius-sm)] bg-surface-raised px-2 py-1">
    {loading ? <Spinner size="sm" /> : <Icon name={icon} size="sm" className="shrink-0 text-muted" />}
    <span className="min-w-0 flex-1">
      <Text as="span" role="body-sm" className="block truncate" title={name}>{name}</Text>
      {detail ? <Text as="span" role="caption" tone={failed ? 'danger' : 'muted'} className="block">{detail}</Text> : null}
    </span>
    <IconButton icon="close" size="sm" className="max-md:min-h-11 max-md:min-w-11" label={`Remove ${name}`} data-debug-id={`${debugId}-remove`} disabled={disabled} onClick={onRemove} />
  </li>;
}
