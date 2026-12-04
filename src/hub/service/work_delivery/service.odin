package work_delivery

import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"

Service :: struct {
	uow_factory: ^iface.Unit_Of_Work_Factory,
	reads: ^iface.Work_Delivery_Repository,
}

invalid :: proc(message: string) -> domain.Domain_Error {
	return domain.domain_error(.Validation_Failed, message)
}

valid_text :: proc(value: string, max_len: int) -> bool {
	if len(value) == 0 || len(value) > max_len do return false
	for b in transmute([]u8)value {
		if b < 32 || b == 127 do return false
	}
	return true
}

valid_sha :: proc(value: string, optional := false) -> bool {
	if value == "" do return optional
	if len(value) != 40 && len(value) != 64 do return false
	for b in transmute([]u8)value {
		if !(b >= '0' && b <= '9') && !(b >= 'a' && b <= 'f') do return false
	}
	return true
}

valid_repo :: proc(repo: domain.Work_Repo_Identity) -> bool {
	if repo.provider != "git" && repo.provider != "jj" do return false
	if repo.remote_url_norm == "" do return valid_sha(repo.root_sha)
	if repo.root_sha != "" || !valid_text(repo.remote_url_norm, 2048) do return false
	if strings.contains_any(repo.remote_url_norm, "@?# \\") do return false
	// A remote identity always has an explicit scheme and a host. Local-only
	// repos use their root object ID rather than transmitting filesystem URLs.
	scheme_end := strings.index(repo.remote_url_norm, "://")
	if scheme_end <= 0 do return false
	scheme := repo.remote_url_norm[:scheme_end]
	if scheme != "https" && scheme != "http" && scheme != "ssh" && scheme != "git" do return false
	rest := repo.remote_url_norm[scheme_end+3:]
	path_start := strings.index_byte(rest, '/')
	return path_start > 0 && path_start+1 < len(rest)
}

validate_report :: proc(r: domain.Work_Report) -> (i64, domain.Domain_Error) {
	if r.version != 1 || (r.kind != "delta" && r.kind != "full_snapshot" && r.kind != "heartbeat") {
		return 0, invalid("invalid work delivery report version or kind")
	}
	// An explicit-path scope may know the head without an integration destination.
	path_scope := strings.has_prefix(r.directory_id, domain.WORK_PATH_SCOPE_PREFIX)
	no_destination := path_scope && r.destination_ref == ""
	if !valid_text(r.directory_id, 128) || (!no_destination && !valid_text(r.destination_ref, 255)) ||
	   (path_scope && r.repo.remote_url_norm == "" && !no_destination) || !valid_repo(r.repo) {
		return 0, invalid("invalid work delivery directory, destination or repo identity")
	}
	if r.kind == "heartbeat" && len(r.rows) > 0 do return 0, invalid("heartbeat cannot include work rows")
	Key :: struct { task_id, branch: string }
	seen := make(map[Key]bool, len(r.rows), context.temp_allocator)
	for row in r.rows {
		if !valid_text(row.task_id, 128) || !valid_text(row.branch, 255) ||
		   !valid_sha(row.base_sha, true) || !valid_sha(row.head_sha, true) || !valid_sha(row.dest_sha, true) {
			return 0, invalid("invalid work delivery row identifiers")
		}
		switch row.bucket {
		case "landed", "no_work", "unknown", "not_landed", "unpushed", "uncommitted", "needs_integration":
		case: return 0, invalid("invalid work delivery bucket")
		}
		if (no_destination && (row.bucket != "unknown" || row.dest_sha != "")) ||
		   (r.repo.provider == "jj" && row.bucket != "unknown") ||
		   (row.landed_local && row.bucket != "not_landed") {
			return 0, invalid("invalid work delivery flags")
		}
		if row.bucket == "needs_integration" {
			if row.head_sha == "" || row.dest_sha == "" do return 0, invalid("integration needs a head and destination object ID")
			switch row.cause {
			case "conflict", "diverged", "push_rejected", "stale_base", "wrong_base":
			case: return 0, invalid("invalid work integration cause")
			}
		} else if row.cause != "" {
			return 0, invalid("only integration observations can include a cause")
		}
		key := Key{row.task_id,row.branch}
		if key in seen do return 0, invalid("duplicate work delivery row")
		seen[key] = true
	}
	if tip, set := r.origin_tip.?; set {
		if no_destination || r.repo.remote_url_norm == "" || !valid_sha(tip.sha) || len(tip.fetched_at) != 20 || tip.fetched_at[19] != 'Z' {
			return 0, invalid("invalid origin tip or UTC fetch time")
		}
		t, ok := platform.parse_rfc3339_utc(tip.fetched_at)
		if !ok || platform.format_rfc3339_utc(t) != tip.fetched_at do return 0, invalid("invalid UTC fetch time")
		ms, parsed := platform.rfc3339_to_unix_ms(tip.fetched_at)
		if !parsed do return 0, invalid("invalid UTC fetch time")
		return ms, {}
	}
	return 0, {}
}

apply_report :: proc(s: ^Service, auth: contracts.Auth_Context, r: domain.Work_Report) -> domain.Domain_Error {
	if auth.kind != .Bridge_Token || auth.user_id == "" || auth.bridge_id == "" {
		return domain.domain_error(.Forbidden, "bridge authentication required")
	}
	fetched_at, invalid_report := validate_report(r)
	if invalid_report.code != .None do return invalid_report
	if s == nil do return domain.domain_error(.Internal_Error, "work delivery is not configured")
	uow, ok, err := iface.unit_of_work_begin(s.uow_factory)
	if !ok do return err
	defer iface.unit_of_work_rollback(&uow)
	repo := &uow.repos.work_delivery
	if repo.report == nil do return domain.domain_error(.Internal_Error, "work delivery report store is not configured")
	if report_err := repo.report(repo.ctx, auth.user_id, auth.bridge_id, r, fetched_at); report_err.code != .None do return report_err
	_, err = iface.unit_of_work_commit(&uow)
	uow = {}
	return err
}

register :: proc(s: ^Service, auth: contracts.Auth_Context, task: string, r: domain.Work_Registration) -> domain.Domain_Error {
	if auth.kind != .Instance_Token || auth.user_id == "" || auth.bridge_id == "" {
		return domain.domain_error(.Forbidden, "agent authentication required")
	}
	if !valid_text(task, 128) || !valid_text(r.branch, 255) || !valid_sha(r.base_sha, true) ||
	   r.base_source != "" || r.destination_ref != "" || r.creation_id != "" || r.previous_creation_id != "" || (r.directory_id == "") == (r.path == "") ||
	   (r.directory_id != "" && !valid_text(r.directory_id, 128)) ||
	   (r.path != "" && (!valid_text(r.path, 4096) || r.repo.provider != "git" || !valid_repo(r.repo))) {
		return invalid("invalid work branch registration")
	}
	if s == nil do return domain.domain_error(.Internal_Error, "work delivery is not configured")
	uow, ok, err := iface.unit_of_work_begin(s.uow_factory)
	if !ok do return err
	defer iface.unit_of_work_rollback(&uow)
	repo := &uow.repos.work_delivery
	if repo.register == nil do return domain.domain_error(.Internal_Error, "work registration store is not configured")
	if register_err := repo.register(repo.ctx, auth.user_id, auth.bridge_id, task, r); register_err.code != .None do return register_err
	_, err = iface.unit_of_work_commit(&uow)
	uow = {}
	return err
}

valid_creation_id :: proc(id: string) -> bool {
	if len(id)!=32 do return false
	for ch in id do if !(ch>='0' && ch<='9') && !(ch>='a' && ch<='f') do return false
	return true
}

register_created :: proc(s: ^Service, auth: contracts.Auth_Context, task: string, r: domain.Work_Registration) -> domain.Domain_Error {
	if auth.kind != .Bridge_Token || auth.user_id == "" || auth.bridge_id == "" {
		return domain.domain_error(.Forbidden, "bridge authentication required")
	}
	if !valid_text(task,128) || r.branch != strings.concatenate({"heimdall/",task},context.temp_allocator) ||
	   !valid_text(r.branch,255) || !valid_sha(r.base_sha) || r.path != "" || r.repo.provider != "git" ||
	   !valid_creation_id(r.creation_id) || (r.previous_creation_id!="" && !valid_creation_id(r.previous_creation_id)) ||
	   r.creation_id==r.previous_creation_id ||
	   (r.base_source != "origin_fetched" && r.base_source != "remote_tracking_fallback" && r.base_source != "manual") {
		return invalid("invalid created work branch")
	}
	report := domain.Work_Report{version=1,kind="heartbeat",directory_id=r.directory_id,destination_ref=r.destination_ref,repo=r.repo}
	_, invalid_report := validate_report(report)
	if invalid_report.code != .None do return invalid_report
	if s == nil do return domain.domain_error(.Internal_Error, "work delivery is not configured")
	uow, ok, err := iface.unit_of_work_begin(s.uow_factory)
	if !ok do return err
	defer iface.unit_of_work_rollback(&uow)
	repo := &uow.repos.work_delivery
	if repo.report == nil || repo.register == nil do return domain.domain_error(.Internal_Error, "work registration is not configured")
	if err = repo.report(repo.ctx,auth.user_id,auth.bridge_id,report,0); err.code != .None do return err
	if err = repo.register(repo.ctx,auth.user_id,auth.bridge_id,task,r); err.code != .None do return err
	_, err = iface.unit_of_work_commit(&uow)
	uow = {}
	return err
}
