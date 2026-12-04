package iface

import domain "odin_test:hub/domain"

// Storage usage per owner (budgets design Q0 section 8.5). The totals live in
// account_usage and are kept exact by triggers on every counted table; this
// repository reads them, counts a missing one once, and reconciles them.

USAGE_STORAGE_ARTIFACTS :: "storage.artifacts"
USAGE_STORAGE_CONTENT :: "storage.content"

// Storage_Check decides whether an owner may hold `after` bytes. It runs under
// the database lock, between reading the owner's total and the write, so two
// concurrent writes cannot both pass a check that only one fits. It returns the
// refusal, or an empty error to allow the write.
Storage_Check :: struct {
	ctx:   rawptr,
	check: proc(ctx: rawptr, owner: string, after: int) -> domain.Domain_Error,
	// fits answers ahead, without the lock, whether adding `add` bytes would be
	// refused, for a caller that must decide before its write (bot media is
	// replaced by a note instead of retried). nil = fits.
	fits:  proc(ctx: rawptr, owner: string, add: int) -> bool,
}

// Usage_Reconcile_Batch reports one reconcile batch. drifted counts rows whose
// stored total differed from the recomputed one (a writer was missed);
// backfilled counts rows created for owners not counted before.
Usage_Reconcile_Batch :: struct {
	last_user_id: string,
	users:        int,
	backfilled:   int,
	drifted:      int,
	drift_bytes:  i64, // sum of |stored - recomputed|
	total_bytes:  i64,
	max_bytes:    i64,
	done:         bool, // no users after this batch
}

Usage_Repository :: struct {
	ctx: rawptr,
	// used returns an owner's total for a storage resource; a missing row is
	// counted once and stored.
	used: proc(ctx: rawptr, user_id, resource: string) -> (int, domain.Domain_Error),
	// reconcile_batch recomputes the totals of at most limit users ordered by
	// user_id after after_user_id, in one transaction, and corrects them.
	reconcile_batch: proc(ctx: rawptr, resource, after_user_id: string, limit: int, now: string) -> (Usage_Reconcile_Batch, domain.Domain_Error),
}

usage_used :: proc(r: ^Usage_Repository, user_id, resource: string) -> (int, domain.Domain_Error) {
	if r == nil || r.used == nil do return 0, domain.domain_error(.Internal_Error, "usage repository is not configured")
	return r.used(r.ctx, user_id, resource)
}

usage_reconcile_batch :: proc(r: ^Usage_Repository, resource, after_user_id: string, limit: int, now: string) -> (Usage_Reconcile_Batch, domain.Domain_Error) {
	if r == nil || r.reconcile_batch == nil do return {done = true}, domain.domain_error(.Internal_Error, "usage repository is not configured")
	return r.reconcile_batch(r.ctx, resource, after_user_id, limit, now)
}

// content_save_artifact_counted saves an artifact after check approves the
// owner's storage total with it. A repository without counting (test fakes)
// saves without a check.
content_save_artifact_counted :: proc(r: ^Content_Repository, a: domain.Artifact, check: Storage_Check) -> (domain.Artifact, bool, domain.Domain_Error) {
	if r != nil && r.save_artifact_counted != nil && check.check != nil do return r.save_artifact_counted(r.ctx, a, check)
	return content_save_artifact(r, a)
}
