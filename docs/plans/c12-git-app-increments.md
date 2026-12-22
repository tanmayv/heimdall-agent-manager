# C12 delivery plan: Git access for remote bridges via the GitHub App, in reviewed increments

*Chain `chain_18f24b0d15a4b5c8` · 2026-12-22 · plan task `task_18f386678d6d410b` · C12.1 `task_18f37eb251d40585` (C12 narrowed; was requirements rev 2), C12.2 `task_18f38667dfe018ac`, C12.3 `task_18f38668242c5722`, C12.4 `task_18f386687b3390d9` · REQ-CLD-12 as amended by the user on 2026-12-22 (GitHub App only, no pasted token) · each increment is verified by Spec Reviewer (Fable), following the user's increment approach.*

## 1. What C12 delivers
- **Hub:** `POST /api/v1/bridge/git-token`. Only the owner's **remote** bridge may call it. It mints a GitHub App installation token **narrowed to one repository** with `permissions: {contents: write}`, valid for about 1 h. The token is returned once, never stored or logged, and every mint is audited.
- **Bridge:** on a remote bridge, git's clone, fetch and push of the task repo authenticate through a credential helper fed by that endpoint. The token never reaches agent environments, logs, files or Cloudflare state.
- **Hub:** the first task of a new chain with no repo gets its project's primary repo.
- **Docs:** the owner must raise the App's *Contents* permission to *Read & write* in GitHub, and the docs say what that lets the hub do.
- **Unchanged:** local bridges keep host credentials. Non-GitHub repos on a remote bridge fail with a clear error.

## 2. Design facts from the code
The current C12 worktree is 15 commits behind `feat/sandboxed-agents`. C12.1 starts by merging feat, which brings in migrations 394–395, `bridges.kind` and `remote_bridges`.

- **Minting today** (`transport/http/forge_github_repos.odin:110-130`):
  - It signs an App JWT and calls `POST /app/installations/{id}/access_tokens` with **no body**, so the token gets every repo and permission of the installation. The header comment says the token is read-only; nothing enforces that.
  - Expiry is assumed, not parsed.
  - The in-memory `Forge_Token_Cache` is keyed by installation only, and serves the repo picker.
  - **Plan:** a separate mint proc that always sends a body. The narrowed token **never enters that cache**, and no cache of narrowed tokens exists on the hub.
- **Installations:** `forge_github_installations(owner_user_id, installation_id, account_login, …)` (migration 378). Which repos an installation covers is **not stored**.
  - **Plan:** resolve the repo's installation live with the App JWT (`GET /repos/{owner}/{name}/installation`). Accept it only if that `installation_id` is linked to the **same hub owner**.
- **Repos:** `repos(repo_id, owner_user_id, remote_url_norm, clone_url, …)` (migrations 366, 367). Lookups are owner-scoped (`dr_get_repo`). The GitHub owner and name come from `remote_url_norm` via `libvcs.normalize_repo_url`, as `forge_github_repo_for` does. A host other than `github.com` is refused (`not_github`).
- **Bridge auth:** `require_bridge_bearer` gives `{bridge_id, user_id}`; the precedent is `bridge_vault_unlock.odin`. "Remote" means `bridges.kind = 'remote'` **and** the owner's `remote_bridges` record names this `bridge_id` in an active state (`sleeping`, `starting`, `connected`, `draining`). Nothing reads `bridges.kind` yet, so C12.2 adds the accessor.
- **Bridge git** (`work_delivery_git.odin:38-66`):
  - `wd_git_process_run` runs git with hooks off and a scrubbed env. Inherited `GIT_*` and `HEIMDALL_*` are removed, but the user's global git config still applies.
  - Call sites: clone (`delivery_workspace.odin:400`), fetch (`:333`, `taskv2_work_base.odin:63`), push (`delivery_workspace.odin:592`).
  - No credential helper exists today. Hub calls follow `sandbox_access_hub_post`: bearer snapshot, then `bridge_http_request_retry`.
- **Default repo:** the trigger `task_inherit_chain_repo` (`367_repo_clone_url.sql:9-18`) copies the previous task's repo, so the **first** task of a chain gets none. A chain's project is its coordinator's project. `project_primary_repo` (`agent_service.odin:2009`) is used only on launch paths today.

## 3. Key decisions (for review)
1. **The narrowing is enforced by GitHub, not by us.** Every bridge mint sends `{"repositories": ["<name>"], "permissions": {"contents": "write"}}`.
   - If the App lacks Contents write, GitHub returns 422. The endpoint then answers **409 `app_permission_missing`** with a message telling the owner to accept the App's new permission. The bridge surfaces that message in the task's delivery error.
   - `expires_at` is parsed from GitHub's response and returned to the bridge unchanged.
2. **Ownership and coverage, all on the hub:**
   - The repo id from the bridge must be in the bridge owner's `repos`.
   - Its URL must be on github.com.
   - GitHub's installation for that repo must be linked to the same owner.
   - The bridge supplies only a `repo_id`, never a URL or name.
3. **Audit:** migration 396 adds `forge_git_token_mints(id, owner_user_id, bridge_id, repo_id, installation_id, outcome, reason, created_at)`, with no token column.
   - One row per request: minted, or refused with a reason.
   - The row is written **before** the token is returned. If the insert fails, the request fails closed (500) and the token is discarded. That is the C11.4 rule.
4. **Bridge credential path.** For each git invocation on a remote bridge only, the bridge runs git with:
   - `-c credential.helper=` to clear inherited helpers;
   - `-c credential.https://github.com.helper=!ham-bridge-git-credential`, a tiny script baked into the image that prints `username=x-access-token` and `password=$HEIMDALL_GIT_TOKEN`;
   - `-c credential.useHttpPath=true`;
   - `-c url.https://github.com/.insteadOf=git@github.com:`.

   `HEIMDALL_GIT_TOKEN` is set **only in that git child's env**. Agents never see it, because agent envs are built separately and strip `HEIMDALL_*`. It is never written to disk.

   The bridge caches the token in memory per repo until 5 min before `expires_at`.

   - **Considered and rejected for now:** a helper that calls back into the bridge over a local socket with a one-time nonce. It keeps the token out of the git child's env, but it is more moving parts. The git child is the bridge's own process with hooks disabled, and the bridge's own clone config.
   - **Reviewer question:** is env-to-git-child acceptable, or should C12.3 use the socket helper?
5. **Local bridges are unchanged:** no helper flags, host credentials. On a remote bridge, a non-GitHub repo fails before any git call with "remote bridges support GitHub repositories only".

## 4. Increments

| # | Task | Scope (files) | Tests (named) | Out of scope · stop |
|---|---|---|---|---|
| **1** | **C12.1 Hub: narrowed mint + audit** (this task, narrowed) | Merge feat. `forge_github_repos.odin`: `forge_github_repo_token(owner, repo_id)` → resolve the repo (owner-scoped), check github.com, `GET /repos/{o}/{n}/installation`, check the installation is linked to the owner, mint with the body from §3.1, parse `expires_at`. `Forge_GitHub_Api` seam gets `repo_installation` and `repo_token`. Migration 396 `forge_git_token_mints` (registered in all 3 places) and its repo. | `narrowed mint sends repositories and contents write` · `foreign repo refused` · `non-GitHub repo refused` · `installation linked to another owner refused` · `uncovered repo refused` · `422 maps to app_permission_missing` · `expires_at parsed` · `narrowed token never enters the picker cache` · `audit row per mint and refusal, no token column` · `audit insert failure fails closed` · `token absent from logs` (captured logger) | No HTTP route (C12.2). Stop and ask if GitHub refuses `repositories` together with `permissions` for this App type. |
| 2 | **C12.2 Hub: `/api/v1/bridge/git-token` + docs** | Handler and route (bridge bearer → not revoked → `bridges.kind = remote` and the active `remote_bridges` record names this bridge → plan check → C12.1). Body `{repo_id}` → `{token, expires_at}`. Adds `kind` to the bridge read. Docs: `docs/remote-bridge-git.md` (the App permission change, what it grants the hub, errors), linked from `SELF_HOSTING.md`. | `remote bridge gets a token` · `local bridge 403` · `revoked bridge 401` · `another owner's repo 404` · `disabled or needs_reenroll record 403` · `unauthenticated 401` · `response has only token and expires_at` · `token not in hub logs` | Bridge side (C12.3) |
| 3 | **C12.3 Bridge: credential helper** | `src/bridge`: a remote-bridge git credential path in `wd_git_process_run` callers (clone, fetch, push) per §3.4. In-memory token cache. Helper script in the image (`scripts/` because `deploy/` is dockerignored). Clear errors for `not_github` and `app_permission_missing`. Local bridges unchanged. | `clone and push through the helper against a local smart-HTTP git server that requires the token` · `token not in agent env, bridge logs or any file under the bridge dirs` · `cache reused until 5 min before expiry, then refetched` · `local bridge runs git without helper flags` · `non-GitHub repo fails before git runs` · `ssh github URL rewritten to https` | C3 owns the image build. Stop and ask if the git child env proves reachable from agents. |
| 4 | **C12.4 Hub: default repo for a chain's first task** | `taskchain_service` create path: if `repo_id = ''` and the chain has no repo task yet, use `project_primary_repo` of the chain's coordinator project. An explicit repo still wins; the trigger still applies to later tasks. | `first task of a repo-only project's new chain gets the primary repo` · `explicit repo wins` · `second task inherits as before` · `project without repos leaves it empty` | — |

**Dependencies:** this plan's approval → C12.1 (held by me; the graph refuses a new edge on started work) → C12.2 → C12.3. C12.4 is independent, after C12.1's feat merge. C10 depends on C12.3 and C12.4. C12.3's real-container check comes with C3/C7.2.

## 5. Review, approvals, risks
- C12.1 keeps C12's reviewers (you and Spec Reviewer). C12.2–C12.4 are reviewed by Spec Reviewer (Fable).
- **The user's manual step:** before C10 the owner raises the App's Contents permission to Read & write, and accepts it on each installation. I will remind you when C12.3 is ready.
- **Risk: the hub's power.** The hub holds the App key, so it can mint write tokens for any repo the App is installed on. This is the trade-off you accepted for option B. C12 narrows each token to one repo and audits every mint; the docs state it plainly.
- **Risk: GitHub API limits.** One installation lookup per mint, at most about one mint per repo per hour per bridge thanks to the bridge cache. Well within App limits.
