package vault

import "core:testing"

@(test)
control_scopes_canonical_and_versioned :: proc(t:^testing.T) {
	testing.expect(t,control_consent_version("mcp:chains")==1)
	scope:="mcp:chains mcp:tasks:read mcp:tasks:write mcp:artifacts:read"
	testing.expect(t,control_scopes_valid(scope) && control_consent_version(scope)==2)
	testing.expect(t,control_scope_has(scope,"mcp:tasks:write"))
	testing.expect(t,!control_scope_has(scope,"mcp:instances:control"))
	testing.expect(t,control_scope_subset("mcp:chains mcp:tasks:read",scope))
	testing.expect(t,!control_scope_subset(scope,"mcp:chains"))
	for bad in ([]string{"","mcp:tasks:read","mcp:chains ","mcp:chains  mcp:tasks:read","mcp:chains mcp:tasks:read mcp:tasks:read","mcp:chains mcp:tasks:write mcp:tasks:read","mcp:chains mcp:unknown","mcp:chains mcp:messages:write"}) {
		testing.expect(t,!control_scopes_valid(bad),bad)
		testing.expect(t,control_consent_version(bad)==0,bad)
	}
	testing.expect(t,control_consent_domain(1)!=control_consent_domain(2))
	testing.expect(t,control_consent_domain(3)=="")
}

// Apps capabilities are appended: every scope string signed before them keeps
// exactly its rights, write never implies read, and they sort after messaging.
@(test)
control_scopes_apps_appended_without_implication :: proc(t:^testing.T) {
	legacy::"mcp:chains mcp:tasks:read mcp:tasks:write mcp:agents:read mcp:agents:write mcp:instances:read mcp:instances:control mcp:memories:read mcp:memories:write mcp:projects:read mcp:projects:write mcp:issues:read mcp:issues:write mcp:artifacts:read mcp:artifacts:write mcp:chains:message"
	testing.expect(t,control_scopes_valid(legacy) && control_consent_version(legacy)==2)
	for capability in ([]string{"mcp:apps:read","mcp:apps:write"}) do testing.expect(t,!control_scope_has(legacy,capability),capability)
	testing.expect(t,control_scopes_valid(legacy+" mcp:apps:read mcp:apps:write"))
	write:="mcp:chains mcp:apps:write"
	testing.expect(t,control_scopes_valid(write) && !control_scope_has(write,"mcp:apps:read"))
	testing.expect(t,!control_scope_subset("mcp:chains mcp:apps:read",write))
	for bad in ([]string{"mcp:chains mcp:apps:write mcp:apps:read","mcp:chains mcp:apps:read mcp:chains:message","mcp:chains mcp:apps:*","mcp:chains mcp:apps"}) do testing.expect(t,!control_scopes_valid(bad),bad)
	testing.expect(t,control_job_scope_ok("mcp:chains mcp:apps:read","apps.list","read") && control_job_scope_ok("mcp:chains mcp:apps:read","apps.get","read"))
	for denied in ([]string{"mcp:chains",write,"mcp:chains mcp:projects:read"}) do testing.expect(t,!control_job_scope_ok(denied,"apps.get","read"),denied)
	testing.expect(t,!control_job_scope_ok("mcp:chains mcp:apps:read","apps.get","seal_resource"))
	testing.expect(t,!control_job_scope_ok("mcp:chains mcp:apps:read","apps.runs","read"),"runs relay nothing")
	testing.expect(t,control_catalog_tool_kind("apps.get")=="app" && control_catalog_tool_kind("apps.runs")=="")
}

// apps.create/apps.update seal only name and description under mcp:apps:write;
// apps.configure and apps.control relay nothing.
@(test)
control_job_scope_apps_write_seals_text_only :: proc(t:^testing.T) {
	write:="mcp:chains mcp:apps:write"
	for tool in ([]string{"apps.create","apps.update"}) {
		testing.expect(t,control_job_scope_ok(write,tool,"seal_resource"),tool)
		testing.expect(t,!control_job_scope_ok("mcp:chains mcp:apps:read",tool,"seal_resource"),tool)
		testing.expect(t,!control_job_scope_ok(write,tool,"read"),tool)
		kind,keys:=control_resource_limits(tool)
		testing.expect(t,kind=="app" && len(keys)==2 && keys[0]=="name" && keys[1]=="description",tool)
	}
	for tool in ([]string{"apps.configure","apps.control"}) {
		testing.expect(t,!control_job_scope_ok(write,tool,"seal_resource") && !control_job_scope_ok(write,tool,"read"),tool)
		kind,_:=control_resource_limits(tool);testing.expect_value(t,kind,"")
	}
}

// Skills capabilities are appended after topics: every scope string signed
// before them keeps exactly its rights, write never implies read, and only
// skills.list/skills.get relay sealed text (title, description, body).
@(test)
control_scopes_skills_appended_without_implication :: proc(t:^testing.T) {
	legacy::"mcp:chains mcp:tasks:read mcp:tasks:write mcp:agents:read mcp:agents:write mcp:instances:read mcp:instances:control mcp:memories:read mcp:memories:write mcp:projects:read mcp:projects:write mcp:issues:read mcp:issues:write mcp:artifacts:read mcp:artifacts:write mcp:chains:message mcp:apps:read mcp:apps:write mcp:topics:read mcp:topics:write"
	testing.expect(t,control_scopes_valid(legacy) && control_consent_version(legacy)==2)
	for capability in ([]string{"mcp:skills:read","mcp:skills:write"}) do testing.expect(t,!control_scope_has(legacy,capability),capability)
	testing.expect(t,control_scopes_valid(legacy+" mcp:skills:read mcp:skills:write"))
	write:="mcp:chains mcp:skills:write"
	testing.expect(t,control_scopes_valid(write) && !control_scope_has(write,"mcp:skills:read"))
	testing.expect(t,!control_scope_subset("mcp:chains mcp:skills:read",write))
	for bad in ([]string{"mcp:chains mcp:skills:write mcp:skills:read","mcp:chains mcp:skills:read mcp:topics:read","mcp:chains mcp:skills"}) do testing.expect(t,!control_scopes_valid(bad),bad)
	read::"mcp:chains mcp:skills:read"
	testing.expect(t,control_job_scope_ok(read,"skills.list","read") && control_job_scope_ok(read,"skills.get","read"))
	for denied in ([]string{"mcp:chains",write,"mcp:chains mcp:memories:read"}) do testing.expect(t,!control_job_scope_ok(denied,"skills.get","read"),denied)
	testing.expect(t,!control_job_scope_ok(read,"skills.get","seal_resource"))
	for tool in ([]string{"skills.usage","skills.install"}) do testing.expect(t,!control_job_scope_ok(read+" mcp:skills:write",tool,"read") && !control_job_scope_ok(read+" mcp:skills:write",tool,"seal_resource"),tool)
	testing.expect(t,control_catalog_tool_kind("skills.list")=="skill" && control_catalog_tool_kind("skills.usage")=="")
	kind,known:=control_catalog_kind("skill");testing.expect(t,known && kind==.Skill)
	fields,text:=control_record_fields(.Skill)
	testing.expect(t,len(fields)==7 && len(text)==3 && text[2]=="body")
}
