package taskv2

import "core:encoding/json"
import domain "odin_test:hub/domain"
import jsonx "odin_test:lib/jsonx"

work_checkpoint :: proc(svc: ^Service, owner: domain.User_ID, task: domain.Task_ID, bridge, stage, vcs: string, event_id: i64 = 0, release_id := "") -> domain.Domain_Error {
	repo := svc.work_delivery
	if repo == nil || repo.checkpoint == nil || (stage != "done" && bridge == "") do return {}
	head := jsonx.extract_string(vcs, "head", "", true, context.temp_allocator)
	// A legacy VCS facet may have non-Git (or abbreviated) heads. It is still
	// useful review metadata, but cannot replace a verified checkpoint OID.
	if !work_checkpoint_oid(head) do head = ""
	evidence, base: string
	if stage == "submit" {
		if raw, found := jsonx.extract_raw_object(vcs, "submitted_commits", true, context.temp_allocator); found {
			evidence, base = work_checkpoint_commits(raw, head)
		}
	}
	return repo.checkpoint(repo.ctx, {
		owner=string(owner), task=string(task), bridge=bridge, stage=stage, head=head, at=now_ms(svc.clock), event_id=event_id, release_id=release_id,
		path=jsonx.extract_string(vcs, "clone_path", jsonx.extract_string(vcs, "workdir", "", true, context.temp_allocator), true, context.temp_allocator),
		submitted_commits_json=evidence, submitted_base=base,
		branch=jsonx.extract_string(vcs, "branch", "", true, context.temp_allocator),
	})
}

work_checkpoint_oid :: proc(oid: string) -> bool {
	if len(oid) != 40 && len(oid) != 64 do return false
	for ch in oid do if !(ch >= '0' && ch <= '9') && !(ch >= 'a' && ch <= 'f') do return false
	return true
}

work_checkpoint_commits :: proc(raw, head: string) -> (string, string) {
	unavailable :: `{"state":"unavailable","base_sha":"","commits":[]}`
	if len(raw)>24_000 do return unavailable,""
	v: domain.Work_Submitted_Commits
	if json.unmarshal_string(raw,&v,allocator=context.temp_allocator)!=nil do return unavailable,""
	switch v.state {
	case "missing_base":
		if v.base_sha!="" || len(v.commits)!=0 do return unavailable,""
	case "unavailable", "limit":
		if !work_checkpoint_oid(v.base_sha) || len(v.commits)!=0 do return unavailable,""
	case "complete":
		if !work_checkpoint_oid(v.base_sha) || !work_checkpoint_oid(head) ||
			len(v.commits)>domain.WORK_SUBMITTED_COMMITS_LIMIT { return unavailable,"" }
		seen := make(map[string]bool,context.temp_allocator)
		for oid in v.commits {
			if !work_checkpoint_oid(oid) || len(oid)!=len(head) || oid==v.base_sha || oid in seen do return unavailable,""
			seen[oid]=true
		}
		if len(v.commits)>0 && !(head in seen) do return unavailable,""
	case:
		return unavailable,""
	}
	if len(v.commits)==0 do v.commits=[]string{}
	body, err := json.marshal(v,allocator=context.temp_allocator)
	if err!=nil do return unavailable,""
	return string(body),v.base_sha
}
