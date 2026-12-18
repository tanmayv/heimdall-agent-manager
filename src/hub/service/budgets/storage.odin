package budgets

import "core:fmt"
import "core:time"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import budget "odin_test:lib/budget"
import metrics "odin_test:lib/metrics"

// Storage quotas (design Q0 section 8.5).
//
// Metering: triggers on every counted table keep account_usage exact in the same
// statement as the write (migration budgets_002_account_usage.sql), so no writer
// can skip the total. Artifacts are checked before they are stored:
// content.create_artifact passes storage_artifacts_check to the repository,
// which reads the total and writes the row under one hold of the database lock.
// Artifact versions (artifacts_001_versions.sql) count too: storage.artifacts =
// every head payload (artifacts.size_bytes) + every older payload stored once
// per (owner, content hash) in artifact_blobs. content.create_artifact_version
// and content.rollback_artifact pass the same check; the repository checks the
// exact total after the write, so a rollback or identical upload that stores
// nothing new is never refused. The reconcile below sums both tables
// (USAGE_COUNTED_TABLES).
// storage.content is measured and shown, never checked: users cannot delete
// messages, comments or memories yet (decision 11).
//
// Reconcile: an hourly job recomputes every user's artifact total (content
// daily, it is a heavier scan), corrects it and counts each correction in
// heimdall_usage_reconcile_drift_total{resource}. Drift means a writer was
// missed. A user never counted before is backfilled, which is not drift.
//
// Nothing is ever deleted at the limit: reading, listing, downloading and
// deleting always work; only a write that grows an artifact is refused.

USAGE_BATCH_ROWS :: 200
USAGE_BATCH_PAUSE :: 250 * time.Millisecond
USAGE_MAX_BATCHES :: 1000 // 200,000 users per run; the next run starts over
USAGE_RUN_INTERVAL :: 1 * time.Hour
USAGE_CONTENT_EVERY :: 24 // runs: content is reconciled daily
USAGE_START_DELAY :: 2 * time.Minute

Usage_Reconciler :: struct {
	repo:  ^iface.Usage_Repository,
	clock: ^platform.Clock,
	drift: [2]^metrics.Series, // artifacts, content
	// Test seams; zero values mean the constants above / time.sleep.
	sleep:      proc(d: time.Duration),
	batch_rows: int,
}

Usage_Run :: struct {
	resource:    string,
	batches:     int,
	users:       int,
	backfilled:  int,
	drifted:     int,
	drift_bytes: i64,
	total_bytes: i64,
	max_bytes:   i64,
	complete:    bool,
	failed:      bool,
	error:       domain.Domain_Error,
}

usage_metrics_init :: proc(w: ^Usage_Reconciler, mreg: ^metrics.Registry) {
	if w == nil || mreg == nil do return
	f := metrics.new_counter(mreg, "heimdall_usage_reconcile_drift_total",
		"Storage totals the reconcile job had to correct (a writer of counted data missed the total). Should stay at zero.", {"resource"})
	w.drift[0] = metrics.with(f, iface.USAGE_STORAGE_ARTIFACTS)
	w.drift[1] = metrics.with(f, iface.USAGE_STORAGE_CONTENT)
}

// usage_reconcile_run recomputes one resource for every user, a batch at a time
// with the lock released between batches.
usage_reconcile_run :: proc(w: ^Usage_Reconciler, resource: string) -> Usage_Run {
	run := Usage_Run{resource = resource}
	if w == nil || w.repo == nil do return run
	rows := w.batch_rows if w.batch_rows > 0 else USAGE_BATCH_ROWS
	after := ""
	for batch in 0 ..< USAGE_MAX_BATCHES {
		if batch > 0 {
			if w.sleep != nil do w.sleep(USAGE_BATCH_PAUSE)
			else do time.sleep(USAGE_BATCH_PAUSE)
		}
		now := platform.clock_now(w.clock) if w.clock != nil else ""
		out, err := iface.usage_reconcile_batch(w.repo, resource, after, rows, now)
		if err.code != .None {
			run.failed, run.error = true, err
			break
		}
		run.batches += 1
		run.users += out.users
		run.backfilled += out.backfilled
		run.drifted += out.drifted
		run.drift_bytes += out.drift_bytes
		run.total_bytes += out.total_bytes
		run.max_bytes = max(run.max_bytes, out.max_bytes)
		if out.drifted > 0 {
			series := w.drift[0] if resource == iface.USAGE_STORAGE_ARTIFACTS else w.drift[1]
			if series != nil do metrics.counter_add(series, u64(out.drifted))
		}
		if out.done {
			run.complete = true
			break
		}
		after = out.last_user_id
	}
	// One line per run: the totals an operator reads before enforcing
	// (decision 12), and any drift.
	if run.failed {
		fmt.eprintfln("ham-hub usage reconcile %s failed after %d users: %s", resource, run.users, run.error.message)
	} else {
		fmt.eprintfln("ham-hub usage reconcile %s: users=%d backfilled=%d drifted=%d drift_bytes=%d total_bytes=%d max_user_bytes=%d complete=%v",
			resource, run.users, run.backfilled, run.drifted, run.drift_bytes, run.total_bytes, run.max_bytes, run.complete)
	}
	return run
}

// usage_reconcile_loop is the worker thread: artifacts every hour, content
// every USAGE_CONTENT_EVERY runs. The first pass after start is the backfill.
usage_reconcile_loop :: proc(w: ^Usage_Reconciler) {
	time.sleep(USAGE_START_DELAY)
	for n := 0; ; n += 1 {
		usage_reconcile_run(w, iface.USAGE_STORAGE_ARTIFACTS)
		if n % USAGE_CONTENT_EVERY == 0 do usage_reconcile_run(w, iface.USAGE_STORAGE_CONTENT)
		free_all(context.temp_allocator)
		time.sleep(USAGE_RUN_INTERVAL)
	}
}

// storage_artifacts_check is the Storage_Check content.create_artifact (and the
// artifact version writers) pass to the repository. In observe mode it counts would_refuse and allows the write.
storage_artifacts_check :: proc(c: ^Catalog) -> iface.Storage_Check {
	if c == nil || c.storage_artifacts == nil do return {}
	return {ctx = c, check = storage_artifacts_check_proc, fits = storage_artifacts_fits_proc}
}

@(private)
storage_artifacts_fits_proc :: proc(ctx: rawptr, owner: string, add: int) -> bool {
	c := (^Catalog)(ctx)
	limit, mode := budget.stock_limit(c.storage_artifacts, budget.owner(owner))
	if mode != .Enforce || limit < 0 || c.usage_repo == nil do return true
	used, err := iface.usage_used(c.usage_repo, owner, iface.USAGE_STORAGE_ARTIFACTS)
	if err.code != .None do return true // the write's own check still applies
	return used + add <= limit
}

@(private)
storage_artifacts_check_proc :: proc(ctx: rawptr, owner: string, after: int) -> domain.Domain_Error {
	c := (^Catalog)(ctx)
	d := budget.check_stock(c.storage_artifacts, budget.owner(owner), after)
	if d.ok do return {}
	return refusal_error(d)
}

Usage_Label :: struct {
	resource: ^budget.Resource,
	label:    string,
}

// usage_rows is the "usage" list of GET /api/v1/account/billing: what the user
// stores and the quota that applies to them (-1 = unlimited). Stored size
// includes encryption overhead; the UI says so.
usage_rows :: proc(c: ^Catalog, user_id: string) -> ([]domain.Usage_Row, domain.Domain_Error) {
	if c == nil || c.usage_repo == nil do return nil, {}
	labels := [?]Usage_Label{{c.storage_artifacts, "Artifact storage"}, {c.storage_content, "Messages and notes"}}
	out := make([dynamic]domain.Usage_Row, context.temp_allocator)
	for l in labels {
		if l.resource == nil do continue
		used, err := iface.usage_used(c.usage_repo, user_id, l.resource.name)
		if err.code != .None do return nil, err
		allowed, _ := budget.stock_limit(l.resource, budget.owner(user_id))
		append(&out, domain.Usage_Row{resource = l.resource.name, label = l.label, used = used, allowed = allowed, unit = l.resource.unit})
	}
	return out[:], {}
}

// usage_rows_hook adapts usage_rows to billing's Service.usage_rows seam.
usage_rows_hook :: proc(ctx: rawptr, user_id: string) -> ([]domain.Usage_Row, domain.Domain_Error) {
	return usage_rows((^Catalog)(ctx), user_id)
}
