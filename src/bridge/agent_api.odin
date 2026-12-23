package main

// Agent API v2 (see docs/agent-api-redesign.md).
//
// One flat `agent.<domain>.<verb>` method namespace, routed by a SINGLE pure
// table (`bridge_agent_route`) instead of the old three near-identical relay
// procs (agent-actions envelope / admin raw-REST / instance-lifecycle raw-REST).
//
// Each method resolves to a Bridge_Agent_Route describing HOW the bridge fulfils
// it:
//   .Envelope  POST /api/v1/agent-actions/... with {method, agent_instance_id,
//              params} (the hub reads the caller from the instance token).
//   .Raw       direct REST call (method+path) with the instance token header;
//              params become the body for writes, query already baked into path.
//   .Local     served by the bridge itself with NO hub round-trip (e.g. the
//              bridge.list self row).
//
// Auth invariant (unchanged): agent token in -> bridge authenticates + strips ->
// forwards to hub with the bridge token + X-Heimdall-Instance-Token. Agents
// never see a hub URL or hub token.

import contracts "odin_test:contracts"
import "core:strconv"
import "core:strings"
import httpc "odin_test:lib/httpc"
import jsonx "odin_test:lib/jsonx"
import vault "odin_test:lib/vault"

Bridge_Agent_Route_Kind :: enum {
	Unknown,     // method not allowed / not found
	Envelope,    // agent-actions envelope POST
	Raw,         // raw REST relay with instance token
	Local,       // bridge-served, no hub call
	Bad_Request, // method known but required params missing -> return `message`
}

Bridge_Agent_Route :: struct {
	kind:        Bridge_Agent_Route_Kind,
	http_method: httpc.Method, // for .Raw
	// Hub target for .Raw / .Envelope (envelope path is fixed per method): path
	// segments + query params, encoded by httpc (temp-allocated by route_path /
	// route_query). Agent-supplied ids are always ONE segment or a query value.
	path:        []string,
	query:       []httpc.Query_Param,
	// local_op names the bridge-local handler for .Local routes.
	local_op:    string,
	// send_body: for .Raw, whether params should be forwarded as the request body.
	send_body:   bool,
	// body: for .Raw with send_body, the exact body to forward instead of params
	// (temp-allocated). Used where the hub rejects unknown keys, so the routing
	// instance_id must not travel in the body.
	body:        string,
	// message: for .Bad_Request, the specific "which params are needed" error.
	message:     string,
}

// bridge_agent_route is the ONE place that maps a v2 method + params to its
// fulfilment. Pure (no I/O) so it is unit-testable. Returns .Unknown for any
// method not in the allowlist. Path/query slices are temp-allocated.
bridge_agent_route :: proc(method, params: string) -> Bridge_Agent_Route {
	switch method {
	// ---- bridge discovery -------------------------------------------------
	case "agent.bridge.list":
		// scope hub|configured|all (default all) decided bridge-side; the local
		// merge is done in the handler, so this is a Local op.
		return Bridge_Agent_Route{kind = .Local, local_op = "bridge.list"}
	case "agent.bridge.providers":
		bridge_id := bridge_local_extract_json_string(params, "bridge_id", "")
		if strings.trim_space(bridge_id) != "" {
			// The hub's per-bridge provider view (providers[] with enabled and
			// models[]) is /provider-status; /providers has no GET route.
			return Bridge_Agent_Route{kind = .Raw, http_method = .GET, path = route_path("api", "v1", "bridges", bridge_id, "provider-status")}
		}
		// no bridge_id => list bridges (each carries its provider matrix)
		return Bridge_Agent_Route{kind = .Raw, http_method = .GET, path = route_path("api", "v1", "bridges")}

	// ---- agents: durable identities --------------------------------------
	case "agent.agents.list":
		return Bridge_Agent_Route{kind = .Raw, http_method = .GET, path = route_path("api", "v1", "agents")}
	case "agent.agents.create":
		return Bridge_Agent_Route{kind = .Raw, http_method = .POST, path = route_path("api", "v1", "agents"), send_body = true}

	// ---- agents: templates ------------------------------------------------
	case "agent.agents.template_list":
		return Bridge_Agent_Route{kind = .Raw, http_method = .GET, path = route_path("api", "v1", "templates")}
	case "agent.agents.template_create":
		return Bridge_Agent_Route{kind = .Raw, http_method = .POST, path = route_path("api", "v1", "templates"), send_body = true}

	// ---- agents: instances ------------------------------------------------
	case "agent.agents.instance_list":
		// live filter -> live envelope; else durable instance list (raw GET).
		if bridge_agent_params_bool(params, "live") {
			return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "agents", "live")}
		}
		agent_id := bridge_local_extract_json_string(params, "agent_id", "")
		if strings.trim_space(agent_id) != "" {
			return Bridge_Agent_Route{kind = .Raw, http_method = .GET, path = route_path("api", "v1", "agent-instances"), query = route_query({"agent_id", agent_id})}
		}
		return Bridge_Agent_Route{kind = .Raw, http_method = .GET, path = route_path("api", "v1", "agent-instances")}
	case "agent.agents.new_instance":
		return Bridge_Agent_Route{kind = .Raw, http_method = .POST, path = route_path("api", "v1", "agent-instances"), send_body = true}
	case "agent.agents.instance_start":
		if id := bridge_agent_instance_id(params); id != "" {
			return Bridge_Agent_Route{kind = .Raw, http_method = .POST, path = route_path("api", "v1", "agent-instances", id, "start")}
		}
	case "agent.agents.instance_restart":
		if id := bridge_agent_instance_id(params); id != "" {
			return Bridge_Agent_Route{kind = .Raw, http_method = .POST, path = route_path("api", "v1", "agent-instances", id, "restart")}
		}
	case "agent.agents.instance_stop":
		if id := bridge_agent_instance_id(params); id != "" {
			return Bridge_Agent_Route{kind = .Raw, http_method = .POST, path = route_path("api", "v1", "agent-instances", id, "stop"), send_body = true}
		}
	case "agent.agents.instance_force_stop", "agent.agents.instance_force_restart":
		if id := bridge_agent_instance_id(params); id != "" {
			verb := "force-stop" if method == "agent.agents.instance_force_stop" else "force-restart"
			return Bridge_Agent_Route{kind = .Raw, http_method = .POST, path = route_path("api", "v1", "agent-instances", id, verb)}
		}
	case "agent.agents.instance_get":
		if id := bridge_agent_instance_id(params); id != "" {
			return Bridge_Agent_Route{kind = .Raw, http_method = .GET, path = route_path("api", "v1", "agent-instances", id)}
		}
	case "agent.agents.instance_reconfigurations":
		if id := bridge_agent_instance_id(params); id != "" {
			return Bridge_Agent_Route{kind = .Raw, http_method = .GET, path = route_path("api", "v1", "agent-instances", id, "reconfigurations")}
		}
	case "agent.agents.instance_reconfigure":
		// params: {instance_id, reconfiguration:{full destination}}. The hub
		// rejects unknown reconfiguration fields, so only the nested object is
		// forwarded as the body.
		id := bridge_agent_instance_id(params)
		body, has_body := jsonx.extract_raw_object(params, "reconfiguration", true, context.temp_allocator)
		if id == "" || !has_body do return Bridge_Agent_Route{kind = .Bad_Request, message = "instance_id and reconfiguration are required"}
		return Bridge_Agent_Route{kind = .Raw, http_method = .POST, path = route_path("api", "v1", "agent-instances", id, "reconfigurations"), send_body = true, body = body}
	case "agent.agents.instance_reconfiguration_cancel":
		// params: {instance_id, idempotency_key, expected_operation_revision};
		// the hub reads the two keys it needs and ignores instance_id.
		if id := bridge_agent_instance_id(params); id != "" {
			return Bridge_Agent_Route{kind = .Raw, http_method = .POST, path = route_path("api", "v1", "agent-instances", id, "reconfigurations", "cancel"), send_body = true}
		}

	// ---- task-chain -------------------------------------------------------
	case "agent.task_chain.create":
		return Bridge_Agent_Route{kind = .Raw, http_method = .POST, path = route_path("api", "v1", "task-chains"), send_body = true}
	case "agent.task_chain.list":
		// coordinated_by_me -> chains this agent coordinates (hub defaults the
		// coordinator to the caller's own instance from the instance token).
		if bridge_agent_params_bool(params, "coordinated_by_me") {
			return Bridge_Agent_Route{kind = .Raw, http_method = .GET, path = route_path("api", "v1", "task-chains"), query = route_query({"coordinated_by", ""})}
		}
		if bridge_agent_params_bool(params, "pinned") {
			return Bridge_Agent_Route{kind = .Raw, http_method = .GET, path = route_path("api", "v1", "task-chains"), query = route_query({"pinned", "1"})}
		}
		if pid := bridge_local_extract_json_string(params, "project_id", ""); strings.trim_space(pid) != "" {
			return Bridge_Agent_Route{kind = .Raw, http_method = .GET, path = route_path("api", "v1", "task-chains"), query = route_query({"project_id", pid})}
		}
		return Bridge_Agent_Route{kind = .Raw, http_method = .GET, path = route_path("api", "v1", "task-chains")}
	case "agent.task_chain.archive_readiness":
		id := bridge_local_extract_json_string(params, "chain_id", "", context.temp_allocator)
		after := bridge_local_extract_json_string(params, "after", "", context.temp_allocator)
		return Bridge_Agent_Route{kind=.Raw, http_method=.GET, path=route_path("api","v1","task-chains","archive-readiness"),
			query=route_query({"chain_id",id},{"after",after})}
	case "agent.task_chain.show":
		// chain_id is optional: the hub defaults to the caller instance's own chain
		// and returns the full chain (incl. description). No context-snapshot fallback.
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "chain", "show")}
	case "agent.task_chain.knowledge_check":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "chain", "knowledge-check")}
	case "agent.task_chain.set_title":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "chain", "set-title")}
	case "agent.task_chain.set_description":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "chain", "set-description")}
	case "agent.task_chain.set_status":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "chain", "set-status")}
	case "agent.task_chain.update":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "chain", "update")}
	case "agent.task_chain.set_summary", "agent.chain.summary":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "chain", "summary")}
	case "agent.task_chain.get_summary":
		// Read-only; chain_id is optional (the hub defaults to the caller's chain).
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "chain", "summary", "get")}
	case "agent.task_chain.propose", "agent.chain.propose":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "chain", "propose")}
	case "agent.task_chain.publish":
		// The Hub permits any authenticated agent of the chain's owner to publish,
		// without chain membership/coordinator status. It validates every task brief
		// before atomically cascading Published; draft chains are not schedulable.
		// Needs chain_id — publish has no "your own chain" default hub-side.
		if cid := bridge_local_extract_json_string(params, "chain_id", ""); strings.trim_space(cid) != "" {
			return Bridge_Agent_Route{kind = .Raw, http_method = .POST, path = route_path("api", "v1", "task-chains", cid, "publish")}
		}
		return Bridge_Agent_Route{kind = .Bad_Request, message = "task-chain publish requires a chain id: pass <chain-id> (or --chain <id>)"}
	case "agent.task_chain.pin":
		if cid := bridge_local_extract_json_string(params, "chain_id", ""); strings.trim_space(cid) != "" {
			return Bridge_Agent_Route{kind = .Raw, http_method = .POST, path = route_path("api", "v1", "task-chains", cid, "pin"), send_body = true}
		}
		return Bridge_Agent_Route{kind = .Bad_Request, message = "task-chain pin requires a chain id: pass <chain-id> (or --chain <id>)"}
	// Task System v2: agent.task_chain.subscribe/unsubscribe were removed (the hub
	// answers 410 Gone for their routes); they are deliberately NOT routed here.

	// ---- task -------------------------------------------------------------
	case "agent.task.list":
		// chain_id is optional: the hub defaults to the caller instance's chain.
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "tasks", "list")}
	case "agent.task.show":
		// slim task detail by task_id ALONE — the hub derives the chain from the
		// task (task ids are globally unique). No chain_id required.
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "tasks", "show")}
	case "agent.task.comments":
		// newest N comments by task_id alone (?last passed as a param). No chain_id.
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "tasks", "comments")}
	case "agent.task.create":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "tasks", "create")}
	case "agent.task.update":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "tasks", "update")}
	case "agent.task.depend":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "tasks", "depend")}
	case "agent.task.comment":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "tasks", "comment")}
	// Task System v2: agent.task.status / set_current / vote / nudge / subscribe /
	// unsubscribe were removed (hub answers 410 Gone). Lease verbs (M1):
	case "agent.lease.transfer":
        return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "lease", "transfer")}
    case "agent.lease.claim":
        return Bridge_Agent_Route{kind = .Local, local_op = "lease.claim", path = route_path("api", "v1", "agent-actions", "lease", "claim")}
	case "agent.lease.next":
		// .Local (M2): the bridge adds params.vcs_base (git HEAD of the agent's
		// repo) and relays to lease/next (agent_taskv2_vcs.odin).
		return Bridge_Agent_Route{kind = .Local, local_op = "lease.next", path = route_path("api", "v1", "agent-actions", "lease", "next")}
	case "agent.lease.heartbeat":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "lease", "heartbeat")}
	case "agent.task.branch.register_path":
		return Bridge_Agent_Route{kind=.Local,local_op="task.branch.register_path"}
	case "agent.lease.submit":
		// .Local (M2): adds params.vcs = {head, dirty, files} then relays.
		return Bridge_Agent_Route{kind = .Local, local_op = "lease.submit", path = route_path("api", "v1", "agent-actions", "lease", "submit")}
	case "agent.lease.handoff":
		return Bridge_Agent_Route{kind = .Local, local_op = "lease.handoff", path = route_path("api", "v1", "agent-actions", "lease", "handoff")}
	case "agent.lease.switch":
		// .Local: like lease.next, the response carries a pack → TASK.md + worktree.
		return Bridge_Agent_Route{kind = .Local, local_op = "lease.switch", path = route_path("api", "v1", "agent-actions", "lease", "switch")}
	case "agent.lease.withdraw":
		return Bridge_Agent_Route{kind = .Local, local_op = "lease.withdraw", path = route_path("api", "v1", "agent-actions", "lease", "withdraw")}
	case "agent.lease.block":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "lease", "block")}
	case "agent.review.post":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "review", "post")}
	case "agent.task.fetch":
		// {task_id, ref} with ref "#<event_id>" | "facet:<task>:<attempt>:<kind>" | recall citation id | ... (hub fetch_ref).
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "task", "fetch")}
	case "agent.task.readiness":
		// {task_id}: read-only per-edge readiness (REQ-TV2-3b).
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "task", "readiness")}

	// ---- workflow (M3b) ---------------------------------------------------
	case "agent.automations.webhooks.update":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "automations", "webhooks", "update")}
	case "agent.automations.webhooks.create":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "automations", "webhooks", "create")}
	case "agent.automations.webhooks.list":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "automations", "webhooks", "list")}
	case "agent.automations.webhooks.show":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "automations", "webhooks", "show")}
	case "agent.automations.webhooks.rotate":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "automations", "webhooks", "rotate")}
	case "agent.automations.webhooks.enable":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "automations", "webhooks", "enable")}
	case "agent.automations.webhooks.disable":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "automations", "webhooks", "disable")}
	case "agent.automations.webhooks.delete":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "automations", "webhooks", "delete")}
	case "agent.automations.webhooks.test":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "automations", "webhooks", "test")}
	case "agent.automations.list":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "automations", "list")}
	case "agent.automations.create":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "automations", "create")}
	case "agent.automations.show":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "automations", "show")}
	case "agent.automations.update":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "automations", "update")}
	case "agent.automations.delete":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "automations", "delete")}
	case "agent.automations.runs":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "automations", "runs")}
	case "agent.automations.trigger-types":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "automations", "trigger-types")}
	case "agent.automations.filter-test":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "automations", "filter-test")}
	case "agent.workflow.templates":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "workflow", "templates")}
	case "agent.workflow.runs":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "workflow", "runs")}
	case "agent.workflow.history":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "workflow", "history")}
	// Work graph reads/mutations and workflow run controls use same-owner access.
	// The Hub retains active-chain, endpoint, revision, consumption and lifecycle
	// guards; this does not grant coordinator identity, claim or review authority.
	case "agent.work.graph":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "work", "graph")}
	case "agent.work.depend":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "work", "depend")}
	case "agent.work.remove_dependency":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "work", "remove-dependency")}
	case "agent.work.scope":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "work", "scope")}
	case "agent.work.complete":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "work", "complete")}
	case "agent.workflow.define":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "workflow", "define")}
	case "agent.workflow.run":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "workflow", "run")}
	case "agent.workflow.status":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "workflow", "status")}
	case "agent.workflow.output":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "workflow", "output")}
	case "agent.workflow.retry":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "workflow", "retry")}
	case "agent.workflow.cancel":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "workflow", "cancel")}

	// ---- durable events inbox ---------------------------------------------
	case "agent.events.next":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "events", "next")}
	case "agent.events.ack":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "events", "ack")}
	case "agent.events.watch":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "events", "watch")}
	case "agent.events.unwatch":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "events", "unwatch")}
	case "agent.events.subscriptions":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "events", "subscriptions")}

	// ---- channel ----------------------------------------------------------
	case "agent.channel.read":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "channel", "read")}
	case "agent.channel.send":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "channel", "send")}
	case "agent.channel.history":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "channel", "history")}

	case "agent.voice.transfer":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "voice", "transfer")}

	// ---- chat -------------------------------------------------------------
	case "agent.chat.send":
		// to == "user" -> send-to-user; else to is an agent-instance-id.
		target := bridge_local_extract_json_string(params, "to", "")
		defer delete(target)
		to := strings.trim_space(target)
		if to == "user" {
			return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "chat", "send-to-user")}
		}
		if to != "" {
			return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "chat", "send-to-agent")}
		}
		return Bridge_Agent_Route{kind = .Bad_Request, message = "chat send requires --to: `user` for the bound user, or an agent-instance-id"}
	case "agent.chat.prepare_reply":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "chat", "prepare-reply")}
	case "agent.chat.read":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "chat", "read")}
	case "agent.chat.assistant_message":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "chat", "assistant-message")}
	case "agent.chat.previous_context":
		// Context rollover handoff (T5): stored inbound + unread in the caller's
		// own conversation, never notified. The bridge forwards an intercepted
		// self-send here (T6); params {request_id, body, metadata?}.
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "chat", "previous-context")}

	// ---- instance-self / misc --------------------------------------------
	case "agent.context.get":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "context")}
	case "agent.conversation.set_title":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "conversation", "set-title")}
	case "agent.topic.list", "agent.topic.show", "agent.topic.create", "agent.topic.append", "agent.topic.edit", "agent.topic.pin", "agent.topic.archive", "agent.topic.unarchive", "agent.topic.batch":
		return Bridge_Agent_Route{kind = .Local, local_op = method}
	case "agent.memory.propose":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "memory", "propose")}
	case "agent.memory.list":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "memory", "list")}
	case "agent.memory.show":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "memory", "show")}
	case "agent.memory.content":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "memory", "content")}
	// Skill catalog reads (REQ-SKILL-9): no install or write method exists for
	// agents. Sealed fields are relayed as stored; ham-ctl opens them with the
	// bridge keyring, exactly as for memory content.
	case "agent.skill.list":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "skill", "list")}
	case "agent.skill.show":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "skill", "show")}
	case contracts.AGENT_RECALL_METHOD:
		return Bridge_Agent_Route{kind = .Local, local_op = "recall"}
	case "agent.search":
		// Default, mixed and local scopes share the Bridge recall ranker.
		// Only explicitly Hub-only metadata scopes use the lexical Hub relay.
		return Bridge_Agent_Route{kind = .Local, local_op = "search"}
	case "agent.artifact.create":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "artifacts", "create")}
	case "agent.artifact.list":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "artifacts", "list")}
	// show/content forward params verbatim, so an optional `version` (N or "vN")
	// reaches the Hub, which serves that version's payload (REQ-ART-V3).
	case "agent.artifact.show":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "artifacts", "show")}
	case "agent.artifact.content":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "artifacts", "content")}
	// Versioning (REQ-ART-V2..V4, P4): content and change_summary arrive already
	// sealed by ham-ctl; the Bridge only relays (the Hub stays blind).
	case "agent.artifact.update":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "artifacts", "update")}
	case "agent.artifact.versions":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "artifacts", "versions")}
	case "agent.artifact.rollback":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "artifacts", "rollback")}
	// Anchored artifact comment threads (REQ-ART-C2): bodies stay sealed end to end.
	case "agent.artifact.threads.list":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "artifacts", "threads", "list")}
	case "agent.artifact.threads.create":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "artifacts", "threads", "create")}
	case "agent.artifact.threads.reply":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "artifacts", "threads", "reply")}
	case "agent.artifact.threads.resolve":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "artifacts", "threads", "resolve")}

	// ---- cards ------------------------------------------------------------
	case "agent.cards.create":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "cards", "create")}
	case "agent.cards.list":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "cards", "list")}
	case "agent.cards.show":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "cards", "show")}
	case "agent.cards.discard":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "cards", "discard")}
	case "agent.cards.accept":
		return Bridge_Agent_Route{kind = .Envelope, path = route_path("api", "v1", "agent-actions", "cards", "accept")}

	// ---- Bridge-owned agent runs (agent_run.odin) ------------------------------
	// All LOCAL: a run on this bridge is started, waited on, read, listed and
	// killed with no Hub call at all. A run id names its bridge; a run on another
	// bridge goes through the Hub relay (agent_run_remote.odin).
	case "agent.run.start", "agent.run.wait", "agent.run.status", "agent.run.log", "agent.run.list", "agent.run.kill":
		return Bridge_Agent_Route{kind = .Local, local_op = method[len("agent."):]}

	// ---- vault service (bridge-local; agent_vault_oracle.odin) -----------------
	// No method returns key material or resets the vault: agents get status and
	// key OPERATIONS only. Reset is the user's `ham-bridge vault reset`.
	case "agent.vault.status":
		return Bridge_Agent_Route{kind = .Local, local_op = "vault.status"}
	case "agent.vault.seal", "agent.vault.open", "agent.vault.call":
		return Bridge_Agent_Route{kind = .Local, local_op = method[len("agent."):]}

	// ---- own-bridge sessions (agent_shell_local.odin): the bridge seals, never the agent
	case "agent.shell.start":
		return Bridge_Agent_Route{kind = .Local, local_op = "shell.start"}
	case "agent.shell.set_port":
		return Bridge_Agent_Route{kind = .Local, local_op = "shell.set_port"}
	// ---- app documents (agent_app_seal.odin): app orders and secrets only
	case "agent.app.seal":
		return Bridge_Agent_Route{kind = .Local, local_op = "app.seal"}

	// ---- telemetry -------------------------------------------------------------
	case "agent.telemetry.agents_count":
		return Bridge_Agent_Route{kind = .Local, local_op = "telemetry.agents_count"}
	}
	return Bridge_Agent_Route{kind = .Unknown}
}

// bridge_agent_method_allowed reports whether a v2 method is dispatchable. This
// is a membership check on the METHOD name only (independent of params): a method
// like agent.chat.send is allowed even though its route needs a valid `to` in
// params (a missing/invalid `to` becomes a bad_request at dispatch, not a
// forbidden). The self/bridge-handled methods that never leave the bridge
// (start_success, activity, permission, rest.request) are also allowed.
bridge_agent_method_allowed :: proc(method: string) -> bool {
	switch method {
	case "agent.start_success", "agent.activity.report",
	     "agent.permission.request", "agent.permission.reply",
	     "agent.extension.event", "agent.extension.status", "agent.extension.permission", "agent.extension.permission.cancel",
	     "agent.rest.request",
	     // discovery + agents
	     "agent.bridge.list", "agent.bridge.providers",
	     "agent.agents.list", "agent.agents.create",
	     "agent.agents.template_list", "agent.agents.template_create",
	     "agent.agents.instance_list", "agent.agents.new_instance",
	     "agent.agents.instance_start", "agent.agents.instance_restart",
	     "agent.agents.instance_stop", "agent.agents.instance_get",
	     "agent.agents.instance_force_stop", "agent.agents.instance_force_restart",
	     "agent.agents.instance_reconfigure", "agent.agents.instance_reconfigurations",
	     "agent.agents.instance_reconfiguration_cancel",
	     // task-chain + task
	     "agent.task_chain.create", "agent.task_chain.list", "agent.task_chain.show", "agent.task_chain.knowledge_check", "agent.task_chain.archive_readiness", "agent.task_chain.set_title",
	     "agent.task_chain.set_description", "agent.task_chain.set_status", "agent.task_chain.update",
	     "agent.task_chain.set_summary", "agent.chain.summary", "agent.task_chain.get_summary",
	     "agent.task_chain.propose", "agent.chain.propose",
	     "agent.task_chain.publish", "agent.task_chain.pin",
	     "agent.task.list", "agent.task.show", "agent.task.comments", "agent.task.create",
	     "agent.task.update", "agent.task.depend", "agent.task.comment", "agent.task.fetch",
	     "agent.task.readiness",
	     "agent.task.branch.register_path", "agent.lease.transfer", "agent.lease.claim", "agent.lease.next", "agent.lease.heartbeat", "agent.lease.submit", "agent.lease.handoff",
	     "agent.lease.block", "agent.lease.switch", "agent.lease.withdraw", "agent.review.post",
	     "agent.workflow.templates", "agent.workflow.define",
	     "agent.workflow.run", "agent.workflow.status", "agent.workflow.output",
	     "agent.workflow.retry", "agent.workflow.cancel",
	     "agent.workflow.runs", "agent.workflow.history", "agent.work.graph", "agent.work.depend",
	     "agent.work.remove_dependency", "agent.work.scope", "agent.work.complete",
	     // chat + self/misc
	     "agent.channel.read", "agent.channel.send", "agent.channel.history",
	     "agent.events.next", "agent.events.ack", "agent.events.watch", "agent.events.unwatch", "agent.events.subscriptions",
	     "agent.voice.transfer", "agent.chat.send", "agent.chat.prepare_reply", "agent.chat.read", "agent.chat.assistant_message", "agent.chat.previous_context",
	     "agent.context.get", "agent.conversation.set_title",
	     "agent.topic.list", "agent.topic.show", "agent.topic.create", "agent.topic.append", "agent.topic.edit", "agent.topic.pin", "agent.topic.archive", "agent.topic.unarchive", "agent.topic.batch",
	     "agent.memory.propose", "agent.memory.list", "agent.memory.show", "agent.memory.content",
	     "agent.skill.list", "agent.skill.show",
	     "agent.search", contracts.AGENT_RECALL_METHOD,
	     "agent.artifact.create", "agent.artifact.list", "agent.artifact.show",
	     "agent.artifact.content", "agent.artifact.update", "agent.artifact.versions",
	     "agent.artifact.rollback",
	     "agent.artifact.threads.list", "agent.artifact.threads.create", "agent.artifact.threads.reply", "agent.artifact.threads.resolve",
	     // automations
         "agent.automations.webhooks.update",
         "agent.automations.webhooks.create",
         "agent.automations.webhooks.list",
         "agent.automations.webhooks.show",
         "agent.automations.webhooks.rotate",
         "agent.automations.webhooks.enable",
         "agent.automations.webhooks.disable",
         "agent.automations.webhooks.delete",
         "agent.automations.webhooks.test",
         "agent.automations.list",
         "agent.automations.create",
         "agent.automations.show",
         "agent.automations.update",
         "agent.automations.delete",
         "agent.automations.runs",
         "agent.automations.trigger-types",
         "agent.automations.filter-test",
	     // cards
	     "agent.cards.create", "agent.cards.list", "agent.cards.show",
	     "agent.cards.discard", "agent.cards.accept",
	     // Bridge-owned agent runs (bridge-local)
	     "agent.run.start", "agent.run.wait", "agent.run.status", "agent.run.log", "agent.run.list", "agent.run.kill",
	     // vault commands (bridge-local)
	     "agent.vault.status", "agent.vault.seal", "agent.vault.open", "agent.vault.call",
	     // own-bridge session start (bridge-local)
	     "agent.shell.start", "agent.shell.set_port",
	     // app document sealing (bridge-local)
	     "agent.app.seal",
	     // telemetry (bridge-local)
	     "agent.telemetry.agents_count":
		return true
	}
	return false
}

// ---- small param helpers (pure) -----------------------------------------

// route_path copies segments into a temp-allocated slice (a route outlives the
// variadic argument array).
route_path :: proc(segments: ..string) -> []string {
	out := make([]string, len(segments), context.temp_allocator)
	copy(out, segments)
	return out
}

route_query :: proc(params: ..httpc.Query_Param) -> []httpc.Query_Param {
	out := make([]httpc.Query_Param, len(params), context.temp_allocator)
	copy(out, params)
	return out
}

// bridge_agent_route_target renders a route's hub target ("/api/v1/x?y=z") for
// logs and tests, encoded exactly as the request will be.
bridge_agent_route_target :: proc(route: Bridge_Agent_Route) -> string {
	target, err := httpc.build_target(route.path, route.query, context.temp_allocator)
	return target if err == .None else ""
}

bridge_agent_params_bool :: proc(params, key: string) -> bool {
	// accepts "key":true or "key":"true"
	if strings.contains(params, strings.concatenate({"\"", key, "\":true"}, context.temp_allocator)) do return true
	if bridge_local_extract_json_string(params, key, "", context.temp_allocator) == "true" do return true
	return false
}

bridge_agent_instance_id :: proc(params: string) -> string {
	id := bridge_local_extract_json_string(params, "instance_id", "")
	if strings.trim_space(id) == "" do id = bridge_local_extract_json_string(params, "agent_instance_id", "")
	return strings.trim_space(id)
}

bridge_agent_task_id :: proc(params: string) -> string {
	id := bridge_local_extract_json_string(params, "task_id", "")
	return strings.trim_space(id)
}

// bridge_agent_rewrite_params adapts v2 params to what a specific hub endpoint
// expects, keeping the CLI/wire surface clean. Currently: agent.chat.send with a
// non-"user" `to` maps `to` -> `to_instance` for /chat/send-to-agent. Returns the
// (possibly rewritten) params; caller uses the result verbatim.
bridge_agent_rewrite_params :: proc(method, params: string) -> string {
	if method == "agent.chat.send" {
		to := strings.trim_space(bridge_local_extract_json_string(params, "to", ""))
		if to != "" && to != "user" {
			// inject to_instance = to (the hub's send-to-agent expects to_instance).
			body := strings.trim_space(params)
			if body == "" || body == "{}" {
				return strings.concatenate({"{\"to_instance\":\"", to, "\"}"})
			}
			// insert to_instance right after the opening brace.
			return strings.concatenate({"{\"to_instance\":\"", to, "\",", body[1:]})
		}
	}
	return params
}

// ---- local op handlers (bridge-served, no hub) --------------------------

// bridge_local_handle_agent_local_op fulfils .Local routes: bridge.list (merges
// Hub-registered bridges + this bridge's self row; direct bridge<->bridge peers
// were removed in favor of the star topology), Bridge-local recall and search,
// and the shell/vault/telemetry ops below.
bridge_local_handle_agent_local_op :: proc(request_id, op, params: string, rec: Bridge_Local_Agent_Token_Record, fetch: Bridge_Hub_Fetch = bridge_hub_http_send, timing: ^Recall_Timing = nil) -> string {
	if strings.has_prefix(op, "agent.topic.") do return bridge_topic_rpc(request_id, op, params, rec, fetch)
	if op == "bridge.list" {
		scope := strings.trim_space(bridge_local_extract_json_string(params, "scope", "all"))
		if scope == "" do scope = "all"

		b := strings.builder_make()
		strings.write_string(&b, "{\"scope\":\"")
		bridge_local_write_json_string(&b, scope)
		strings.write_string(&b, "\",\"bridges\":[")
		first := true

		// Hub-registered bridges (scope hub|all): relay GET /api/v1/bridges and
		// splice each row through, tagged origin=hub.
		if (scope == "hub" || scope == "all") && strings.trim_space(rec.instance_token) != "" {
			relay := bridge_local_relay_raw(.GET, route_path("api", "v1", "bridges"), nil, "", rec)
			if relay.ok && relay.status >= 200 && relay.status < 300 {
				for obj in bridge_agent_json_array_objects(bridge_agent_json_data_array(relay.body)) {
					if !first do strings.write_byte(&b, ',')
					first = false
					strings.write_string(&b, "{\"origin\":\"hub\",\"bridge\":")
					strings.write_string(&b, obj)
					strings.write_byte(&b, '}')
				}
			}
		}

		// Self (scope configured|all): served locally. Direct bridge<->bridge
		// peering was removed (star topology), so "configured" now returns just
		// this bridge's self row; hub-registered bridges come from the hub above.
		if scope == "configured" || scope == "all" {
			// self row
			if !first do strings.write_byte(&b, ',')
			first = false
			strings.write_string(&b, "{\"origin\":\"self\",\"daemon_id\":\"")
			bridge_local_write_json_string(&b, string(bridge_config.daemon_id))
			strings.write_string(&b, "\",\"local_endpoint_port\":")
			bridge_agent_write_int(&b, int(bridge_config.local_endpoint_port))
			strings.write_string(&b, "}")
		}

		strings.write_string(&b, "]}")
		return bridge_local_response_data(request_id, strings.to_string(b))
	}
	if strings.has_prefix(op, "run.") do return agent_run_rpc(request_id, op, params, rec)
	if op == "recall" do return bridge_agent_recall_rpc(request_id, params, rec, fetch, timing)
	if op == "search" do return bridge_agent_search_rpc(request_id, params, rec, fetch, timing)
	// Task System v2 lease verbs: enrich with git state, then relay to the hub
	// path the route table names (agent_taskv2_vcs.odin).
	if op == "lease.claim" do return bridge_agent_lease_local_rpc(request_id, "agent.lease.claim", route_path("api", "v1", "agent-actions", "lease", "claim"), params, rec, fetch)
	if op == "lease.next" do return bridge_agent_lease_local_rpc(request_id, "agent.lease.next", route_path("api", "v1", "agent-actions", "lease", "next"), params, rec, fetch)
	if op == "lease.submit" do return bridge_agent_lease_local_rpc(request_id, "agent.lease.submit", route_path("api", "v1", "agent-actions", "lease", "submit"), params, rec, fetch)
	if op == "lease.handoff" do return bridge_agent_lease_local_rpc(request_id, "agent.lease.handoff", route_path("api", "v1", "agent-actions", "lease", "handoff"), params, rec, fetch)
	if op == "lease.switch" do return bridge_agent_lease_local_rpc(request_id, "agent.lease.switch", route_path("api", "v1", "agent-actions", "lease", "switch"), params, rec, fetch)
	if op == "lease.withdraw" do return bridge_agent_lease_local_rpc(request_id, "agent.lease.withdraw", route_path("api", "v1", "agent-actions", "lease", "withdraw"), params, rec, fetch)
	if op == "vault.status" {
		status := bridge_vault_status()
		status_str := bridge_vault_status_string(status)
		_, permissions_valid, key_length := bridge_vault_key_status()
		out := Bridge_Agent_Vault_Status{
			status = status_str, vault_status = status_str, configured = status != .Not_Enrolled,
			permissions_valid = permissions_valid, key_length = key_length,
		}
		bridge_agent_vault_status_metadata(&out)
		data, _ := vault.wire_encode(out, context.temp_allocator)
		return bridge_local_response_data(request_id, data)
	}
	if op == "vault.seal" || op == "vault.open" || op == "vault.call" do return bridge_agent_vault_rpc(request_id, op, params, rec)
	if op == "shell.start" do return bridge_agent_shell_start_rpc(request_id, params, rec)
	if op == "shell.set_port" do return bridge_agent_shell_set_port_rpc(request_id, params, rec)
	if op == "app.seal" do return bridge_agent_app_seal_rpc(request_id, params)
	if op == "telemetry.agents_count" {
		json := bridge_telemetry_agents_count_json()
		defer delete(json)
		return bridge_local_response_data(request_id, json)
	}
	return bridge_local_response_error(request_id, "bad_request", strings.concatenate({"unknown local op: ", op}))
}

// bridge_agent_write_int formats n straight into the builder. Allocates nothing:
// the digits land in a stack buffer that dies with the call, so there is no
// ownership question for a caller to get wrong. This is the right helper for the
// overwhelmingly common case of splicing an int into JSON being built.
//
// It replaces the old bridge_agent_itoa, whose ownership depended on its VALUE
// (the literal "0" for n == 0, a strings.clone otherwise), which made every
// possible caller wrong: dropping the result leaked for n != 0, and deleting it
// was a bad free for n == 0 -- and n == 0 is the most common exit code there is.
bridge_agent_write_int :: proc(b: ^strings.Builder, n: int) {
	buf: [24]byte
	strings.write_string(b, strconv.write_int(buf[:], i64(n), 10))
}

// bridge_agent_itoa_buf formats n into the CALLER-SUPPLIED buffer and returns a
// slice of it. The result is never owned by the callee and must never be freed by
// the caller; it stays valid exactly as long as buf does. Use this when the digits
// are needed as a string rather than written to a builder. buf should be >= 24
// bytes to hold any i64 with sign.
bridge_agent_itoa_buf :: proc(buf: []byte, n: int) -> string {
	return strconv.write_int(buf, i64(n), 10)
}

// bridge_agent_json_data_array returns the raw text of the top-level "data"
// array from a hub list response ({"data":[...],...}); "" if absent.
bridge_agent_json_data_array :: proc(body: string) -> string {
	key := "\"data\""
	idx := strings.index(body, key)
	if idx < 0 do return ""
	rest := body[idx + len(key):]
	lb := strings.index_byte(rest, '[')
	if lb < 0 do return ""
	depth := 0
	in_str := false
	esc := false
	for i := lb; i < len(rest); i += 1 {
		ch := rest[i]
		if in_str {
			if esc { esc = false; continue }
			if ch == '\\' { esc = true; continue }
			if ch == '"' do in_str = false
			continue
		}
		if ch == '"' { in_str = true; continue }
		if ch == '[' do depth += 1
		if ch == ']' { depth -= 1; if depth == 0 do return rest[lb:i + 1] }
	}
	return ""
}

// bridge_agent_json_array_objects splits a JSON array's top-level object elements
// into a slice of their raw {..} texts.
bridge_agent_json_array_objects :: proc(array: string) -> []string {
	out := make([dynamic]string)
	depth := 0
	in_str := false
	esc := false
	start := -1
	for i := 0; i < len(array); i += 1 {
		ch := array[i]
		if in_str {
			if esc { esc = false; continue }
			if ch == '\\' { esc = true; continue }
			if ch == '"' do in_str = false
			continue
		}
		if ch == '"' { in_str = true; continue }
		if ch == '{' { if depth == 0 do start = i; depth += 1; continue }
		if ch == '}' { depth -= 1; if depth == 0 && start >= 0 { append(&out, array[start:i + 1]); start = -1 } }
	}
	return out[:]
}

// bridge_vault_reset_response performs a vault reset for `ham-bridge vault reset`
// (the user, on this machine; no agent or Hub path reaches it): it purges the
// keyring and deletes the identity key, so the bridge reports not_enrolled and must
// be enrolled (approved by a human) again before it is trusted with a keyring. The
// hub learns the new state from the next heartbeat.
bridge_vault_reset_response :: proc(request_id: string, purge_cache := bridge_vault_purge_dir) -> string {
	if !bridge_vault_reset(purge_cache) {
		return bridge_local_response_error(request_id, "cache_cleanup_failed",
			"vault reset could not remove the sealed recall cache. Retry after fixing local storage access.")
	}
	data, _ := vault.wire_encode(Bridge_Agent_Vault_Op_Result{ok = true, status = bridge_vault_status_string()}, context.temp_allocator)
	return bridge_local_response_data(request_id, data)
}

// Typed agent.vault.* answers (json.marshal).
Bridge_Agent_Vault_Status :: struct {
	status:            string,
	vault_status:      string,
	configured:        bool,
	permissions_valid: bool,
	key_length:        int,
	// Public keyring metadata, present while the bridge holds a keyring. ham-ctl
	// builds its delegated keyring from these; they are not secret (every token
	// carries vault_id and epoch).
	user_id:           string `json:"user_id,omitempty"`,
	vault_id:          string `json:"vault_id,omitempty"`,
	current_epoch:     u32 `json:"current_epoch,omitempty"`,
}

// bridge_agent_vault_status_metadata fills the public keyring metadata, or leaves
// it empty when no keyring is held.
bridge_agent_vault_status_metadata :: proc(out: ^Bridge_Agent_Vault_Status, read_keyring: Agent_Vault_Keyring_Reader = bridge_read_vault_keyring) {
	kr, ok := read_keyring()
	defer vault.keyring_wipe(&kr)
	if !ok || !vault.keyring_validate(&kr) do return
	buf: [vault.VAULT_ID_HEX_CHARS]byte
	out.user_id = strings.clone(vault.keyring_user_id(&kr), context.temp_allocator)
	out.vault_id = strings.clone(vault.vault_id_hex(kr.vault_id, buf[:]), context.temp_allocator)
	out.current_epoch = kr.current_epoch
}

Bridge_Agent_Vault_Op_Result :: struct {
	ok:     bool,
	status: string,
}

