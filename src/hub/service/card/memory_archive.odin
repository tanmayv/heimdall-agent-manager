package card

import "core:encoding/json"
import "core:fmt"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import auth_service "odin_test:hub/service/auth"

MEMORY_ARCHIVE_PROVIDER :: "memory_archive_suggestion"

// The Bridge picks candidates. The Hub validates ownership/current state and
// projects a deterministic pending card. No memory text is used in the card.
suggest_memory_archive :: proc(s: ^Card_Service, auth: contracts.Auth_Context, candidate: contracts.Memory_Archive_Metadata) -> domain.Domain_Error {
	if auth.kind != .Bridge_Token || auth.user_id == "" || auth.user_id == "system" do return domain.domain_error(.Forbidden, "bridge authentication is required")
	uow, opened, err := iface.unit_of_work_begin(s.uow_factory)
	if !opened do return err
	defer if uow.ctx != nil do iface.unit_of_work_rollback(&uow)
	m, found, lookup_err := iface.content_get_memory(&uow.repos.content, candidate.memory_id)
	if !found && lookup_err.code != .Not_Found do return lookup_err
	owner := domain.User_ID(auth.user_id)
	if !found || m.owner_user_id != owner || m.status != candidate.status || m.updated_at != candidate.updated_at do return {}
	if m.status != "superseded" && !(m.status == "active" && m.retrieved == 0 && m.cited == 0) do return {}

	// A repeated sweep or another Bridge must not re-prompt after dismissal.
	id := domain.Card_ID(fmt.tprintf("crd_archive_%s", auth_service.sha256_hex(fmt.tprintf("%s/%s/%s/%s", owner, m.memory_id, m.status, m.updated_at))[:32]))
	if _, exists, lookup := iface.card_get(s.cards, id); exists || lookup.code != .Not_Found {
		return lookup if !exists else domain.Domain_Error{}
	}
	builder :: proc(value: $T) -> string {
		raw, _ := json.marshal(value, allocator = context.temp_allocator)
		return string(raw)
	}
	now := platform.clock_now(s.clock)
	card := domain.Card{
		card_id = id, owner_user_id = owner,
		title = fmt.tprintf("Archive memory %s", m.memory_id),
		rationale = "This memory was superseded." if m.status == "superseded" else "This memory has not been retrieved or cited.",
		scope = domain.CARD_SCOPE_MEMORY, kind = domain.CARD_KIND_APPROVAL, provider = MEMORY_ARCHIVE_PROVIDER,
		status = domain.CARD_STATUS_PENDING, confidence = 1.0, created_at = now, updated_at = now,
		source_refs_json = builder([1]struct {type, id: string}{{"memory", m.memory_id}}),
		operations_json = builder([1]struct {op, label, memory_id: string}{{"memory.archive", "Archive memory (reversible)", m.memory_id}}),
		guard_json = builder(struct {memory_id, expected_status, expected_memory_updated_at: string}{m.memory_id, m.status, m.updated_at}),
	}
	if len(m.project_ids) > 0 do card.project_id = m.project_ids[0]
	if _, saved, save_err := iface.card_create(s.cards, card); !saved do return save_err
	_, commit_err := iface.unit_of_work_commit(&uow)
	uow.ctx = nil
	if commit_err.code == .None do notify_card_changed(s, owner, card.kind, id)
	return commit_err
}
