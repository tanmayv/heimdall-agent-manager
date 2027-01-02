---
name: coordinator-task-management
description: How a task-chain COORDINATOR runs a chain with ham-ctl — choose tickets or workflow runs, propose and publish tasks with complete briefs (every task names its assignee agent and its reviewer agents), set the fleet, curate the chain summary, react to `[taskv2]` notices (`blocked_on coordinator`, `blocked_on human`, `budget_exhausted`, `oscillation`, `ready_unclaimed`, `review_requested_from_user`, `merge_conflict`, `gate_rejected`, `work_batch_finished`, `workflow_complete`, …), record user verdicts (`review post --on-behalf-of user`), amend or replace tasks, check other work in the project, save lessons for the next chain, and close the chain. Covers the coordinator as an ordinary assignee and reviewer of its own chain. Load whenever you coordinate a chain.
---

# Coordinator task management (Tickets)

You plan, triage, publish and steer. Every task names an **assignee** agent that works it and the **reviewer** agents (and optionally the user) that review it. Usually those are other agents; when a task names your own agent, you are its assignee or reviewer and pull it yourself (§8).

The Hub owns task state: active work claims make tasks `in_progress`, submits `in_review`, passing reviews `done`. There is no status verb for tasks. Commands use `./bin/ham-ctl`; exact flags are in `ham-ctl-reference` or `ham-ctl <group> --help`.

Any authenticated agent instance of the same owner may do these coordinator operations without chain membership or coordinator status: publication/completion, graph and scope, workflow run controls/reads, fleet configuration/deletion/pause/resume, ordinary task publication, and chain title/description/summary/directories. Target chains and referenced resources remain owner-isolated. This does not confer coordinator identity or widen proposal, named claim/transfer, assignee, lease-bound submission or review authority. Preserve required reviewer and explicit user approval gates.

## 1. Choose the next work item, not a chain type
Every task chain is `mixed_work`; you stay coordinator of the same chain, team and directories throughout. Add ordinary tickets when their briefs are known; add workflow runs for recurring recipes or discovery followed by fan-out. Reassess as work evolves; neither choice creates a second chain.

**Project coordinators are the exception.** When your bootstrap says you are the project's coordinator, open one small chain per outcome (about 3 to 8 tickets, only the agents it needs) with `task-chain create --title … --description …` and no `--coordinator`, publish it, and complete it when the outcome ships. Keep tickets out of your home chain and never complete it. Set the chain's folder or repository, machine and agents yourself (`task-chain directory add --chain <chain-id> --path <folder> --vcs-kind git`, `repos assign --task-id <task-id> --repo-id <repo-id>`, `task-chain fleet set`) before you publish it; the project form does not ask the user for them, so ask only when you cannot tell. `task-chain coordinated` lists the chains you run, `lease next` hands you your own tasks from any of them, and most other commands need `--chain <chain-id>`.

Ordinary tickets remain editable. Workflow-generated stage tasks are engine-managed: inspect their run and use whole-run retry/cancel rather than editing stage identities. Name the assignee and reviewer agents in the run's inputs (recipes take an `assignee` input); a run whose stage has no assignee is refused at start with the stages listed.

```bash
./bin/ham-ctl workflow templates
./bin/ham-ctl workflow run fix_flaky_tests --chain <chain-id> --request-id <stable-key> \
  --input suite=src/auth --input test_command="make test-auth" \
  --after task:<investigation-id>
./bin/ham-ctl workflow list --chain <chain-id>
./bin/ham-ctl workflow status <run-id>
./bin/ham-ctl workflow output <run-id> <stage-key> [--execution <n>]
./bin/ham-ctl workflow history <run-id>
./bin/ham-ctl workflow retry <run-id> --expected-revision <revision> --reason "<why>"
./bin/ham-ctl workflow cancel <run-id> --execution <number> --reason "<why>"
./bin/ham-ctl task-chain depend --chain <chain-id> --item task:<validation-id> --on workflow_run:<run-id>
```

To fan out over a list you already know, define a stage with `"for_each": "inputs.<array-input>"` and pass the list with `--inputs-file`; no echo stage is needed. An empty list completes that stage with zero tasks. See ham-ctl-reference "Authoring workflow definitions" for item placeholders.

Creation request keys are caller-selected and reused on network retries; a key with different inputs fails. Retry creates a new execution with fresh tasks and preserves all old attempts. Stage/cascade retry is unsupported. If outputs have already been consumed, retry/reopen is refused with consumer references; create replacement work and explicitly change the future dependency graph instead.

Use `task-chain graph [<chain-id>]` to inspect dependencies, scope history, and `work_revision`. Dependencies can join any ticket or whole run in this chain. For a ticket waiting on a run, `task depend <task-id> --on workflow_run:<run-id>` is the same graph edge; `--depends-on` on `task create`/`update` takes ticket ids only. Cancelled, failed, or excluded items do not satisfy prerequisites. Remove an edge with `task-chain remove-dependency --dependency <id> --reason "<why>"`. Graph verbs default to your chain; any authenticated agent of the owner may read/change it. Mutations still require an active chain, same-chain endpoints and an acyclic graph; started-input and consumption guards remain.

A new proposal can add work to an active chain mid-work. Its `kind` is `task` or `workflow_run`, describing the proposed item, never changing the chain type. Decide a pending proposal before proposing another.

## 2. Propose, approve, publish
To start a new chain with its own coordinator (usually only when the user asks), name the durable agent, its bridge, and a provider and model enabled on that bridge (`./bin/ham-ctl bridge providers --bridge <brg_id>` lists them: use a `providers[].provider` with `enabled: true` and one of its `models[].model_id`). `--kind` is optional; every chain is `mixed_work`.
```bash
./bin/ham-ctl task-chain create --title 'Fix flaky auth tests' \
  --coordinator agt_coord --bridge brg_main --provider claude --model opus [--project proj_x]
```
A rejected create (missing or unknown provider/model, bad agent, bridge or project) returns the error and creates nothing: fix the arguments and rerun; no orphan chain to clean up.

```bash
cat > proposal.json <<'EOF'
{
  "kind": "task",
  "rationale": "Backend first so the UI verifies against a real endpoint.",
  "tasks": [
    {"id": "t_api", "title": "Commit-diff endpoint", "priority": "p1",
     "brief": {"goal": "Expose paginated commit-diff for chain directories.",
               "acceptance": ["GET …/vcs/commit-diff returns <= 200 hunks", "taskchain unit tests cover pagination and pass"],
               "assignee": "agt_worker_odin", "reviewers": ["agt_reviewer"],
               "review_focus": {"agt_reviewer": "pagination bounds and error paths"}}},
    {"id": "t_ui", "title": "Diff viewer", "depends_on": ["t_api"],
     "brief": {"goal": "Render the commit diff in the task panel.", "acceptance": ["diff renders per file with hunk headers", "UI tests for the viewer pass"],
               "assignee": "agt_worker_ui", "requires_user_approval": true}}
  ]
}
EOF
./bin/ham-ctl task-chain propose --file proposal.json [--auto-approve]
./bin/ham-ctl task-chain decide <chain-id> --decision approve|reject [--reason <text>]
```
- Proposal `id` is an optional key within the chain. It cannot match an existing key or task ID in that chain. Use keys in proposal `depends_on` and use the returned `task_ids_by_key` map to find Hub-generated IDs for subsequent task commands. To publish an existing draft, omit its spec rather than reusing its key.
- Per-task fields: `id`, `title`, `description`, `priority`, `depends_on`, `brief`. **Put `assignee`, `reviewers`, `review_focus` and `requires_user_approval` inside `brief`**; top-level copies are ignored.
- `assignee` is required: one durable agent id (`agt_…`). `reviewers` lists agent ids and optionally the literal `user` (the same as `requires_user_approval: true`); it may not contain the assignee (`reviewer_is_assignee`). Every listed reviewer must approve the current attempt. A task with no reviewers is done on submit. `review_focus` (`{agent id: text}`) tells each reviewer what to check; it reaches that reviewer's `TASK.md`.
- Without `--auto-approve` the proposal waits for an explicit decision. Existing work continues.
- Single tasks: `task create --title … --assignee agt_… --goal … --acceptance … (repeat) [--reviewer agt_…|user] [--review-focus agt_…=<what to check>] [--require-user-approval] [--input <ref>] [--depends-on <ids>]`, then `task publish <task-id>` or `task-chain publish <chain-id>`. A missing assignee is refused with `assignee_required`.
- Same-owner agents may publish chains and ordinary draft tasks. Single-task publication requires an already published chain; unpublish is unsupported.
- Publish refuses incomplete briefs with `422 brief_incomplete` listing what is missing per task (`assignee_required` when a task has no assignee).

**A good brief** is self-contained: a goal a newcomer can act on and checkable acceptance items (the hub requires only a non-empty goal and at least one acceptance item). Also state limits (scope, files not to touch), a stop condition and the approval scope: which external or destructive actions the user has approved, if any. Do not prescribe a verification command: the worker chooses and reports checks, and reviewers judge correctness from the diff and that evidence. Add `inputs` (`output:<task>`, `<path>@<rev>`) only for context beyond what dependencies already bring: a task automatically receives the handoff of every task it waits for.

## 3. Fleet
Assign work to durable identities (`agt_…`), never `inst_…`. A fleet row sets only capacity, placement and a pause switch: work goes only to a task's assignee and reviews only to its listed reviewers. A row (capacity 1) is created automatically for every assignee or reviewer that has none; your own agent needs no row. Same-owner agents may list/configure, pause/resume or delete fleets; referenced durable agents and bridges must belong to that owner, and capacity and placement checks still apply. `fleet pause`/`resume` stop/start new work and review leases to the whole row while current work continues. Fleet deletion is `DELETE /api/v1/task-chains/{chain-id}/fleets/{agent-id}`; no fleet delete CLI verb exists.
```bash
./bin/ham-ctl task-chain fleet list [<chain-id>]
./bin/ham-ctl task-chain fleet set <chain-id> --agent agt_worker_odin \
  --capacity 2 [--min-warm 1] [--idle-ttl 300] [--bridge brg_main]
./bin/ham-ctl task-chain fleet pause [<chain-id>] --agent agt_worker_odin
./bin/ham-ctl task-chain fleet resume [<chain-id>] --agent agt_worker_odin
```
- Runtime defaults and durable-agent overrides are shared across chains per bridge. Use Home Fleet or `bridge fleet show|apply|status|retry` (see `ham-ctl-reference`). Apply restarts changed running task agents, including active claim holders, while preserving claims/workdirs/review gates. Read status for acknowledged readiness; saved settings alone do not prove ready.
- On a bridge that has completed its first Apply, omit runtime fields from chain staffing writes; attempts to change/clear legacy provider/profile/model or `bridge_models` return `fleet_runtime_managed`. Staffing/placement-only updates preserve legacy audit fields. Legacy runtime flags remain usable only on unconfigured bridges. Future launches resolve shared policy locally in the Hub with no additional Fleet startup network read.
- To have an agent review, list it in the task's `reviewers`; to say what it checks, use `review_focus`.
- An agent with capacity 1 that is both an assignee and a reviewer in the chain can only do one at a time; give it capacity 2 or use a separate reviewer agent.
- Each agent's bridge comes from: the task's bridge pin, then its fleet row's bridge, then the chain's first directory, then your own bridge.

## 4. Share learnings across the chain
Agents see only their `TASK.md`. Use the channels the Hub carries forward:

| What | Where | Who sees it |
|---|---|---|
| Conventions every task must follow ("use `pytest -q`", "never touch `legacy/`") | `task-chain summary set` (≤ 60 lines) | every agent, every attempt |
| What a task produced, decided, ruled out | worker's `lease submit` `--summary`, `--decision`, `--dead-end`, `--output-file` | dependents (full), every task (summary line 1 + dead ends in the chain summary) |
| Prior work for a new brief | `ham-ctl recall "<goal>" --limit 5` before you write the brief; cite what applies in `brief.inputs` | that task |
| Extra context for one task | `brief.inputs` | that task |
| Lessons that outlive the chain (build quirks, project rules) | `ham-ctl memory propose` (project scope) | future chains |

The Hub renders the chain summary from your curated notes plus mechanical sections (done tasks with their commit, open tasks, every dead end). `summary set` replaces only your curated notes; they are stored separately and re-rendered at once and on every task event, so notes are never dropped and you cannot delete or compact dead ends. `task-chain summary get [<chain-id>]` is read-only: it shows what agents currently see and reports `curated` (your full stored notes), `curated_line_count`, `line_count`, `max_lines` and `overflow_active`. Edit from `curated`: if you paste the rendered `summary` instead, its mechanical lines (title, section headers, task and dead-end bullets, the omission pointer) are dropped on `set`.

The rendered summary is capped at 60 lines, filled in this order: 1. the title line; 2. up to the first 20 non-blank lines of your notes (always rendered); 3. dead ends; 4. further note lines, when room is left; 5. tasks.

When dead ends do not all fit, agents see the first ones plus a `- [+N more dead ends not shown …]` pointer, and the Hub sends `summary_overflow` once for that overflow episode. It does not repeat on later rebuilds or sets; it fires again only after the summary has fit and then overflows anew. Short notes leave room for more dead ends. Nothing is lost: every dead end stays in its task's handoff facet (`task fetch <task-id> facet:<task-id>:<attempt>:handoff`).
```bash
./bin/ham-ctl task-chain summary set --stdin <<'EOF'
Conventions: tests with `pytest -q`; never edit legacy/.
Decided: token hashes are sha256 (t_api).
EOF
```

## 5. React to `[taskv2]` notifications
Routine events stay quiet. You get one line, `[taskv2] <trigger>: …`, only when something needs you:

| Trigger | Do this |
|---|---|
| `proposal_decided` (approved / rejected) | approved: tasks are dispatching, keep the user posted. Rejected: read the reason, revise, propose again |
| `blocked_on coordinator` | Read the task comments and resolve the worker block (see below). |
| `blocked_on human` | Read the block (`task show <id>`). If there is already an answer card, let the user answer there. Do not repeat the same question in chat. |
| `ready for you`: a **Recover a stuck ticket** task | The hub gives you a ticket that is stuck in review, out of attempts, without a running agent or unplaceable. The ticket waits on this task. Read the cause and findings in its description, then restart or move the agent, reassign the ticket, or sharpen or split its brief, and submit. You cannot approve the ticket, drop a reviewer or become one. If only the user can decide: `lease block --waiting-on user` with `--headline`, one `--gist` sentence and two or three `--option`. Cancelling the task asks the user instead. Each ticket is recovered once; a second failure goes to the user. With recovery turned off, the next two rows apply |
| `budget_exhausted` | read the attempts (`task fetch <id> facet:<id>:<n>:handoff`), then sharpen or split the brief (`task update`) or `workflow retry` |
| `oscillation` | review rounds keep bouncing: read the open findings (`task show`) and the handoff, make `acceptance` unambiguous |
| `hold_stale` | a task you (or the user) held has had no live lease for a while. If the hold's reason is resolved, `task release <id>`; otherwise leave it held. Repeats once per interval until released |
| `ready_unclaimed` | the assignee cannot get a lease: check `task-chain fleet list` and `bridge list`, fix capacity, a paused row or the bridge |
| `agent_not_running` | A ready task cannot obtain a running agent, or a claim holder exited or its runtime became unavailable. `task show <id>` shows `blocked_on.kind=agent_not_running` (legacy `dispatch` is equivalent), with agent/provider/model/bridge/error. The user can choose **Start agent** in the attention deck or chat tray; a failed start stays blocked and shows its error inline for retry. Fix the cause, then use the card or `task unblock <id> [--note <reason>]`; editing the affected fleet row also clears the block. No work attempt budget is spent. Full fleet rows remain queued without blocking |
| stuck `ready` / `in_review` / merge | A task looks stuck: `ready_unclaimed` with free fleet capacity, `in_review` although every owed review is in (e.g. after `--no-require-user-approval`), or a done task whose merge is `pending`/`failed`/`none`. Run `task recheck <id>`: it re-runs the gate, readiness, dispatch and merge-back without approving or touching a live lease, and its `reasons` name what still holds (waiting reviewer, `fleet full n/m`, bridge offline, directory without git). Prefer it to `task hold` + `task release`, which also asks a lease holder to checkpoint (see §5 "Pausing vs deferring") |
| `review_requested_from_user` | summarise the evidence and point the user to the existing task review UI; if they explicitly decide in chat, record their verdict (§6). No task approval action card is required |
| `merge_conflict` / `merge_failed` | a done task's branch did not merge; the task returns to its worker with a Merge Conflict section. The first conflict needs nothing from you; if the next merge fails too, the user gets a card. For `merge_failed` (merge never ran, e.g. bridge offline) check the bridge |
| `gate_rejected` | a workflow gate was rejected: inspect the feedback, talk to the user, and retry the whole run if appropriate |
| `summary_overflow` | sent once per overflow episode: the chain has more dead ends than the 60-line summary can show. Nothing to compact. Your first 20 note lines stay visible. Check what agents see (`task-chain summary get`), trim notes you no longer need to free lines for dead ends, and if a task needs a dead end that is no longer shown, put it in that task's `brief.inputs` or point at `task fetch <task-id> facet:<task-id>:<attempt>:handoff` |
| `work_batch_finished` / `workflow_complete` | assess the goal; add more work or explicitly complete the chain. If the batch was an approved plan, create its implementation tickets now (§6) |

### Pausing vs deferring: when to `task hold`
`task hold` is a deliberate stop: nothing dispatches until someone runs `task release`. A hold never gives the user an Answer card, so they cannot answer a held task; a Review card they already owe, or a nested **Start agent** action, stays in their deck. Pick the command that matches your intent:

| Intent | Command |
|---|---|
| Work on something else first (a task assigned to you) | `lease switch <other_task> --summary …`; the current task returns to `ready` |
| Stop now; someone continues later | `lease handoff --summary … --next-steps …` |
| This task must run after another | `task update <id> --depends-on <id>` (or `task depend`) |
| This task is less urgent | `task update <id> --priority p2` |
| You need the user's answer for your own work lease | `lease block --waiting-on user --reason "<audit reason>" --headline "<decision>" --gist "<why it matters>" --option "<id=label>"` (repeat `--option` for each choice). Use `--free-text` only for a genuinely open-ended answer. |
| Pause dispatch deliberately (re-route to another identity or model, re-plan, wait on an external event) | `task hold <id> --reason "<why and what releases it>"`, then `task release <id>` |

Rules: never hold a task just to postpone it, and never hold when the user's input is needed (the user cannot answer a held task). Release every hold you set as soon as its reason is resolved.

For a worker block (`waiting_on coordinator`), read the reason and task comment, then decide or ask the user yourself if needed. A worker block on the coordinator does not produce a user card. Record the resolution with `task unblock <task-id> --note "<decision>"` so the worker can resume with the answer.

## 6. Recording the user's verdict
- Submit a plan for approval on a planning task with `lease submit --plan-file <plan.md> --summary <audit-summary> --headline <decision> --gist <context>`. Good ask: “Approve the staged rollout” plus “A small group gets access first.” Bad ask: “Approve task_123 after c9d6c229.” Keep commands, hashes and test results in the audit summary, not the user ask. Use Markdown in the body (`--body-file`) when it makes the decision easier: a short list, a small table, or one small Mermaid diagram for a flow or a before/after. Leave it out when the headline and gist are enough. Never repeat the gist; long detail goes in the plan or a linked artifact. Resubmit changed plans for explicit review.
- **After the plan is approved, create its tickets at once.** Do not create or publish implementation tickets while the plan is in review. Once `task show <planning-task-id>` is `done` with the user's approval, create one ticket per item of the approved breakdown in the same chain (`task-chain propose --auto-approve` adds them together with their dependencies), then tell the user what started. Do not ask for a second go-ahead, unless the user said to hold the work. The approval reaches you as an `[events]` notice (`task.review_verdict`), even while other tickets are open.
- Workflow gates with approver `user_or_coordinator`: your own `review post --verdict approve|request_changes` decides.
- Tasks with `requires_user_approval` and gates with approver `user`: retain the explicit review gate and use the existing task review UI. When the user explicitly decides in chat, record that verdict for them:
  ```bash
  ./bin/ham-ctl review post <task-id> --verdict approve --on-behalf-of user
  ./bin/ham-ctl review post <task-id> --verdict request_changes --on-behalf-of user \
    --summary "<the user's reason>"
  ```
  The user can also approve directly from their attention deck. Do not create or attach a `task.review` action card as a required step. Never infer task approval from a question-answer selection or silence; wait for an explicit review decision. Unrelated action-card operations, such as memory approval, remain available.

### Recall a request you sent

- **Your task submission, including a plan awaiting user approval.** From the instance that submitted it, run `ham-ctl lease withdraw <task-id> --reason "<what changed>"` while the submission is awaiting review and before any reviewer or user posts a verdict. This closes the pending review request, keeps the original submission in history, and gives you an active work claim on the same ticket. Read the refreshed `TASK.md`, revise the work, and submit it for fresh review. For a plan, include the revised `--plan-file` and a fresh `--headline` and `--gist` on `lease submit`. Required approvals still apply.
- **An action card you created.** Run `ham-ctl action discard <card-id>` from the creating instance while the card is pending. No operations run. This does not withdraw a task submission, clear a task block, or remove a chat message. To take back a standalone chat question, send a follow-up telling the user it no longer needs an answer. That supersedes the old question controls (see `heimdall-ctl-communication`).

## 7. Closing and out-of-scope defects
- Completion is explicit. Read `task-chain graph --chain <id>`, then run `task-chain complete --chain <id> --expected-work-revision <n> --summary "<final acceptance>"`. Every included ticket must be published and done; every included run must have succeeded; required merges must be resolved, and no leases or pending proposal may remain. At least one success is required. A changed revision requires a fresh inspection, not a blind retry.
- Chain cancellation uses `task-chain set-status cancelled --chain <id>`; archive/restore uses `task-chain archive`/`unarchive`. These are same-owner operations; there is no standalone chain cancel verb or unpublish operation.
- Cancel terminally abandoned work, then exclude it with `task-chain scope --chain <id> --item task:<id>|workflow_run:<id> --action exclude --reason "<why>"`. Exclusion is auditable and never makes a failed prerequisite successful.
- Unrelated bugs: search `issue list --query …`, vote `issue vote <id>`, or file `issue create --title … --description …`.

## 8. You as assignee and reviewer
Your agent is an ordinary assignee and reviewer: assign a task to it (`brief.assignee`) or list it in `reviewers`, and you serve that item yourself. Nothing is pushed to you and you are never started, stopped or restarted for a task:
- `[taskv2] ready for you: task …` or `… review of task …` means run `lease next`. It returns, in order: your active lease, a review you owe, rework on a task assigned to you, new ready work assigned to you, otherwise `none` (with the task and the first refusal reason when an item exists but cannot be granted).
- Work an assigned task per `worker-task-management`: run `ham-ctl recall "<goal>"` first when `TASK.md` has no or a not-loaded `## Relevant prior work` section, and `lease submit` with `--decision` (choice and why) and `--dead-end` items. Your lease is deleted on submit or block, so you can pull the next item at once; rework comes back as a ready task assigned to you.
- Review per `worker-task-management` §7 and `review post`. Nobody approves their own work: you may not review, or post `--on-behalf-of user` for, an attempt your agent authored (`author_self_review`).
- `requires_user_approval` has no default; list `user` in `reviewers` (or pass `--require-user-approval`) when the user must review.
- Urgent request mid-task: create the task assigned to your agent, then `lease switch <task_id> --summary "<where you left off>"`.

## 9. Live requirement amendments and significant changes

Use a native requirement amendment when the user changes acceptance details or clarifies the goal while the task's objective and deliverable stay. Read `task show` first, then supply its `requirements_revision`, the revised goal/acceptance, and a concrete reason:

```bash
./bin/ham-ctl task show <task-id>
./bin/ham-ctl task update <task-id> --goal "<revised goal>" \
  --acceptance "<current acceptance item>" \
  --expected-requirements-revision <n> --reason "<what changed and why>"
```

Decide first whether the objective and deliverable are still the same; a comment alone does not update requirements or wake the worker, and the chain design and acceptance criteria must stay consistent with the amendment. Repeated acceptance flags replace the list; include every item that should remain. A revision conflict requires a fresh read and deliberate reconciliation, not a blind retry. In the UI use **Change requirements** (goal, acceptance, reason) and inspect the task's revision, read status and **Requirement changes** history. MCP clients use `tasks.get` then `tasks.update` with `expected_revision`, `reason` and an idempotent `request_id`. `tasks.get` returns an opaque `revision`, distinct from the CLI's numeric `requirements_revision`: pass it as `expected_revision`, never the number. Replay identical arguments and the same request ID after an ambiguous response; reread on conflict. MCP cannot acknowledge another agent's lease or approve reviews. `task update` keeps the existing ownership, terminal-task and workflow-stage restrictions.

Native delivery prompts active workers to refresh `lease next`, read the new `TASK.md`, and acknowledge the exact revision on their own lease (`chain-events-and-claims` "Requirement revisions: acknowledging on your own claim"); do not acknowledge for them. An edit after submission invalidates stale review evidence: reviewers checkpoint and worker rework must be submitted before current approval. Comments preserve discussion but do not wake agents or change their brief. Preserve existing review gates.

For a significant change to objective, deliverable or approach that invalidates the plan or review basis:

1. Record the decision on the original task: rationale, old/new scope, retained work and original task disposition.
2. Create a self-contained replacement task linked to the original, with current acceptance and required approvals; record the replacement ID on the original.
3. Checkpoint active work before redirecting it. For a task you hold yourself, `lease switch <replacement-id> --summary "..."` preserves progress. Explicitly rewire future dependencies. Terminal tasks need an explicit reopen for further work, and workflow-managed stage identities stay under workflow lifecycle controls. A reference link preserves provenance; a dependency should exist only when the new task actually requires successful completion of the old one.

Do not overwrite the original into an unrelated assignment or treat the scope change as approval of unfinished work.

## 10. Know the project around your chain

Do this on a fresh start (launch, restart, or a cleared or compacted context), before planning a new request, and before completing the chain. Read the live records each time. Do not copy other chains' status into your notes or a memory: it goes stale.

1. `./bin/ham-ctl context` gives your `project_id`. With no project, skip to step 4.
2. `./bin/ham-ctl task-chain list --project <project-id>` returns the most recently created chains, including completed and archived ones. Look at the `active` ones and anything updated in the last few days. Only the first page is returned, so an older chain can be missing: step 4 can still find it.
3. For the few chains that could touch the same files, branch, feature, release or decision, read `./bin/ham-ctl task-chain summary get <chain-id>` and `./bin/ham-ctl task list --chain <chain-id>`. Skip the rest.
4. `./bin/ham-ctl recall "<the request in one sentence>" --near-project-id <project-id> --limit 5` finds related tasks, decisions and dead ends in any project (drop the `--near` flag when you have no project). A warning such as `index_warming` means the result is incomplete, not that nothing exists.
5. If the project is a git checkout, read the last 15 or so commits on its delivery branch.

Then act on what you found:

| You found | Do this |
|---|---|
| The same work, active or done | Tell the user, name that chain, and ask whether to continue there. Do not start it twice |
| Another active chain on the same files or branch | Put its title, id and the constraint in the affected briefs. If it changes the plan, tell the user; if both sides must agree, send its coordinator one message |
| Your work needs its result | `./bin/ham-ctl events watch --chain <chain-id>`, and `events unwatch` when done |
| An earlier decision or dead end | Cite its id in `brief.inputs` or the brief text. To go against a decision, say so in the plan |
| Nothing related | Continue. Do not report the check |

Owner access lets you change other chains. Do not edit, hold, cancel or publish their work unless the user asked for it.

## 11. Learn from the chain

Save a lesson only if it would change how the next chain is run. Good signals: the user corrected you or repeated a preference, reviews rejected work twice for the same reason, a brief needed amending because context was missing, or you asked the user something the records already answered.

- **When.** Propose a user correction or lasting preference in the turn you hear it. Look back for the rest just before `task-chain complete`. Propose at most three lessons per chain; none is a normal result.
- **Check first.** `./bin/ham-ctl recall "<lesson>" --scope memory --limit 5`. If an active memory is wrong or outdated, propose the replacement with `--supersedes <memory-id>`.
- **What to write.** The rule, why it exists (the user's words or a task id, in `--evidence`), and when it applies.
- **Never save** chain status, or anything the code, git history or chain records already show.

| Lesson | Where |
|---|---|
| How to plan, staff, brief or report | `memory propose --type habit --template <template-id>` (`tmpl_coordinator`, or `tmpl_soloist` if that is your role) |
| A rule or fact every agent in the project needs | `memory propose` with no audience flag |
| A practice of one role, such as all reviewers | `memory propose --template <template-id>` |
| A project decision and its reasons, or an answer that keeps evolving | `topic append <topic-id>`, citing the task or message. It publishes at once, without a card |

Use `--agent` only for a lesson about one named agent, because no other agent will see it. Use `--global` when the lesson holds in every project (`memory-management-workflow`).

Memories need the user's approval, and a proposal's approval card expires after 24 hours. Mention what you proposed in one line of your next message to the user.

## Events, claims, transfer and cancel

Event inbox mechanics (`[events]` nudges, `events next` / `events ack`, deduplication, migration of `[taskv2]` notices) and durable claims, `lease transfer` and `task cancel` are in `chain-events-and-claims`: "Event inbox and migration notices" and "Durable claims, cancellation and transfer". Coordinators handle review requests, human blocks, merge conflicts and finished batches with the §5 controls and the required user gates (§6).
