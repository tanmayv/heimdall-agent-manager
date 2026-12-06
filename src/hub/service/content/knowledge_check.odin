package content

import "core:fmt"
import "core:strconv"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"

// Completed chains waiting for a Bridge knowledge check, after a queue cursor.
knowledge_check_pending :: proc(s: ^Content_Service, auth: contracts.Auth_Context, after: i64 = 0) -> ([]contracts.Knowledge_Check_Source, domain.Domain_Error) {
	if !recall_completion_bridge_auth(auth) do return nil, domain.domain_error(.Forbidden, "bridge authentication is required")
	if s.taskchains == nil || s.taskchains.knowledge_check_pending == nil do return nil, domain.domain_error(.Internal_Error, "knowledge check repository is not configured")
	return s.taskchains.knowledge_check_pending(s.taskchains.ctx, domain.User_ID(auth.user_id), after, contracts.Knowledge_Check_Batch)
}

// Max plaintext bytes of the sealed note an agent leaves when closing a check.
KNOWLEDGE_CHECK_NOTE_MAX :: 2000

// Reads a chain's check, or with an outcome closes it (REQ-TOPQ-5). The
// caller has already authorized reading the chain. Idempotent: repeating the
// same close returns the handled check.
knowledge_check_close :: proc(s: ^Content_Service, auth: contracts.Auth_Context, chain: domain.Task_Chain, check_id, outcome, note: string) -> (contracts.Knowledge_Check, domain.Domain_Error) {
	repo := s.taskchains
	if repo == nil || repo.knowledge_check_get == nil || repo.knowledge_check_handle == nil do return {}, domain.domain_error(.Internal_Error, "knowledge check repository is not configured")
	chain_id := string(chain.chain_id)
	if outcome != "" {
		prefix := fmt.tprintf("%s:", chain_id)
		if !strings.has_prefix(check_id, prefix) do return {}, domain.domain_error(.Validation_Failed, "check_id must be <chain_id>:<generation> of this chain")
		generation, parsed := strconv.parse_i64(check_id[len(prefix):], 10)
		if !parsed || generation <= 0 do return {}, domain.domain_error(.Validation_Failed, "check_id must be <chain_id>:<generation> of this chain")
		if note != "" && !recall_completion_envelope(note, KNOWLEDGE_CHECK_NOTE_MAX) do return {}, domain.domain_error(.Validation_Failed, "note must be a sealed vault token")
		if err := repo.knowledge_check_handle(repo.ctx, chain.owner_user_id, chain_id, generation, outcome, note); err.code != .None do return {}, err
	}
	check, found, err := repo.knowledge_check_get(repo.ctx, chain.owner_user_id, chain_id)
	if err.code != .None do return {}, err
	if !found do return {}, domain.domain_error(.Not_Found, "this chain has no knowledge check yet; it starts when the chain completes")
	return check, {}
}
