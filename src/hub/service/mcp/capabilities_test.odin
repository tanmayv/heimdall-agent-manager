package mcp

import "core:encoding/json"
import "core:strings"
import "core:testing"

@(test)
capabilities_legacy_and_explicit_rights :: proc(t:^testing.T) {
	for tool in ([]string{"chains.list","chains.get","events.wait"}) do testing.expect(t,scope_allows_tool(DELEGATION_SCOPE,tool))
	for tool in ([]string{"chains.create","tasks.comment","tasks.review","agents.create","instances.start","memories.approve","artifacts.get","messages.send","lease.next","unknown"}) do testing.expect(t,!scope_allows_tool(DELEGATION_SCOPE,tool),tool)
	testing.expect(t,scope_allows_tool("mcp:chains mcp:instances:control","chains.create"))
	scope:="mcp:chains mcp:tasks:read mcp:artifacts:write"
	testing.expect(t,scope_allows_tool(scope,"tasks.get"))
	testing.expect(t,scope_allows_tool(scope,"artifacts.create"))
	testing.expect(t,!scope_allows_tool(scope,"artifacts.get"))
	testing.expect(t,!scope_allows_tool(scope,"tasks.comment"))
	testing.expect(t,!scope_allows_tool(scope,"messages.send"))
	canonical,ok:=canonical_scopes("mcp:artifacts:write mcp:tasks:read mcp:chains")
	testing.expect(t,ok && canonical==scope)
	// An omitted scope requests every capability, DELEGATION_SCOPE first;
	// consent (not the request) decides what the token receives.
	all,all_ok:=canonical_scopes("")
	testing.expect(t,all_ok && all==supported_scope_string())
	testing.expect(t,strings.has_prefix(all,DELEGATION_SCOPE+" "))
	testing.expect_value(t,len(strings.split(all," ",context.temp_allocator)),len(supported_scopes()))
	explicit,explicit_ok:=canonical_scopes(all)
	testing.expect(t,explicit_ok && explicit==all,"the full list is already canonical")
	only,only_ok:=canonical_scopes(DELEGATION_SCOPE)
	testing.expect(t,only_ok && only==DELEGATION_SCOPE,"an explicit subset is honored")
	for bad in ([]string{"mcp:chains mcp:chains","mcp:tasks:read","mcp:chains mcp:messages:write","mcp:chains\tmcp:tasks:read"}) {
		_,valid:=canonical_scopes(bad)
		testing.expect(t,!valid,bad)
	}
}

@(test)
capabilities_apps_read_is_explicit :: proc(t:^testing.T) {
	read:="mcp:chains mcp:apps:read"
	for tool in ([]string{"apps.list","apps.get","apps.runs"}) {
		testing.expect(t,scope_allows_tool(read,tool),tool)
		testing.expect(t,!scope_allows_tool("mcp:chains mcp:apps:write",tool),"write never implies read")
		testing.expect(t,!scope_allows_tool("mcp:chains mcp:projects:read mcp:projects:write mcp:artifacts:read",tool),"existing grants gain nothing")
	}
	testing.expect(t,!scope_allows_tool(read,"apps.create") && !scope_allows_tool(read,"apps.delete"))
	canonical,ok:=canonical_scopes("mcp:apps:write mcp:chains mcp:apps:read mcp:tasks:read")
	testing.expect(t,ok && canonical=="mcp:chains mcp:tasks:read mcp:apps:read mcp:apps:write")
}

@(test)
capabilities_apps_write_is_explicit :: proc(t:^testing.T) {
	write:="mcp:chains mcp:apps:write"
	for tool in ([]string{"apps.create","apps.update","apps.configure"}) {
		testing.expect(t,scope_allows_tool(write,tool),tool)
		testing.expect(t,apps_write(tool) && !apps_tool(tool),tool)
		testing.expect(t,!scope_allows_tool("mcp:chains mcp:apps:read",tool),"read never implies write")
		testing.expect(t,!scope_allows_tool("mcp:chains mcp:projects:read mcp:projects:write",tool),"existing grants gain nothing")
	}
	// No tool for grants, secret values, volumes or deletion.
	for tool in ([]string{"apps.delete","apps.grant","apps.secrets","apps.volumes"}) do testing.expect(t,!apps_write(tool) && !scope_allows_tool(write,tool),tool)
}

@(test)
apps_write_digest_binds_every_argument :: proc(t:^testing.T) {
	base:=Apps_Arguments{request_id="r",app_id="app_a",env="prod",action="bind",role="web",bridge_id="brg_a"}
	d:=apps_write_digest("apps.configure",base)
	testing.expect_value(t,apps_write_digest("apps.configure",base),d)
	testing.expect(t,apps_write_digest("apps.update",base)!=d)
	other:=base;other.bridge_id="brg_b";testing.expect(t,apps_write_digest("apps.configure",other)!=d)
	named:=base;named.fields=make(json.Object,context.temp_allocator);named.fields["name"]=json.String("A")
	renamed:=base;renamed.fields=make(json.Object,context.temp_allocator);renamed.fields["name"]=json.String("B")
	testing.expect(t,apps_write_digest("apps.update",named)!=apps_write_digest("apps.update",renamed))
	empty:=base;empty.fields=make(json.Object,context.temp_allocator);empty.fields["description"]=json.String("")
	testing.expect(t,apps_write_digest("apps.update",empty)!=apps_write_digest("apps.update",base),"an empty description is still sent")
	r1:=apps_revision("app_a","n","d",".ninjy/apps/a.json","branch","main","t1")
	testing.expect(t,len(r1)==64 && r1!=apps_revision("app_a","n","d",".ninjy/apps/a.json","tag","main","t1") && r1!=apps_revision("app_a","n","d",".ninjy/apps/a.json","branch","main","t2"))
}
