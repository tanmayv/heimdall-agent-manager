package http

import "core:testing"

// The revoke route reads the decision id from the path segment the router's
// wildcard matches: /api/v1/sandbox-access/decisions/{id}/revoke.
@(test)
test_sandbox_access_revoke_route_decision_id_segment :: proc(t: ^testing.T) {
	testing.expect_value(t, path_part("/api/v1/sandbox-access/decisions/sad_123/revoke", 5), "sad_123")
	testing.expect_value(t, path_part("/api/v1/sandbox-access/decisions//revoke", 5), "")
}
