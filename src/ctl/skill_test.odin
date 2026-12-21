package main

// ham-ctl skill (plan §3.4, ticket T7): argument parsing and request shapes.

import "core:strings"
import "core:testing"
import "odin_test:contracts"
import httpc "odin_test:lib/httpc"

@(private = "file")
skill_body :: proc(req: Ctl_Request) -> string {
	b, ok := req.body.(httpc.Json_Body)
	if !ok do return ""
	return string(b.encoded)
}

@(private = "file")
skill_query :: proc(req: Ctl_Request) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	for q in req.query do append(&parts, strings.concatenate({q.name, "=", q.value}, context.temp_allocator))
	return strings.join(parts[:], "&", context.temp_allocator)
}

@(private = "file")
skill_path :: proc(req: Ctl_Request) -> string {
	return strings.join(req.path, "/", context.temp_allocator)
}

@(test)
test_ctl_skill_agent_calls_are_read_only :: proc(t: ^testing.T) {
	method, params, ok, _ := ctl_skill_agent_call("list", {"list"}, {"skill", "list", "--installed", "--source", "user", "--limit", "5"})
	testing.expect(t, ok)
	testing.expect_value(t, method, "agent.skill.list")
	testing.expect_value(t, params, `{"installed":true,"source":"user","limit":5}`)
	method, params, ok, _ = ctl_skill_agent_call("", {}, {"skill"})
	testing.expect(t, ok && method == "agent.skill.list")
	// omitempty drops empty strings only; false and 0 are the Hub's defaults.
	testing.expect_value(t, params, `{"installed":false,"limit":0}`)
	method, params, ok, _ = ctl_skill_agent_call("show", {"show", "pdf-tools"}, {"skill", "show", "pdf-tools", "--revision", "2"})
	testing.expect(t, ok && method == "agent.skill.show")
	testing.expect_value(t, params, `{"slug":"pdf-tools","revision":2}`)
	_, _, ok, _ = ctl_skill_agent_call("show", {"show"}, {"skill", "show"})
	testing.expect(t, !ok, "show needs a slug")
	_, _, ok, _ = ctl_skill_agent_call("list", {"list"}, {"skill", "list", "--limit", "0"})
	testing.expect(t, !ok, "limit must be positive")
	// REQ-SKILL-9: every write and usage verb is refused in agent mode, before any call.
	for verb in ([]string{"install", "uninstall", "enable", "disable", "usage", "create", "import"}) {
		_, _, refused_ok, message := ctl_skill_agent_call(verb, {verb, "pdf-tools"}, {"skill", verb, "pdf-tools", "--global"})
		testing.expect(t, !refused_ok, verb)
		testing.expect_value(t, message, CTL_SKILL_AGENT_REFUSAL)
	}
}

@(test)
test_ctl_skill_user_requests :: proc(t: ^testing.T) {
	req, lookup, ok, _ := ctl_skill_user_request("list", {"list"}, {"skill", "list", "--installed", "--status", "active", "--query", "pdf"})
	testing.expect(t, ok && !lookup && req.method == .GET)
	testing.expect_value(t, skill_path(req), "api/v1/skills")
	testing.expect_value(t, skill_query(req), "status=active&installed=true&q=pdf")

	req, lookup, ok, _ = ctl_skill_user_request("show", {"show", "pdf-tools"}, {"skill", "show", "pdf-tools", "--revision", "3"})
	testing.expect(t, ok && !lookup && req.method == .GET)
	testing.expect_value(t, skill_path(req), "api/v1/skills/pdf-tools")
	testing.expect_value(t, skill_query(req), "revision=3")

	req, lookup, ok, _ = ctl_skill_user_request("install", {"install", "pdf-tools"}, {"skill", "install", "pdf-tools", "--project", "proj_1", "--pin", "2"})
	testing.expect(t, ok && !lookup && req.method == .PUT)
	testing.expect_value(t, skill_path(req), "api/v1/skill-installs")
	testing.expect_value(t, skill_body(req), `{"slug":"pdf-tools","scope_kind":"project","scope_id":"proj_1","enabled":true,"pinned_revision":2}`)
	req, _, ok, _ = ctl_skill_user_request("install", {"install", "pdf-tools"}, {"skill", "install", "pdf-tools", "--global", "--disabled"})
	testing.expect(t, ok)
	testing.expect_value(t, skill_body(req), `{"slug":"pdf-tools","scope_kind":"global","scope_id":"","enabled":false,"pinned_revision":0}`)
	// Exactly one scope.
	_, _, ok, _ = ctl_skill_user_request("install", {"install", "pdf-tools"}, {"skill", "install", "pdf-tools"})
	testing.expect(t, !ok, "no scope")
	_, _, ok, _ = ctl_skill_user_request("install", {"install", "pdf-tools"}, {"skill", "install", "pdf-tools", "--global", "--agent", "agt_1"})
	testing.expect(t, !ok, "two scopes")
	_, _, ok, _ = ctl_skill_user_request("install", {"install", "pdf-tools"}, {"skill", "install", "pdf-tools", "--template", "--global"})
	testing.expect(t, !ok, "flag without a value")

	// uninstall/enable/disable look up the install at that scope first.
	for verb in ([]string{"uninstall", "enable", "disable"}) {
		req, lookup, ok, _ = ctl_skill_user_request(verb, {verb, "pdf-tools"}, {"skill", verb, "pdf-tools", "--template", "tmpl_rev"})
		testing.expect(t, ok && lookup && req.method == .GET, verb)
		testing.expect_value(t, skill_path(req), "api/v1/skill-installs")
		testing.expect_value(t, skill_query(req), "skill=pdf-tools&scope_kind=template&scope_id=tmpl_rev")
	}
	req, lookup, ok, _ = ctl_skill_user_request("uninstall", {"uninstall"}, {"skill", "uninstall", "--install-id", "ski_1"})
	testing.expect(t, ok && !lookup && req.method == .DELETE)
	testing.expect_value(t, skill_path(req), "api/v1/skill-installs/ski_1")

	// usage: grouped report or raw events.
	req, _, ok, _ = ctl_skill_user_request("usage", {"usage", "pdf-tools"}, {"skill", "usage", "pdf-tools", "--group-by", "agent", "--from", "2026-12-01", "--provider", "claude"})
	testing.expect(t, ok && req.method == .GET)
	testing.expect_value(t, skill_path(req), "api/v1/skill-usage")
	testing.expect_value(t, skill_query(req), "skill=pdf-tools&provider=claude&from=2026-12-01&group_by=agent")
	req, _, ok, _ = ctl_skill_user_request("usage", {"usage"}, {"skill", "usage", "--events", "--agent", "agt_1", "--cursor", "42"})
	testing.expect(t, ok)
	testing.expect_value(t, skill_path(req), "api/v1/skill-usage/events")
	testing.expect_value(t, skill_query(req), "agent_id=agt_1&cursor=42")
	_, _, ok, _ = ctl_skill_user_request("usage", {"usage"}, {"skill", "usage", "--group-by", "week"})
	testing.expect(t, !ok, "bad group_by")
	_, _, ok, _ = ctl_skill_user_request("create", {"create"}, {"skill", "create"})
	testing.expect(t, !ok, "create is web-only")
	_, _, ok, _ = ctl_skill_user_request("frobnicate", {"frobnicate"}, {"skill", "frobnicate"})
	testing.expect(t, !ok)
}

@(test)
test_ctl_skill_followup_after_lookup :: proc(t: ^testing.T) {
	body := `{"data":[{"install_id":"ski_9","skill_id":"skl_1","slug":"pdf-tools","scope_kind":"template","scope_id":"tmpl_rev","enabled":true,"pinned_revision":3,"created_at":"","updated_at":""}],"page":{"limit":1,"next_cursor":null,"has_more":false}}`
	existing, found := ctl_skill_install_from_lookup(body)
	testing.expect(t, found && existing.install_id == "ski_9" && existing.pinned_revision == 3)
	_, none := ctl_skill_install_from_lookup(`{"data":[],"page":{"limit":0,"next_cursor":null,"has_more":false}}`)
	testing.expect(t, !none)

	req, ok, _ := ctl_skill_followup("uninstall", "pdf-tools", "template", "tmpl_rev", existing, found)
	testing.expect(t, ok && req.method == .DELETE)
	testing.expect_value(t, skill_path(req), "api/v1/skill-installs/ski_9")
	_, ok, _ = ctl_skill_followup("uninstall", "pdf-tools", "template", "tmpl_rev", {}, false)
	testing.expect(t, !ok, "nothing to uninstall")
	// disable keeps the pin; with no install it records an exclusion at that scope.
	req, ok, _ = ctl_skill_followup("disable", "pdf-tools", "template", "tmpl_rev", existing, found)
	testing.expect(t, ok && req.method == .PUT)
	testing.expect_value(t, skill_body(req), `{"slug":"pdf-tools","scope_kind":"template","scope_id":"tmpl_rev","enabled":false,"pinned_revision":3}`)
	req, ok, _ = ctl_skill_followup("enable", "pdf-tools", "agent", "agt_1", {}, false)
	testing.expect(t, ok)
	testing.expect_value(t, skill_body(req), `{"slug":"pdf-tools","scope_kind":"agent","scope_id":"agt_1","enabled":true,"pinned_revision":0}`)
	_ = contracts.SKILL_INSTALL_SCOPE_WIRE
}
