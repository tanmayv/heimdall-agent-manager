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

A contents-only token cannot push changes to `.github/workflows/*`. GitHub requires a
separate permission for that, and this hub does not ask for it.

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
| HTTP 429 | Too many requests from this bridge in the last hour | Retry later; see `HEIMDALL_REMOTE_GIT_TOKEN_RATE` |
