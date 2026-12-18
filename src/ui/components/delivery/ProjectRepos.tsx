// The project page's Repos card (design: "Project page · repos, machines, use
// my clone"). Add a repo by picking one of yours from other projects, the
// project's own repository URL, or a typed URL or path; then edit, unlink or
// delete it, and see which machines hold a clone. "Use my own clone" is a
// command on that machine (ham-ctl repo link), shown ready to copy.

import React, { useMemo, useState } from 'react';
import { isBridgeConnected } from '../../utils/bridgeConnected.ts';
import { Button, Combobox, IconButton, Input, Menu, ResourceSectionCard, Text } from '@ui';
import {
  type Repo,
  useCreateRepoMutation,
  useLinkRepoProjectMutation,
  useListRepoMachinesQuery,
  useListReposQuery,
  useRemoveRepoMutation,
  useUnlinkRepoProjectMutation,
  useUpdateRepoMutation,
} from '../../api/endpoints/delivery';
import { useListBridgesQuery } from '../../api/endpoints/bridgeSupport';
import { machineLabel, relativeAge } from './deliveryModel';

function errorText(error: unknown): string {
  return String((error as any)?.error || (error as any)?.message || 'That did not work');
}

const NEW_PREFIX = 'new:';

/** Options for the add field: your repos in other projects, then the project's URL, then what was typed. */
export function repoAddOptions(all: Repo[], projectId: string, projectUrl: string, typed: string) {
  const out: Array<{ value: string; title: string; subtitle?: string; tag?: string; keywords?: string }> = [];
  const url = projectUrl.trim();
  if (url && !all.some((r) => r.clone_url === url || r.remote_url === url)) {
    out.push({ value: NEW_PREFIX + url, title: url, tag: "This project's repository", subtitle: 'Add it as a repo' });
  }
  for (const r of all) {
    if (r.project_ids.includes(projectId)) continue;
    out.push({ value: r.repo_id, title: r.name, subtitle: r.remote_url || 'local only', tag: 'Link', keywords: `${r.clone_url} ${r.repo_id}` });
  }
  const t = typed.trim();
  if (t && !out.some((o) => o.value === NEW_PREFIX + t)) out.push({ value: NEW_PREFIX + t, title: t, subtitle: 'Add a new repo by URL or path' });
  return out;
}

export function ProjectReposCard({ projectId, projectUrl }: { projectId: string; projectUrl: string }) {
  const all = useListReposQuery();
  const [create, creating] = useCreateRepoMutation();
  const [link, linking] = useLinkRepoProjectMutation();
  const [typed, setTyped] = useState('');
  const [error, setError] = useState('');
  const repos = (all.data || []).filter((r) => r.project_ids.includes(projectId));
  const options = useMemo(() => repoAddOptions(all.data || [], projectId, projectUrl, typed), [all.data, projectId, projectUrl, typed]);
  const add = async (value: string) => {
    if (!value) return;
    setError('');
    const result = value.startsWith(NEW_PREFIX)
      ? await create({ url: value.slice(NEW_PREFIX.length), projectId })
      : await link({ repoId: value, projectId });
    if ('error' in result) setError(errorText(result.error));
    else setTyped('');
  };
  return <ResourceSectionCard title="Repos" subtitle="Where this project's tasks commit and land. A task picks one of these, or the chain's."
    dataDebugId="project-view-repos-card">
    <div className="flex min-w-0 flex-col gap-3 overflow-hidden">
      <div className="grid gap-2 sm:grid-cols-[minmax(0,1fr)_minmax(0,1fr)]">
        <Combobox value="" onChange={(v) => void add(v)} options={options} size="sm" placeholder="Add a repo"
          searchPlaceholder="Pick one of yours, or type below" emptyLabel="Type a URL or path below" debugId="project-view-repos-add"
          loading={creating.isLoading || linking.isLoading} />
        <Input value={typed} onChange={setTyped} size="sm" width="full" placeholder="…or type a URL or path, then pick it above"
          aria-label="Repo URL or path" data-debug-id="project-view-repos-typed" />
      </div>
      {error ? <Text role="caption" tone="danger">{error}</Text> : null}
      {repos.length ? <ul className="flex flex-col divide-y divide-[var(--color-border-subtle)] rounded-[var(--radius-md)] border border-subtle">
        {repos.map((r) => <RepoRow key={r.repo_id} repo={r} projectId={projectId} />)}
      </ul> : <Text role="caption" tone="muted">No repos yet. Tasks of this project are not tracked until one has a repo.</Text>}
    </div>
  </ResourceSectionCard>;
}

function RepoRow({ repo, projectId }: { repo: Repo; projectId: string }) {
  const [open, setOpen] = useState(false);
  const [editing, setEditing] = useState(false);
  const [confirmDelete, setConfirmDelete] = useState(false);
  const [name, setName] = useState(repo.name);
  const [branch, setBranch] = useState(repo.default_branch);
  const [url, setUrl] = useState(repo.clone_url || repo.remote_url);
  const [error, setError] = useState('');
  const [update, updating] = useUpdateRepoMutation();
  const [unlink] = useUnlinkRepoProjectMutation();
  const [remove] = useRemoveRepoMutation();
  const run = async (p: Promise<any>) => {
    setError('');
    const result = await p;
    if (result && 'error' in result) { setError(errorText(result.error)); return false; }
    return true;
  };
  const save = async () => {
    const changed = {
      name: name.trim() !== repo.name ? name.trim() : '',
      defaultBranch: branch.trim() !== repo.default_branch ? branch.trim() : '',
      url: url.trim() !== (repo.clone_url || repo.remote_url) ? url.trim() : '',
    };
    if (!changed.name && !changed.defaultBranch && !changed.url) { setEditing(false); return; }
    if (await run(update({ repoId: repo.repo_id, ...changed }))) setEditing(false);
  };
  return <li className="flex flex-col gap-2 px-3 py-2" data-debug-id={`project-view-repo-${repo.repo_id}`}>
    <div className="flex min-w-0 items-center gap-2">
      <button type="button" aria-expanded={open} onClick={() => setOpen((v) => !v)} data-debug-id={`project-view-repo-machines-toggle-${repo.repo_id}`}
        className="flex min-w-0 flex-1 flex-col items-stretch overflow-hidden rounded-[var(--radius-sm)] text-left focus-visible:outline-none focus-visible:shadow-focus">
        <span className="block truncate text-body-sm font-medium text-primary">{repo.name}</span>
        <span className="block truncate font-mono text-caption text-muted" title={repo.remote_url || undefined}>{repo.remote_url || 'local only'}{repo.default_branch ? ` · ${repo.default_branch}` : ''}</span>
      </button>
      <Menu label={`More for ${repo.name}`} align="end"
        trigger={<IconButton icon="more-horizontal" label={`More for ${repo.name}`} size="sm" data-debug-id={`project-view-repo-more-${repo.repo_id}`} />}>
        <Menu.Item onClick={() => setEditing(true)}>Edit</Menu.Item>
        <Menu.Item onClick={() => void navigator.clipboard?.writeText(repo.repo_id)}>Copy repo ID</Menu.Item>
        <Menu.Item description="Other projects keep it" onClick={() => void run(unlink({ repoId: repo.repo_id, projectId }))}>Remove from this project</Menu.Item>
        <Menu.Item danger description="Only when no task uses it" onClick={() => setConfirmDelete(true)}>Delete repo…</Menu.Item>
      </Menu>
    </div>
    {confirmDelete ? <div className="flex flex-wrap items-center justify-end gap-2 rounded-[var(--radius-md)] bg-danger-soft px-2.5 py-2" data-debug-id={`project-view-repo-delete-confirm-${repo.repo_id}`}>
      <Text role="caption" className="mr-auto">Delete {repo.name}? Every project loses it. This cannot be undone.</Text>
      <Button size="sm" variant="ghost" onClick={() => setConfirmDelete(false)}>Keep</Button>
      <Button size="sm" variant="danger" data-debug-id={`project-view-repo-delete-${repo.repo_id}`}
        onClick={() => { setConfirmDelete(false); void run(remove({ repoId: repo.repo_id })); }}>Delete</Button>
    </div> : null}
    {editing ? <div className="grid gap-2 sm:grid-cols-3">
      <Input value={name} onChange={setName} size="sm" width="full" aria-label="Repo name" data-debug-id={`project-view-repo-name-${repo.repo_id}`} />
      <Input value={branch} onChange={setBranch} size="sm" width="full" placeholder="Default branch" aria-label="Default branch" data-debug-id={`project-view-repo-branch-${repo.repo_id}`} />
      <Input value={url} onChange={setUrl} size="sm" width="full" placeholder="URL or path" aria-label="Repo URL" data-debug-id={`project-view-repo-url-${repo.repo_id}`} />
      <div className="flex justify-end gap-2 sm:col-span-3">
        <Button size="sm" variant="ghost" onClick={() => setEditing(false)}>Cancel</Button>
        <Button size="sm" variant="secondary" loading={updating.isLoading} data-debug-id={`project-view-repo-save-${repo.repo_id}`} onClick={() => void save()}>Save</Button>
      </div>
    </div> : null}
    {error ? <Text role="caption" tone="danger">{error}</Text> : null}
    {open ? <RepoMachines repo={repo} /> : null}
  </li>;
}

function RepoMachines({ repo }: { repo: Repo }) {
  const machines = useListRepoMachinesQuery({ repoId: repo.repo_id });
  const bridges = useListBridgesQuery(undefined);
  const list: any[] = (bridges.data as any)?.bridges || [];
  const name = (id: string) => {
    const b = list.find((x) => String(x?.bridge_id || x?.id || '') === id);
    return String(b?.label || b?.machine_hostname || machineLabel(id));
  };
  const [machine, setMachine] = useState('');
  const [folder, setFolder] = useState('');
  const [copied, setCopied] = useState(false);
  const command = `ham-ctl repo link ${repo.repo_id} ${folder.trim() || '<folder>'}`;
  const copy = async () => {
    try { await navigator.clipboard.writeText(command); setCopied(true); setTimeout(() => setCopied(false), 1500); } catch { /* denied */ }
  };
  return <div className="flex flex-col gap-2 rounded-[var(--radius-md)] bg-surface-raised p-2.5" data-debug-id={`project-view-repo-machines-${repo.repo_id}`}>
    <Text role="caption" tone="faint">Machines with a clone</Text>
    {machines.data?.length ? machines.data.map((m) => <div key={m.bridge_id} className="flex min-w-0 items-center gap-2">
      <span className="shrink-0 rounded-[var(--radius-sm)] bg-neutral-soft px-1.5 text-caption text-primary">{name(m.bridge_id)}</span>
      <Text role="code-sm" className="min-w-0 flex-1 truncate" title={m.path}>{m.path}</Text>
      <Text role="caption" tone="faint">{m.kind === 'linked' ? 'your clone' : 'managed'} · {relativeAge(m.seen_at)}</Text>
    </div>) : <Text role="caption" tone="muted">{machines.isLoading ? 'Loading…' : 'No machine has reported a clone yet. One is made when a task starts.'}</Text>}
    <Text role="caption" tone="faint">Use my own clone</Text>
    <div className="grid gap-2 sm:grid-cols-[minmax(0,12rem)_minmax(0,1fr)]">
      <Combobox value={machine} onChange={setMachine} size="sm" placeholder="On machine"
        options={list.map((b) => ({ value: String(b?.bridge_id || ''), title: String(b?.label || b?.machine_hostname || b?.bridge_id || ''), tag: isBridgeConnected(b) ? 'online' : undefined }))}
        debugId={`project-view-repo-clone-machine-${repo.repo_id}`} />
      <Input value={folder} onChange={setFolder} size="sm" width="full" placeholder="/path/to/your/clone" aria-label="Clone folder"
        data-debug-id={`project-view-repo-clone-folder-${repo.repo_id}`} />
    </div>
    <div className="flex min-w-0 items-center gap-1.5">
      <Text role="code-sm" className="min-w-0 flex-1 break-all [overflow-wrap:anywhere]">{command}</Text>
      <IconButton icon={copied ? 'check' : 'copy'} label="Copy the command" size="sm" onClick={() => void copy()} />
    </div>
    <Text role="caption" tone="muted">Run it on {machine ? name(machine) : 'that machine'}: its tasks then use your clone (its origin must match this repo).</Text>
  </div>;
}
