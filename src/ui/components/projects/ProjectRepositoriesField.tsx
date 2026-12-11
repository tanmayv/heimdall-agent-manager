/**
 * The project form's Repositories field: the repos a project's tasks branch
 * from and land back in. With GitHub connected (and the hub able to list
 * repositories) it is a search over the user's GitHub repositories, so nothing
 * is typed; repos already in Ninjy are offered too, and a pasted URL still
 * works. The first repo is the primary one: chats start in a checkout of it.
 */
import React from 'react';
import { Badge, Button, Icon, Text } from '@ui';
import { useListReposQuery, type Repo } from '../../api/endpoints/delivery';
import {
  fetchGitHubRepositories,
  fetchGitHubStatus,
  type GitHubRepository,
  type GitHubStatus,
} from '../../api/endpoints/forge';
import { looksLikeRepoUrl, relativeTime } from './projectModel';

export type ChosenRepo = {
  /** Stable identity: the remote without scheme or .git, lower case. */
  key: string;
  name: string;
  url: string;
  dest: string;
  repoId?: string;
  private?: boolean;
};

/** One remote, however it is spelled (https, ssh, scp-like, trailing .git). */
export function repoKey(url: string): string {
  let s = url.trim().toLowerCase();
  s = s.replace(/^[a-z+]+:\/\//, '');
  s = s.replace(/^[^@/]+@/, '');
  s = s.replace(/^([^/:]+):(?!\d)/, '$1/');
  return s.replace(/\.git$/, '').replace(/\/+$/, '');
}

export function chosenFromRepo(repo: Repo): ChosenRepo {
  const url = repo.clone_url || repo.remote_url;
  return { key: repoKey(url || repo.repo_id), name: repo.name, url, dest: repo.default_branch, repoId: repo.repo_id };
}

function chosenFromGitHub(repo: GitHubRepository): ChosenRepo {
  return { key: repoKey(repo.cloneUrl), name: repo.name, url: repo.cloneUrl, dest: repo.defaultBranch, private: repo.private };
}

function chosenFromUrl(url: string): ChosenRepo {
  const trimmed = url.trim();
  const name = repoKey(trimmed).split('/').pop() || trimmed;
  return { key: repoKey(trimmed), name, url: trimmed, dest: '' };
}

type Option = { group: string; chosen: ChosenRepo; meta: string; private: boolean; id: string };

export function ProjectRepositoriesField({ value, onChange, error }: {
  value: ChosenRepo[];
  onChange: (next: ChosenRepo[]) => void;
  error?: string;
}) {
  const existing = useListReposQuery();
  const [status, setStatus] = React.useState<GitHubStatus | null>(null);
  const [github, setGitHub] = React.useState<GitHubRepository[] | null>(null);
  const [partial, setPartial] = React.useState(false);
  const [loadError, setLoadError] = React.useState('');
  const [query, setQuery] = React.useState('');
  const [open, setOpen] = React.useState(false);

  React.useEffect(() => {
    let live = true;
    fetchGitHubStatus().then((s) => { if (live) setStatus(s); }).catch(() => { if (live) setStatus(null); });
    return () => { live = false; };
  }, []);

  const canList = Boolean(status?.configured && status.canListRepositories && status.installations.length);
  React.useEffect(() => {
    if (!canList || github !== null) return undefined;
    let live = true;
    fetchGitHubRepositories()
      .then((r) => { if (live) { setGitHub(r.repositories); setPartial(r.partial); } })
      .catch(() => { if (live) { setGitHub([]); setLoadError('Could not load your GitHub repositories.'); } });
    return () => { live = false; };
  }, [canList, github]);

  const chosen = new Set(value.map((r) => r.key));
  const toggle = (repo: ChosenRepo) => {
    if (chosen.has(repo.key)) onChange(value.filter((r) => r.key !== repo.key));
    else onChange([...value, repo]);
  };
  const makePrimary = (key: string) => {
    const pick = value.find((r) => r.key === key);
    if (pick) onChange([pick, ...value.filter((r) => r.key !== key)]);
  };

  const q = query.trim().toLowerCase();
  const options: Option[] = [];
  const offered = new Set<string>();
  for (const repo of github || []) {
    const c = chosenFromGitHub(repo);
    if (offered.has(c.key)) continue;
    offered.add(c.key);
    if (q && !repo.fullName.toLowerCase().includes(q)) continue;
    const updated = repo.pushedAt ? `Updated ${relativeTime(repo.pushedAt)}` : '';
    options.push({ group: repo.ownerType === 'Organization' ? `${repo.ownerLogin} · organization` : repo.ownerLogin, chosen: c,
      meta: [updated, repo.defaultBranch].filter(Boolean).join(' · '), private: repo.private, id: repo.fullName });
  }
  for (const repo of existing.data || []) {
    const c = chosenFromRepo(repo);
    if (offered.has(c.key)) continue;
    offered.add(c.key);
    if (q && !`${repo.name} ${repo.remote_url}`.toLowerCase().includes(q)) continue;
    options.push({ group: 'Already in Ninjy', chosen: c, meta: [repo.remote_url, repo.default_branch].filter(Boolean).join(' · '), private: false, id: repo.repo_id });
  }
  const typedUrl = looksLikeRepoUrl(query) && query.trim() !== '' && /[/:]/.test(query) ? chosenFromUrl(query) : null;
  const groups: Array<{ title: string; items: Option[] }> = [];
  for (const o of options.slice(0, 60)) {
    let g = groups.find((x) => x.title === o.group);
    if (!g) { g = { title: o.group, items: [] }; groups.push(g); }
    g.items.push(o);
  }
  const manageUrl = status?.installations.find((i) => i.manageUrl)?.manageUrl || '';
  const connectHint = status?.configured && !status.installations.length;

  return <div className="flex flex-col gap-2" data-debug-id="project-form-repos">
    <div className="flex items-baseline justify-between gap-3">
      <Text as="span" role="label">Repositories</Text>
      <Text as="span" role="body-sm" tone="muted">Tasks branch from these and land back in them.</Text>
    </div>
    <div className="rounded-xl border border-border bg-bg-200">
      {value.map((repo, i) => (
        <div key={repo.key} className="flex items-center gap-3 border-b border-border px-4 py-3" data-debug-id={`project-form-repo-${repo.key}`}>
          <Icon name="git-branch" size="md" className="shrink-0 text-muted" />
          <div className="flex min-w-0 flex-1 flex-col">
            <Text as="span" role="body" className="font-medium">{repo.name}</Text>
            <Text as="span" role="code-sm" tone="muted" className="truncate">{repo.url}{repo.dest ? ` · into ${repo.dest}` : ''}</Text>
          </div>
          {repo.private ? <Badge tone="neutral">Private</Badge> : null}
          {i === 0
            ? <span className="inline-flex h-5 items-center rounded-md border border-accent px-2 text-label text-accent" data-debug-id="project-form-repo-primary">Primary</span>
            : <Button size="sm" variant="ghost" data-debug-id={`project-form-repo-make-primary-${repo.key}`} onClick={() => makePrimary(repo.key)}>Make primary</Button>}
          <Button size="sm" variant="ghost" aria-label={`Remove ${repo.name}`} data-debug-id={`project-form-repo-remove-${repo.key}`}
            leading={<Icon name="close" size="sm" />} onClick={() => toggle(repo)} />
        </div>
      ))}
      <div className="flex flex-col gap-2 px-4 py-3">
        <input
          type="search"
          value={query}
          onChange={(e) => { setQuery(e.target.value); setOpen(true); }}
          onFocus={() => setOpen(true)}
          onKeyDown={(e) => {
            if (e.key === 'Enter' && typedUrl) { e.preventDefault(); if (!chosen.has(typedUrl.key)) toggle(typedUrl); setQuery(''); }
            if (e.key === 'Escape') setOpen(false);
          }}
          placeholder={canList ? 'Search your GitHub repositories, or paste a URL' : 'Pick a repository, or paste its URL'}
          aria-label="Add a repository"
          role="combobox"
          aria-expanded={open}
          aria-controls="project-form-repo-options"
          data-debug-id="project-form-repo-search"
          className="h-9 w-full rounded-lg border border-border bg-bg-400 px-3 text-body text-ink placeholder:text-subtle focus:border-accent focus:outline-none"
        />
        {open ? (
          <div id="project-form-repo-options" role="listbox" aria-label="Repositories" className="max-h-80 overflow-y-auto rounded-xl border border-border bg-bg-200 py-1 shadow-pop" data-debug-id="project-form-repo-options">
            {typedUrl ? (
              <button type="button" role="option" aria-selected={chosen.has(typedUrl.key)} data-debug-id="project-form-repo-add-url"
                className="flex w-full items-center gap-2 px-3 py-2 text-left hover:bg-bg-300"
                onClick={() => { if (!chosen.has(typedUrl.key)) toggle(typedUrl); setQuery(''); }}>
                <Icon name="plus" size="sm" /><Text as="span" role="body">Add <span className="font-mono">{query.trim()}</span></Text>
              </button>
            ) : null}
            {canList && github === null ? <Text as="p" role="body-sm" tone="muted" className="px-3 py-2">Loading your GitHub repositories…</Text> : null}
            {groups.map((g) => (
              <div key={g.title}>
                <Text as="div" role="overline" className="px-3 pb-1 pt-2">{g.title}</Text>
                {g.items.map((o) => {
                  const added = chosen.has(o.chosen.key);
                  return <button key={o.id} type="button" role="option" aria-selected={added} data-debug-id={`project-form-repo-option-${o.id}`}
                    className="flex min-h-11 w-full items-center gap-3 px-3 py-1.5 text-left hover:bg-bg-300 md:min-h-9" onClick={() => toggle(o.chosen)}>
                    <span className="flex min-w-0 flex-1 flex-col">
                      <Text as="span" role="body">{o.chosen.name}</Text>
                      {o.meta ? <Text as="span" role="caption" tone="muted" className="truncate">{o.meta}</Text> : null}
                    </span>
                    {o.private ? <Badge tone="neutral">Private</Badge> : null}
                    {added ? <span className="inline-flex items-center gap-1 text-label text-success"><Icon name="check" size="sm" />Added</span> : null}
                  </button>;
                })}
              </div>
            ))}
            {!groups.length && !typedUrl && !(canList && github === null)
              ? <Text as="p" role="body-sm" tone="muted" className="px-3 py-2">{q ? 'No repository matches. Paste its URL to add it.' : 'No repositories yet. Paste a URL to add one.'}</Text>
              : null}
            <div className="mt-1 flex flex-wrap items-center gap-x-4 gap-y-1 border-t border-border px-3 pb-1 pt-2">
              {canList && manageUrl
                ? <Text as="span" role="body-sm" tone="muted">Missing one? <a href={manageUrl} target="_blank" rel="noopener noreferrer" data-debug-id="project-form-repo-manage">Choose which repositories Ninjy can see</a> on GitHub.</Text>
                : null}
              {connectHint
                ? <Text as="span" role="body-sm" tone="muted"><a href="#/settings/integrations" data-debug-id="project-form-repo-connect">Connect GitHub</a> to pick from your repositories.</Text>
                : null}
              {partial ? <Text as="span" role="body-sm" tone="muted">Some GitHub accounts could not be read.</Text> : null}
              {loadError ? <Text as="span" role="body-sm" tone="danger">{loadError}</Text> : null}
              <Button size="sm" variant="ghost" className="ml-auto" data-debug-id="project-form-repo-close" onClick={() => setOpen(false)}>Done</Button>
            </div>
          </div>
        ) : null}
      </div>
    </div>
    {error ? <Text as="p" role="body-sm" tone="danger" data-debug-id="project-form-repos-error">{error}</Text> : null}
    <Text as="p" role="body-sm" tone="muted">Each machine clones a repo the first time it's needed and works in a fresh worktree per task. Chats start in the primary repo.</Text>
  </div>;
}
