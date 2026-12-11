// GitHub connection for delivery (src/contracts/forge_wire.odin).
//
//   GET    /api/v1/forge/github                     -> GitHubStatus
//   POST   /api/v1/forge/github/connect {mode}      -> { url }  (send the browser there)
//   DELETE /api/v1/forge/github/installations/{id}  -> { unlinked }
//   GET    /api/v1/forge/github/repositories        -> GitHubRepositories (needs canListRepositories)
//
// GitHub returns the browser to /api/v1/forge/github/callback, which lands on
// #/settings/integrations?github=connected|none|failed|signin.

import { cookieJsonFetch, cookieMutation } from '../cookieFetch';

export type GitHubInstallation = {
  installationId: number;
  accountLogin: string;
  accountType: string;
  repositorySelection: string;
  manageUrl: string;
};

export type GitHubStatus = { configured: boolean; appSlug: string; installations: GitHubInstallation[]; canListRepositories: boolean };

export type GitHubRepository = {
  installationId: number;
  fullName: string;
  name: string;
  ownerLogin: string;
  ownerType: string;
  private: boolean;
  defaultBranch: string;
  cloneUrl: string;
  htmlUrl: string;
  pushedAt: string;
};

export type GitHubRepositories = { repositories: GitHubRepository[]; partial: boolean };

export type GitHubConnectResult = 'connected' | 'none' | 'failed' | 'signin';

function normalizeInstallation(raw: any): GitHubInstallation {
  return {
    installationId: Number(raw?.installation_id ?? 0),
    accountLogin: String(raw?.account_login ?? ''),
    accountType: String(raw?.account_type ?? ''),
    repositorySelection: String(raw?.repository_selection ?? ''),
    manageUrl: typeof raw?.manage_url === 'string' && raw.manage_url.startsWith('https://') ? raw.manage_url : '',
  };
}

export async function fetchGitHubStatus(): Promise<GitHubStatus> {
  const data = await cookieJsonFetch('/forge/github');
  return {
    configured: data?.configured === true,
    appSlug: String(data?.app_slug ?? ''),
    installations: Array.isArray(data?.installations) ? data.installations.map(normalizeInstallation).filter((i: GitHubInstallation) => i.installationId > 0) : [],
    canListRepositories: data?.can_list_repositories === true,
  };
}

/** authorize: sign in with GitHub (links installations you can see); install: add the app to more repos. */
export async function startGitHubConnect(mode: 'authorize' | 'install'): Promise<string> {
  const data = await cookieMutation('/forge/github/connect', 'POST', { mode });
  const url = String(data?.data?.url ?? data?.url ?? '');
  if (!url.startsWith('https://')) throw new Error('GitHub did not give a sign-in address');
  return url;
}

export async function unlinkGitHubInstallation(installationId: number): Promise<void> {
  await cookieMutation(`/forge/github/installations/${encodeURIComponent(String(installationId))}`, 'DELETE');
}

/** The ?github= outcome the callback put on the Settings route, if any. */
export function gitHubConnectResult(hash: string): GitHubConnectResult | null {
  const q = hash.indexOf('?');
  if (q < 0) return null;
  const value = new URLSearchParams(hash.slice(q + 1)).get('github');
  return value === 'connected' || value === 'none' || value === 'failed' || value === 'signin' ? value : null;
}

function normalizeRepository(raw: any): GitHubRepository | null {
  const cloneUrl = String(raw?.clone_url ?? '');
  const htmlUrl = String(raw?.html_url ?? '');
  const fullName = String(raw?.full_name ?? '');
  if (!cloneUrl.startsWith('https://') || !htmlUrl.startsWith('https://') || !fullName) return null;
  return {
    installationId: Number(raw?.installation_id ?? 0),
    fullName,
    name: String(raw?.name ?? fullName.split('/').pop() ?? ''),
    ownerLogin: String(raw?.owner_login ?? fullName.split('/')[0] ?? ''),
    ownerType: String(raw?.owner_type ?? ''),
    private: raw?.private === true,
    defaultBranch: String(raw?.default_branch ?? ''),
    cloneUrl,
    htmlUrl,
    pushedAt: String(raw?.pushed_at ?? ''),
  };
}

/** The repositories the user's linked GitHub installations can see. */
export async function fetchGitHubRepositories(): Promise<GitHubRepositories> {
  const data = await cookieJsonFetch('/forge/github/repositories');
  const list = Array.isArray(data?.repositories) ? data.repositories : [];
  return {
    repositories: list.map(normalizeRepository).filter((r: GitHubRepository | null): r is GitHubRepository => r !== null),
    partial: data?.partial === true,
  };
}
