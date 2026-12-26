package http

import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"

// The routes an external agent's seat token may call (ham-ctl direct mode,
// docs/plans/external-agents.md section 11). A seat is held outside the
// owner's devices, so it gets the agent's own work surface (context, chat,
// events, leases, reviews, tasks it works on, memory, skills, artifacts) and
// nothing that creates agents or templates, starts, stops or reconfigures an
// instance, launches work on a Bridge (task create, workflow runs,
// automations) or reports Bridge-only runtime data. Owner-wide writes that
// reach other agents' work are closed too: chain status, title, update,
// propose and summary, task update and depend, lease transfer and switch, and
// work complete/depend/scope can stop leases or make the matcher launch an
// assignee on a Bridge. A coordinating seat (plan section 12, F10) reopens
// chain verbs only with a check scoped to the seat's own chain. Anything not
// listed is refused, so a new route stays closed to seats until it is added
// here. Lease submit and review post keep the normal workflow effects
// (merge-back, reviewer wakes), which run on the owner's Bridges by design.

@(private = "file")
SEAT_AGENT_ACTIONS := [?]string{
	"agents/live",
	"artifacts/content", "artifacts/create", "artifacts/list", "artifacts/rollback", "artifacts/show",
	"artifacts/threads/create", "artifacts/threads/list", "artifacts/threads/mentions", "artifacts/threads/reply", "artifacts/threads/resolve",
	"artifacts/update", "artifacts/versions",
	"cards/create", "cards/list", "cards/show",
	"chain/knowledge-check", "chain/show", "chain/summary/get",
	"channel/history", "channel/read", "channel/send",
	"chat/assistant-message", "chat/fetch", "chat/prepare-reply", "chat/previous-context", "chat/read",
	"chat/send-to-agent", "chat/send-to-user",
	"context", "conversation/set-title",
	"events/ack", "events/next", "events/subscriptions", "events/unwatch", "events/watch",
	"lease/block", "lease/claim", "lease/handoff", "lease/heartbeat", "lease/next", "lease/submit",
	"lease/withdraw",
	"memory/content", "memory/list", "memory/propose", "memory/show",
	"review/post", "search", "skill/list", "skill/show",
	"task/fetch", "task/readiness",
	"tasks/comment", "tasks/comments", "tasks/list", "tasks/show",
	"work/graph",
	"workflow/history", "workflow/list", "workflow/output", "workflow/runs", "workflow/status", "workflow/templates",
}

// Read-only REST routes a seat may call (the Raw routes of the shared agent
// table that only read).
@(private = "file")
SEAT_REST_READS := [?]string{
	"/api/v1/agents", "/api/v1/templates", "/api/v1/task-chains", "/api/v1/task-chains/archive-readiness",
}

// seat_route_allowed reports whether a seat context may call method + path.
seat_route_allowed :: proc(method, path: string) -> bool {
	AGENT_ACTIONS :: "/api/v1/agent-actions/"
	if method == "POST" && strings.has_prefix(path, AGENT_ACTIONS) {
		action := path[len(AGENT_ACTIONS):]
		for allowed in SEAT_AGENT_ACTIONS do if action == allowed do return true
		return false
	}
	if method != "GET" do return false
	for allowed in SEAT_REST_READS do if path == allowed do return true
	// Instance reads: the list and one instance, never its sub-resources.
	INSTANCES :: "/api/v1/agent-instances"
	if path == INSTANCES do return true
	if strings.has_prefix(path, INSTANCES + "/") {
		rest := path[len(INSTANCES) + 1:]
		return rest != "" && !strings.contains(rest, "/")
	}
	return false
}

// seat_scope_refusal answers a seat context on a route outside its allowlist.
// Every authenticated agent entry point calls it right after authentication.
seat_scope_refusal :: proc(ctx: contracts.Auth_Context, req: Request) -> (refused: bool, resp: Response) {
	if ctx.seat_id == "" || seat_route_allowed(req.method, req.path) do return false, {}
	return true, respond_error(domain.domain_error(.Forbidden, "an external agent's seat cannot call this route"), req.request_id)
}
