package content

import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"

// Completed chains waiting for a Bridge knowledge check, after a queue cursor.
knowledge_check_pending :: proc(s: ^Content_Service, auth: contracts.Auth_Context, after: i64 = 0) -> ([]contracts.Knowledge_Check_Source, domain.Domain_Error) {
	if !recall_completion_bridge_auth(auth) do return nil, domain.domain_error(.Forbidden, "bridge authentication is required")
	if s.taskchains == nil || s.taskchains.knowledge_check_pending == nil do return nil, domain.domain_error(.Internal_Error, "knowledge check repository is not configured")
	return s.taskchains.knowledge_check_pending(s.taskchains.ctx, domain.User_ID(auth.user_id), after, contracts.Knowledge_Check_Batch)
}
