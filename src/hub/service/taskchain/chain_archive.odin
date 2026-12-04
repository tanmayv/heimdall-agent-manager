package taskchain

import "core:strings"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import ownership "odin_test:hub/service/ownership"
import taskv2 "odin_test:hub/service/taskv2"

CHAIN_ARCHIVE_SWEEP_LIMIT :: 32
CHAIN_ARCHIVE_DAY_MS :: i64(86_400_000)

chain_archive_check :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, id: string) -> (contracts.Chain_Archive_Readiness, domain.Domain_Error) {
	chain, found, err := get_chain_for_read(service, auth, domain.Task_Chain_ID(id))
	if !found do return {},err
	result, _, check_err := chain_archive_evaluate(service, chain, platform.clock_now(service.clock))
	return result,check_err
}

chain_archive_report :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, after: string) -> (contracts.Chain_Archive_Report, domain.Domain_Error) {
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return {},err
	if service.repo == nil || service.repo.chain_archive_candidates == nil do return {},domain.domain_error(.Internal_Error, "archive repository is not configured")
	candidates, cerr := service.repo.chain_archive_candidates(service.repo.ctx, owner, after, "", contracts.Chain_Archive_Report_Limit+1)
	if cerr.code != .None do return {},cerr
	report: contracts.Chain_Archive_Report
	if len(candidates) > contracts.Chain_Archive_Report_Limit {
		candidates = candidates[:contracts.Chain_Archive_Report_Limit]
		report.next_after = string(candidates[len(candidates)-1].id)
	}
	now := platform.clock_now(service.clock)
	rows := make([dynamic]contracts.Chain_Archive_Readiness,0,len(candidates),context.temp_allocator)
	for candidate in candidates {
		chain, found, read_err := get_chain_for_read(service, auth, candidate.id)
		if read_err.code == .Not_Found do continue
		if !found do return {},read_err
		result, _, check_err := chain_archive_evaluate(service, chain, now)
		if check_err.code != .None do return {},check_err
		if result.status == "completed" || result.auto_archived_at != "" do append(&rows,result)
	}
	report.chains = rows[:]
	return report,{}
}

archive_chain_status_string :: proc(status: domain.Task_Chain_Status) -> string {
	switch status {
	case .Active: return "active"
	case .Completed: return "completed"
	case .Cancelled: return "cancelled"
	case .Archived: return "archived"
	}
	return ""
}

chain_archive_evaluate :: proc(service: ^Taskchain_Service, chain: domain.Task_Chain, now: string) -> (contracts.Chain_Archive_Readiness, i64, domain.Domain_Error) {
	out := contracts.Chain_Archive_Readiness{
		chain_id=string(chain.chain_id),title=chain.title,status=archive_chain_status_string(chain.status),
		idle_days=service.archive_idle_days,
	}
	missing := make([dynamic]string, 0, 7, context.temp_allocator)
	if chain.status != .Completed do append(&missing,"chain_not_completed")
	if service.repo == nil || service.repo.chain_archive_facts == nil do return {},0,domain.domain_error(.Internal_Error, "archive repository is not configured")
	facts, err := service.repo.chain_archive_facts(service.repo.ctx, chain.owner_user_id, out.chain_id)
	if err.code != .None do return {},0,err
	if chain.status == .Archived {
		out.auto_archived_at = facts.auto_archived_at
		missing[0] = "already_archived"
		out.missing = missing[:]
		return out,0,{}
	}

	// Dates outside the schema's normal clock format never count as old.
	last_ms: i64
	unknown := false
	observe :: proc(value: string, last_ms: ^i64, last_at: ^string, unknown: ^bool) {
		if value == "" do return
		stamp, valid := platform.rfc3339_to_unix_ms(value)
		if !valid || len(value) != 20 || value[19] != 'Z' { unknown^ = true; return }
		if last_at^ == "" || stamp > last_ms^ { last_ms^ = stamp; last_at^ = value }
	}
	for stamp in ([?]string{chain.completed_at,chain.updated_at,chain.last_activity_at,facts.latest_comment_at}) {
		observe(stamp,&last_ms,&out.last_activity_at,&unknown)
	}
	tasks, terr := iface.taskchain_list_tasks_by_chain(service.repo,chain.chain_id,chain.owner_user_id)
	if terr.code != .None do return {},0,terr
	for task in tasks do observe(task.updated_at,&last_ms,&out.last_activity_at,&unknown)
	open_work, unsettled, work_err := taskv2.archive_work_blockers(service.repo,chain,tasks)
	if work_err.code != .None do return {},0,work_err
	if open_work do append(&missing,"tasks_not_done_or_excluded")
	if unsettled do append(&missing,"merges_unresolved")
	leases, lerr := iface.taskchain_list_leases_by_chain(service.repo,chain.chain_id)
	if lerr.code != .None do return {},0,lerr
	if len(leases) != 0 do append(&missing,"leases_remaining")
	if facts.completion_id == 0 {
		append(&missing,"sealed_digest_missing")
	} else if !facts.indexed {
		append(&missing,"digest_not_indexed")
	}
	if facts.proposals_pending do append(&missing,"memory_proposals_undecided")
	out.missing = missing[:]
	out.ready = len(missing) == 0
	now_ms, now_valid := platform.rfc3339_to_unix_ms(now)
	out.idle = out.idle_days > 0 && now_valid && !unknown && out.last_activity_at != "" &&
		now_ms-last_ms >= i64(out.idle_days)*CHAIN_ARCHIVE_DAY_MS
	return out,facts.completion_id,{}
}

// The candidate scan is advisory. Status, work, receipt, proposals and idle
// time are all rechecked while holding the write transaction used to archive.
chain_archive_one :: proc(service: ^Taskchain_Service, candidate: iface.Chain_Archive_Candidate) -> (bool, domain.Domain_Error) {
	v := verb_begin(service)
	if !v.has do return false,domain.domain_error(.Internal_Error,"could not begin auto-archive transaction")
	defer if v.has do _ = verb_end(&v,false)
	chain, found, err := iface.taskchain_get_chain(service.repo,candidate.id)
	if err.code != .None && err.code != .Not_Found do return false,err
	if !found || chain.owner_user_id != candidate.owner || chain.status != .Completed do return false,{}
	now := platform.clock_now(service.clock)
	result, completion_id, check_err := chain_archive_evaluate(service,chain,now)
	if check_err.code != .None || !result.ready || !result.idle do return false,check_err
	chain.status = .Archived
	chain.updated_at = now
	saved, ok, save_err := save_chain_with_catalog(service,chain)
	if !ok do return false,save_err
	if record_err := service.repo.chain_archive_record(service.repo.ctx,chain.owner_user_id,completion_id,now); record_err.code != .None do return false,record_err
	// There cannot be work leases to revoke on a ready chain. Reuse the
	// ordinary post-commit shell reap and notice without impersonating a user.
	chain_status_effects_after_commit(service,{kind=.Internal_User,user_id=string(chain.owner_user_id)},saved,.Archived, automatic=true)
	if commit_err := verb_end(&v,true); commit_err.code != .None do return false,commit_err
	return true,{}
}

chain_archive_sweep :: proc(service: ^Taskchain_Service, after: string) -> (next_after: string, archived: []iface.Chain_Archive_Candidate, err: domain.Domain_Error) {
	if service.archive_idle_days <= 0 || service.archive_idle_days > contracts.Chain_Archive_Max_Idle_Days || service.repo == nil || service.repo.chain_archive_candidates == nil do return
	now, valid := platform.parse_rfc3339_utc(platform.clock_now(service.clock))
	if !valid do return after,nil,domain.domain_error(.Internal_Error,"invalid auto-archive clock")
	cutoff := platform.format_rfc3339_utc(time.time_add(now,-time.Duration(service.archive_idle_days)*24*time.Hour))
	candidates, scan_err := service.repo.chain_archive_candidates(service.repo.ctx,"",after,cutoff,CHAIN_ARCHIVE_SWEEP_LIMIT)
	if scan_err.code != .None do return after,nil,scan_err
	if len(candidates) == CHAIN_ARCHIVE_SWEEP_LIMIT do next_after = strings.clone(string(candidates[len(candidates)-1].id),context.temp_allocator)
	changed := make([dynamic]iface.Chain_Archive_Candidate,0,len(candidates),context.temp_allocator)
	for candidate in candidates {
		ok, archive_err := chain_archive_one(service,candidate)
		if archive_err.code != .None do err = archive_err
		if ok do append(&changed,candidate)
	}
	archived = changed[:]
	return
}
