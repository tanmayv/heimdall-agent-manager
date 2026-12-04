package taskv2

import domain "odin_test:hub/domain"
import jsonx "odin_test:lib/jsonx"

work_checkpoint :: proc(svc: ^Service, owner: domain.User_ID, task: domain.Task_ID, bridge, stage, vcs: string, event_id: i64 = 0, release_id := "") -> domain.Domain_Error {
	repo := svc.work_delivery
	if repo == nil || repo.checkpoint == nil || (stage != "done" && bridge == "") do return {}
	head := jsonx.extract_string(vcs, "head", "", true, context.temp_allocator)
	// A legacy VCS facet may have non-Git (or abbreviated) heads. It is still
	// useful review metadata, but cannot replace a verified checkpoint OID.
	if len(head) != 40 && len(head) != 64 do head = ""
	for ch in head {
		if !(ch >= '0' && ch <= '9') && !(ch >= 'a' && ch <= 'f') { head = ""; break }
	}
	return repo.checkpoint(repo.ctx, {
		owner=string(owner), task=string(task), bridge=bridge, stage=stage, head=head, at=now_ms(svc.clock), event_id=event_id, release_id=release_id,
		path=jsonx.extract_string(vcs, "clone_path", jsonx.extract_string(vcs, "workdir", "", true, context.temp_allocator), true, context.temp_allocator),
		branch=jsonx.extract_string(vcs, "branch", "", true, context.temp_allocator),
	})
}
