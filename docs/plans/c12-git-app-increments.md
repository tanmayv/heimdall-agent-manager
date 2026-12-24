# C12 delivery plan: Git access for remote bridges via the GitHub App, in reviewed increments

*Chain `chain_18f24b0d15a4b5c8` · 2026-12-22 · **rev 3** · plan task `task_18f386678d6d410b` · C12.1 `task_18f37eb251d40585` (C12 narrowed; was requirements rev 2), C12.2 `task_18f38667dfe018ac`, C12.3 `task_18f38668242c5722`, C12.4 `task_18f386687b3390d9` · REQ-CLD-12 as amended by the user on 2026-12-22 (GitHub App only, no pasted token) · each increment is verified by Spec Reviewer (Fable), following the user's increment approach.*

**Rev 2** answers Spec Reviewer round 1: an explicit threat model (§1.1); the mint bound to a repo with a live task on the calling bridge, plus a rate limit; a push-permission check; every origin-touching git call behind one wrapper; workflow files; hardened git calls; stop conditions; dest_ref; an inline helper with no image coupling.

**Rev 3** answers round 2: the authorised set now covers the merge push, which happens after a task is Done; the no-task UI calls are defined; the rate limit is sized and configurable; a stale bullet is removed.

## 1. What C12 delivers
- **Hub:** `POST /api/v1/bridge/git-token`. Only the owner's **remote** bridge may call it. It mints a GitHub App installation token **narrowed to one repository** with `permissions: {contents: write}`, valid for about 1 h. The token is returned once, never stored or logged, and every mint is audited.
- **Bridge:** on a remote bridge, every git call that contacts the task repo's remote authenticates through a credential helper fed by that endpoint. The token is never put in agent environments, logs, files or Cloudflare state (§1.1 says what that does and does not protect against).
- **Hub:** the first task of a new chain with no repo gets its project's primary repo.
- **Docs:** the owner must raise the App's *Contents* permission to *Read & write* in GitHub, and the docs say what that lets the hub do.
- **Unchanged:** local bridges keep host credentials. Non-GitHub repos on a remote bridge fail with a clear error.

### 1.1 Threat model (remote bridges)
- **Today, agents on a remote bridge share the bridge's trust.** The C0 image runs the bridge and its agents as one user (`docs/spikes/cloud-c0/image-bridge/Dockerfile:15-16`, since removed from the tree; see git history at `0b3302289`), and agent worktrees share the bare clone as their git dir.
  - A hostile or prompt-injected agent can therefore read the bridge's token file and call the hub as the bridge. It can also read `/proc/<pid>/environ` of a git child, or plant config in the shared clone.
  - **No helper design closes this.** The real limits are on the hub: what a bridge may mint at all, and for how long.
- **What C12 guarantees:**
  1. A token covers **one repo**, and only a repo with a **live task leased on the calling bridge** (§3.2).
  2. It has **contents:write only**, lasts about 1 h, and every mint is audited and rate-limited.
  3. The **owner must have push rights** on GitHub (§3.2).
  4. The token is never written to disk, logs, agent env or Cloudflare state.
  5. The git calls are hardened against planted config (§3.4). This protects against accidental leakage and config tricks, **not** against an agent that already runs as the bridge's user.
- **Recommended follow-up (C3, recorded on C3):** run agents under a separate uid from the bridge on the remote image. The bridge's token file and its git children would then not be readable by agents. With that in place, the §3.4 hardening becomes a real boundary.
- The docs (C12.2) state this plainly.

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
- **Every origin-touching git call** on the bridge (all must authenticate on a remote bridge):
  - clone: `delivery_workspace.odin:400`
  - fetch: `delivery_workspace.odin:333`; `taskv2_work_base.odin:63`; `delivery_query.odin:408`, `:502`
  - ls-remote: `taskv2_work_base.odin:19`; `delivery_query.odin:398` (by URL), `:602`
  - push: `delivery_workspace.odin:592` (merge push); `delivery_query.odin:656` (`--dry-run`); `vcs_git.odin:422` (the UI VCS push/pull, separate runner)
  - There is **no WIP push** in the bridge today. The drain-time WIP push named in C12's brief is new code in **C3**, and it must use the same wrapper.
- **Bridge git** (`work_delivery_git.odin:38-66`):
  - `wd_git_process_run` runs git with hooks off and a scrubbed env. Inherited `GIT_*` and `HEIMDALL_*` are removed, but the user's global git config still applies.
  - No credential helper exists today. Hub calls follow `sandbox_access_hub_post`: bearer snapshot, then `bridge_http_request_retry`.
- **Default repo:** the trigger `task_inherit_chain_repo` (`367_repo_clone_url.sql:9-18`) copies the previous task's repo, so the **first** task of a chain gets none. A chain's project is its coordinator's project. `project_primary_repo` (`agent_service.odin:2009`) is used only on launch paths today.

## 3. Key decisions (for review)
1. **The narrowing is enforced by GitHub, not by us.** Every bridge mint sends `{"repositories": ["<name>"], "permissions": {"contents": "write"}}`.
   - If the App lacks Contents write, GitHub returns 422. The endpoint then answers **409 `app_permission_missing`** with a message telling the owner to accept the App's new permission. The bridge surfaces that message in the task's delivery error.
   - `expires_at` is parsed from GitHub's response and returned to the bridge unchanged.
2. **What a bridge may mint, all decided on the hub:**
   - The bridge sends only a `repo_id`.
   - **The authorised set.** The repo must be the `repo_id` of a task of this owner that is either:
     - **(a)** holding a **live work or review lease whose `bridge_id` is the calling bridge** (`task_leases`, migration 090); or
     - **(b)** **Done with its merge pending for this bridge**. The hub merges and pushes a repo task only after it is Done (`taskv2/merge.odin:18-20, 56, 271, 332`). The bridge pushes in `delivery_merge` (`delivery_workspace.odin:525, 592`), and `requeue_pending_merges` re-runs it on hello (`merge.odin:395`). Pending is the task's merge status `pending` with the queued merge effect's `bridge_id` equal to the calling bridge. Once the merge has landed, the task leaves the set.
   - Anything else is refused (`no_active_work`).
   - **Calls with no task, on a remote bridge:** the UI delivery probes and dry-run push (`delivery_query.odin:398/408/502/602/656`) and the UI VCS push/pull (`vcs_git.odin:422`).
     - They get a token only when (a) holds for the repo, for example a VCS push from a worktree of a task that is still leased.
     - Otherwise the bridge does not ask the hub. It answers with a clear error: "a cloud bridge can reach this repo only while it has work for it".
     - This is deliberate: a token is never minted just to browse.
   - Its URL must be on github.com, and GitHub's installation for it must be linked to the same owner.
   - **Push permission.** Being able to see an installation (org installations included) is not the right to push. The hub checks `GET /repos/{o}/{n}/collaborators/{login}/permission` with the installation token and requires `write`, `maintain` or `admin`.
     - The login is the owner's GitHub login. C12.1 stores it at GitHub connect: `GET /user` with the user token, which is used once and never stored, as today. A migration adds `forge_github_users(owner_user_id, github_user_id, login)`.
     - An owner connected before C12 gets `reconnect_github` until they connect again.
   - **Rate limit:** a config value, `HEIMDALL_REMOTE_GIT_TOKEN_RATE` (default **60** requests per bridge per hour, counting refusals).
     - Expected worst case: a short-lived bridge loses its in-memory cache on every wake, so it re-mints once per repo per wake. With up to 6 wakes per hour (a 10-minute idle stop) and up to 5 repos with active work, that is 30 per hour. Refused UI probes never reach the hub (above).
     - Beyond the limit the endpoint answers 429, and those requests are counted in a metric, not written as audit rows, so a looping caller cannot grow the table.
3. **Audit:** migration 396 adds `forge_git_token_mints(id, owner_user_id, bridge_id, repo_id, installation_id, outcome, reason, created_at)`, with no token column.
   - One row per request: minted, or refused with a reason.
   - The row is written **before** the token is returned. If the insert fails, the request fails closed (500) and the token is discarded. That is the C11.4 rule.
4. **Bridge credential path (remote bridges only).** One wrapper, `wd_git_remote(g, repo, args, timeout)`, runs every origin-touching call in §2. It is the only place that adds credentials. Each call:
   - Uses the hub-supplied URL `https://github.com/<owner>/<name>.git` **explicitly** instead of `origin`. Clone, fetch, push and ls-remote all accept a URL.
   - Refuses to add the token unless that URL is exactly the repo's github.com URL.
   - Runs git with `GIT_CONFIG_GLOBAL=/dev/null` and `GIT_CONFIG_NOSYSTEM=1`.
   - Passes `-c credential.helper=` (clears inherited helpers), then the **inline** helper `-c 'credential.https://github.com.helper=!f() { echo username=x-access-token; echo "password=$HEIMDALL_GIT_TOKEN"; }; f'`. There is no script in the image, so no coupling to C3's image build.
   - Also passes `-c credential.useHttpPath=true`, `-c http.proxy=`, `-c http.sslVerify=true`, `-c core.sshCommand=`, `-c protocol.allow=never`, `-c protocol.https.allow=always`, and `-c url.https://github.com/.insteadOf=git@github.com:` / `ssh://git@github.com/`.
   - `HEIMDALL_GIT_TOKEN` is set **only** in that git child's env. `bridge_app_env` keeps it only because it is passed as an explicit extra; a named test covers this.
   - The bridge caches the token in memory per repo until 5 min before `expires_at`.
   - A local `url.<x>.insteadOf` can still rewrite the explicit URL to another host. The helper is keyed to `https://github.com` exactly, so the token is then simply not offered. A test proves it.
5. **Workflow files:** a token with only contents:write cannot push commits that change `.github/workflows/*`; GitHub requires `workflows:write`.
   - **Default: contents only** (least privilege). C12.3 maps GitHub's rejection to a clear delivery error, "this change touches GitHub workflow files, which a cloud bridge cannot push", with a named test and a docs line.
   - Widening the App and the mint to `workflows: write` is a separate user decision. It is not taken here.
6. **Local bridges are unchanged:** no helper flags, host credentials. On a remote bridge, a non-GitHub repo fails before any git call with "remote bridges support GitHub repositories only".

## 4. Increments

| # | Task | Scope (files) | Tests (named) | Out of scope · stop |
|---|---|---|---|---|
| **1** | **C12.1 Hub: narrowed mint + audit** (this task, narrowed) | Merge feat. `forge_github_repos.odin`: `forge_github_repo_token(owner, repo_id)` → resolve the repo (owner-scoped), check github.com, `GET /repos/{o}/{n}/installation`, check the installation is linked to the owner, mint with the body from §3.1, parse `expires_at`. `Forge_GitHub_Api` seam gets `repo_installation` and `repo_token`. Migration 396 `forge_git_token_mints` and `forge_github_users` (registered in all 3 places), their repos, and the login capture at GitHub connect. | `narrowed mint sends repositories and contents write` · `foreign repo refused` · `read-only collaborator refused` · `owner without a stored login gets reconnect_github` · `connect stores the GitHub login, never the user token` · `non-GitHub repo refused` · `installation linked to another owner refused` · `uncovered repo refused` · `422 maps to app_permission_missing` · `expires_at parsed` · `narrowed token never enters the picker cache` · `audit row per mint and refusal, no token column` · `audit insert failure fails closed` · `token absent from logs` (captured logger) | No HTTP route (C12.2). Stop and ask if GitHub refuses `repositories` together with `permissions` for this App type. |
| 2 | **C12.2 Hub: `/api/v1/bridge/git-token` + docs** | Handler and route: bridge bearer → not revoked → `bridges.kind = remote` and the active `remote_bridges` record names this bridge → plan check → **the authorised set (§3.2: (a) a live work or review lease on this bridge, or (b) a Done task whose merge is pending for this bridge)** → rate limit → C12.1. Body `{repo_id}` → `{token, expires_at}`. Adds `kind` to the bridge read. Docs: `docs/remote-bridge-git.md` (the App permission change, what it grants the hub, errors), linked from `SELF_HOSTING.md`. | `remote bridge gets a token` · `local bridge 403` · `revoked bridge 401` · `another owner's repo 404` · `repo with no active task on this bridge refused` · `work lease on this bridge gets a token` · `review lease on this bridge gets a token` · `lease on another bridge refused` · `Done task with a pending merge on this bridge gets a token` · `Done task whose merge already landed is refused` · `request over the configured limit gets 429 and adds no audit row` · `disabled or needs_reenroll record 403` · `unauthenticated 401` · `response has only token and expires_at` · `token not in hub logs` | Bridge side (C12.3). Stop and ask if "remote" cannot be decided from `bridges.kind` plus the record at request time (for example while `starting`). |
| 3 | **C12.3 Bridge: credential helper** | `src/bridge`: the `wd_git_remote` wrapper (§3.4), and every call site in §2 moved onto it, including `vcs_git.odin:422`. In-memory token cache. Clear errors for `not_github`, `app_permission_missing`, `reconnect_github` and workflow-file rejections. Local bridges unchanged. | `clone and push through the helper against a local smart-HTTP git server that requires the token` · `token not in agent env, bridge logs or any file under the bridge dirs` · `cache reused until 5 min before expiry, then refetched` · `local bridge runs git without helper flags` · `non-GitHub repo fails before git runs` · `ssh github URL rewritten to https` · `hostile clone config (core.sshCommand, URL-keyed credential helper, insteadOf to another host, http.proxy) never receives the token` · `token survives bridge_app_env only as an explicit extra` · `workflow-file push rejection gives the clear error` · `merge push after the task is Done authenticates` · `UI probe with no active work fails with the clear error and never calls the hub` · `no origin-touching git call bypasses wd_git_remote` (a source scan of `src/bridge` for clone/fetch/push/ls-remote outside the wrapper) | The drain-time WIP push is C3's, on this wrapper. Agent uid separation is C3's (§1.1). Stop and ask if a hostile-config test cannot be made to pass with `-c` overrides alone. |
| 4 | **C12.4 Hub: default repo for a chain's first task** | `taskchain_service` create path: if `repo_id = ''` and the chain has no repo task yet, use `project_primary_repo` of the chain's coordinator project, with **`dest_ref` = that repo's `default_branch`** (as the trigger copies both). An explicit repo still wins; the trigger still applies to later tasks. | `first task of a repo-only project's new chain gets the primary repo and its default branch as dest_ref` · `explicit repo wins` · `second task inherits as before` · `project without repos leaves it empty` | Stop and ask if a chain's project is ambiguous (a coordinator without a project), or if task create paths bypass `taskchain_service`. |

**Dependencies:** this plan's approval → C12.1 (held by me; the graph refuses a new edge on started work) → C12.2 → C12.3. C12.4 is independent, after C12.1's feat merge. C10 depends on C12.3 and C12.4. C12.3's real-container check comes with C3/C7.2.

## 5. Review, approvals, risks
- C12.1 keeps C12's reviewers (you and Spec Reviewer). C12.2–C12.4 are reviewed by Spec Reviewer (Fable).
- **The user's manual step:** before C10 the owner raises the App's Contents permission to Read & write, and accepts it on each installation. I will remind you when C12.3 is ready.
- **Risk: agents on a remote bridge share its trust** (§1.1). This is bounded by the hub-side limits (one repo with an active task, contents only, about 1 h, rate limit, audit). Agent uid separation is recommended to C3.
- **Risk: the hub's power.** The hub holds the App key, so it can mint write tokens for any repo the App is installed on. This is the trade-off you accepted for option B. C12 narrows each token to one repo and audits every mint; the docs state it plainly.
- **Risk: GitHub API limits.** One installation lookup per mint, at most about one mint per repo per hour per bridge thanks to the bridge cache. Well within App limits.
