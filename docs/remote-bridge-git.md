# Git access for cloud bridges

A cloud (remote) bridge has no SSH keys and no stored Git credentials. When it works
on a task in a GitHub repository, it asks the hub for a short-lived token for **that one
repository**. The hub mints it through your GitHub App. This page covers the one change
the hub's operator makes, what that change lets the hub do, and the errors you may see.

## What the operator changes

The GitHub App from [SELF_HOSTING.md § 1.4b](../SELF_HOSTING.md#14b-github-connection-optional)
needs one more repository permission, plus its private key.

1. In GitHub, open the App's settings: **Permissions & events > Repository permissions**.
2. Set **Contents** to **Read and write**. Leave Pull requests and Metadata as they are.
3. Save. GitHub then asks **each account that installed the App** to accept the new
   permission: **Settings > Applications > Installed GitHub Apps > Configure > Review
   request**. Until an account accepts, the hub's requests for that account's repositories
   answer `app_permission_missing`.
4. On the hub, set `HEIMDALL_GITHUB_PRIVATE_KEY_FILE` (the App's private key). Without it,
   cloud bridges get `not_configured`.

Optional: `HEIMDALL_REMOTE_GIT_TOKEN_RATE` caps token requests per cloud bridge per hour.
The default is 60, and refused requests count too.

## What this lets the hub do

With Contents: Read and write, the hub can mint an installation token that can push to
any repository the App is installed on. The hub mints such a token **only** when all of
these hold:

- **The caller:** the request comes from **your cloud bridge**. Its bridge credential is
  valid and not revoked, the bridge is your remote bridge, and your cloud bridge
  record is active. Local bridges are refused; they use your own Git credentials as before.
- **The repository:** it is one of **your** Heimdall repositories, on github.com.
- **The work:** the bridge has **work for that repository right now**. That means either
  a task with a live work or review lease on that bridge, or a Done task whose merge into
  your branch is still pending from that bridge. A cloud bridge never gets a token
  just to browse.
- **Installation:** GitHub's installation for the repository is one **you** linked to Heimdall.
- **Push rights:** your own GitHub account has write, maintain or admin access to the
  repository.

Every token is narrowed **by GitHub** to that single repository, with
`contents: write` and nothing else. It expires after about an hour. The hub
returns it to the bridge once. It never stores the token, never logs it, and never
puts it in the cache that lists repositories for the New project page. The hub
records every request, minted or refused, in an audit table that has no token column.

With the token the hub also returns your GitHub login and account id. The bridge uses
them as the commit identity of its repository clones when none is configured:
`<login> <id+login@users.noreply.github.com>`. GitHub shows those commits as yours,
and your real email stays out of the history. Local bridges keep their own identity.
With uid separation the bridge writes the two keys through the uid helper, which
accepts `user.name` and `user.email` besides the origin and refuses every other key.

## Who can use the token (the threat model)

**Agents on a cloud bridge run with the bridge's trust.** Today there is no wall
between the bridge and the agents it runs, so an agent there can obtain the same token
the bridge can. Do not rely on the bridge to keep a token from its agents. The real
limits are the hub's:

- **One repository at a time.** It must be a repository with live work on that bridge
  (a work or review lease, or a pending merge) right now.
- **Narrow scope.** The token has `contents: write` only, enforced by GitHub, and
  expires after about an hour.
- **Rate and audit.** Requests per bridge are capped
  (`HEIMDALL_REMOTE_GIT_TOKEN_RATE`), and every request is recorded.

The token never goes to disk, to logs, into an agent's environment variables or
into the cloud bridge's saved state. It is held in the bridge's memory and passed
only to the single `git` process that needs it.

GitHub requires the App's separate **Workflows** permission for changes to
`.github/workflows/*`. Until that permission is accepted for the repository, a push that
changes a workflow file fails with "GitHub refused the workflow-file change: the Heimdall
GitHub App's Workflows permission is not accepted for this repository; accept it in
GitHub, then retry". After you accept it, the next push mints a fresh token (a token
GitHub rejected is dropped from the bridge's memory).

## How the cloud bridge uses the token

- **Only for work the hub gave it.** The bridge remembers each repository it was given
  work for (a task's lease, or the merge of a Done task) together with the hub's URL
  for it. Only that URL, rewritten to `https://github.com/<owner>/<name>.git` (an SSH
  URL such as `git@github.com:owner/repo.git` is rewritten too), ever gets the token.
  Nothing in a clone's own Git config picks the repository or the URL.
- **Clear errors before Git runs.** A repository that is not on github.com fails with
  "remote bridges support GitHub repositories only". The branch picker, refresh and
  doctor probes for a repository the bridge has no work for (for example after it
  restarted) fail with "a cloud bridge can reach this repo only while it has work for
  it", and the bridge does not ask the hub. The VCS push and pull buttons on a task
  worktree fail with "a cloud bridge reaches the remote only through task delivery":
  delivery pushes the task's work.
- **In memory, reused.** The bridge keeps each token in memory and reuses it until
  5 minutes before it expires, then asks again. A token GitHub rejects is dropped at
  once. A restart forgets it.
- **One Git process.** The token reaches Git only as an environment variable of the one
  `git` process that talks to GitHub, through a credential helper keyed to that exact
  URL. Git's command line never contains it. That process ignores your global and
  system Git config, drops every credential helper, proxy and SSH command the
  repository's config names, keeps TLS verification on and allows only HTTPS. (Other
  repository settings, such as a custom CA file, are not overridden; with uid
  separation the repository config is the bridge's own mirror's.) With agent uid separation it runs
  as the bridge's user in the bridge's own mirror of the repository; agents cannot
  read its environment or change its config. Without uid separation (agents share the
  bridge's user) it runs in the bridge's clone with the same overrides, but an agent
  there can still read the token (see above).
- **Local bridges are unchanged.** They run Git exactly as before, with your own
  credentials, and never ask the hub for a token.

## Errors

| Code | Meaning | What to do |
|---|---|---|
| `no_active_work` | The bridge has no live task or pending merge for this repository | Nothing: it gets a token when it has work there |
| `app_permission_missing` | The App lacks Contents: Read and write on your account | Accept the App's new permission in GitHub (step 3) |
| `not_installed`, `not_linked` | The App is not installed for this repository, or not by you | Install the App on the repository and connect GitHub in Settings |
| `no_push_permission` | Your GitHub account cannot push to the repository | Get write access on GitHub |
| `reconnect_github` | The hub does not know your GitHub login (connected before this feature) | Connect GitHub again in **Settings > Integrations** |
| `not_github` | The repository is not on github.com | Cloud bridges support GitHub repositories only |
| `repo_moved` | GitHub says the repository was renamed or moved | Update the repository in Heimdall |
| `not_configured` | The hub has no App private key | The operator sets `HEIMDALL_GITHUB_PRIVATE_KEY_FILE` |
| `repo_not_found` (404) | The repository is not one of yours in Heimdall | Check the task's repository |
| `github_unavailable` | GitHub could not be reached, or answered unexpectedly | Retry; the bridge retries on its next git call |
| `audit_failed` (500) | The hub could not record the request, so it discarded the token | Retry; tell the operator if it persists |
| 403, no code: "git tokens are for cloud bridges only" | A local bridge asked | Local bridges use your own Git credentials |
| 403, no code: "this cloud bridge is not active" | Your cloud bridge is turned off or must be set up again | Turn it on, or set it up again, in Settings |
| 401 | The bridge credential is missing, invalid or revoked | The bridge signs in again (or is set up again) |
| HTTP 429 | Too many requests from this bridge in the last hour | Retry later; see `HEIMDALL_REMOTE_GIT_TOKEN_RATE` |
