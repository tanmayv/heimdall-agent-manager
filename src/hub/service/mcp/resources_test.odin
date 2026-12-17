#+feature dynamic-literals
package mcp

import "core:testing"
import "core:encoding/json"

@(test)
test_resource_scopes_never_imply_read_write_or_approval :: proc(t:^testing.T) {
	for resource in ([]struct {read_scope,write_scope:string,reads,writes:[]string}{
		{"mcp:chains mcp:artifacts:read","mcp:chains mcp:artifacts:write",([]string{"artifacts.list","artifacts.get","artifacts.versions","artifacts.comments.list"}),([]string{"artifacts.create","artifacts.update","artifacts.delete","artifacts.comments.create","artifacts.comments.resolve"})},
		{"mcp:chains mcp:memories:read","mcp:chains mcp:memories:write",([]string{"memories.list","memories.get"}),([]string{"memories.create","memories.update","memories.archive"})},
		{"mcp:chains mcp:projects:read","mcp:chains mcp:projects:write",([]string{"projects.list","projects.get"}),([]string{"projects.create","projects.update","projects.archive"})},
		{"mcp:chains mcp:issues:read","mcp:chains mcp:issues:write",([]string{"issues.list","issues.get"}),([]string{"issues.create","issues.update","issues.delete","issues.comment"})},
	}) {
		for tool in resource.reads {testing.expect(t,scope_allows_tool(resource.read_scope,tool));testing.expect(t,!scope_allows_tool(resource.write_scope,tool))}
		for tool in resource.writes {testing.expect(t,scope_allows_tool(resource.write_scope,tool));testing.expect(t,!scope_allows_tool(resource.read_scope,tool));testing.expect(t,!scope_allows_tool(DELEGATION_SCOPE,tool))}
		testing.expect(t,!scope_allows_tool(resource.write_scope,"memories.approve"))
	}
}

// REQ-ART-P5: versions/comments.list are reads; a new version and the comment
// tools are guarded by base_version or nothing, never expected_revision; their
// digests bind every input that changes the write.
@(test)
test_artifact_version_and_comment_tools :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	for tool in ([]string{"artifacts.versions","artifacts.comments.list","artifacts.comments.create","artifacts.comments.resolve"}) {testing.expect(t,resource_tool(tool));testing.expect_value(t,resource_kind(tool),"artifact")}
	for tool in ([]string{"artifacts.versions","artifacts.comments.list"}) do testing.expect(t,!resource_write(tool))
	for tool in ([]string{"artifacts.comments.create","artifacts.comments.resolve","artifacts.update"}) do testing.expect(t,resource_write(tool))
	rename:=Resource_Arguments{id="art_a",request_id="r"}
	version:=rename;version.base_version=2
	for key,i in RESOURCE_KEYS do if key=="base_version" do version.present|=u64(1)<<u64(i)
	testing.expect(t,resource_revision_guarded("artifacts.update",rename))
	testing.expect(t,!resource_revision_guarded("artifacts.update",version))
	testing.expect(t,!resource_revision_guarded("artifacts.comments.resolve",rename))
	testing.expect(t,resource_revision_guarded("artifacts.delete",rename))
	// Version digests bind base_version, content and change_summary.
	version.fields=json.Object{"content"=json.String("v3")}
	digest:=resource_write_digest(version)
	other:=version;other.base_version=3;testing.expect(t,resource_write_digest(other)!=digest)
	other=version;other.fields=json.Object{"content"=json.String("v3"),"change_summary"=json.String("why")};testing.expect(t,resource_write_digest(other)!=digest)
	// Comment digests bind anchor structure, quotes, mentions and the thread.
	set :: proc(a:^Resource_Arguments,keys:..string) {for key in keys do for k,i in RESOURCE_KEYS do if k==key do a.present|=u64(1)<<u64(i)}
	comment:=Resource_Arguments{id="art_a",request_id="c",anchor_kind="text",anchor=json.Object{"line_start"=json.Integer(1)},fields=json.Object{"body"=json.String("b"),"text_quote"=json.String("q")}}
	set(&comment,"artifact_id","request_id","body","anchor_kind","anchor","text_quote")
	base:=resource_write_digest(comment)
	moved:=comment;moved.anchor=json.Object{"line_start"=json.Integer(2)};testing.expect(t,resource_write_digest(moved)!=base)
	quoted:=comment;quoted.fields=json.Object{"body"=json.String("b"),"text_quote"=json.String("other")};testing.expect(t,resource_write_digest(quoted)!=base)
	mentioned:=comment;mentioned.mentions=[]Resource_Mention{{"instance","inst_a"}};testing.expect(t,resource_write_digest(mentioned)!=base)
	reordered:=comment;reordered.anchor=json.Object{"line_start"=json.Integer(1)};testing.expect_value(t,resource_write_digest(reordered),base)
	resolve:=Resource_Arguments{id="art_a",request_id="s",thread_id="ath_a"};set(&resolve,"artifact_id","request_id","thread_id")
	reopen:=resolve;reopen.reopen=true;testing.expect(t,resource_write_digest(reopen)!=resource_write_digest(resolve))
}

@(test)
test_resource_digest_is_key_order_independent_and_reads_do_not_change_retries :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	a:=Resource_Arguments{request_id="request",fields=json.Object{"title"=json.String("Title"),"body"=json.String("Body")}}
	digest:=resource_write_digest(a)
	a.fields=json.Object{"body"=json.String("Body"),"title"=json.String("Title")};a.cursor="unrelated paging";a.limit=100
	testing.expect_value(t,resource_write_digest(a),digest)
	a.fields["body"]=json.String("Different");testing.expect(t,resource_write_digest(a)!=digest)
}

@(test)
test_resource_device_results_bind_nested_issue_comments_and_project_paths :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	comment:=json.Object{"comment_id"=json.String("icmt_a"),"issue_id"=json.String("iss_a"),"body"=json.String("sealed"),"author_id"=json.String("owner")}
	row:=json.Object{"issue_id"=json.String("iss_a"),"title"=json.String("sealed"),"comments"=json.Array{comment},"comments_next_cursor"=json.String("cursor")}
	data:=Control_Data{records_kind="issue",records=[]json.Object{row}}
	encoded,_:=json.marshal(data,allocator=context.temp_allocator);value,_:=json.parse_string(string(encoded),parse_integers=true,allocator=context.temp_allocator)
	root,_:=value.(json.Object);rows,_:=root["records"].(json.Array);actual,_:=rows[0].(json.Object);comments,_:=actual["comments"].(json.Array);actual_comment,_:=comments[0].(json.Object)
	actual["title"]=json.String("Readable");actual_comment["body"]=json.String("Readable comment")
	valid,_:=json.marshal(root,allocator=context.temp_allocator);testing.expect(t,control_result_ok(data,string(valid)))
	actual_comment["author_id"]=json.String("forged_author");bad,_:=json.marshal(root,allocator=context.temp_allocator);testing.expect(t,!control_result_ok(data,string(bad)))
	actual_comment["author_id"]=json.String("owner");actual["comments_next_cursor"]=json.String("forged_cursor");bad,_=json.marshal(root,allocator=context.temp_allocator);testing.expect(t,!control_result_ok(data,string(bad)))
	path:=json.Object{"bridge_id"=json.String("brg_a"),"path"=json.String("/owned"),"is_validated"=json.Boolean(false),"last_validated_at"=json.String(""),"updated_at"=json.String("")}
	project_row:=json.Object{"project_id"=json.String("proj_a"),"name"=json.String("sealed"),"bridge_paths"=json.Array{path}}
	project_data:=Control_Data{records_kind="project",records=[]json.Object{project_row}}
	encoded,_=json.marshal(project_data,allocator=context.temp_allocator);value,_=json.parse_string(string(encoded),parse_integers=true,allocator=context.temp_allocator)
	root,_=value.(json.Object);rows,_=root["records"].(json.Array);actual,_=rows[0].(json.Object);actual["name"]=json.String("Readable project")
	valid,_=json.marshal(root,allocator=context.temp_allocator);testing.expect(t,control_result_ok(project_data,string(valid)))
	paths,_:=actual["bridge_paths"].(json.Array);forged,_:=paths[0].(json.Object);forged["path"]=json.String("/forged")
	bad,_=json.marshal(root,allocator=context.temp_allocator);testing.expect(t,!control_result_ok(project_data,string(bad)))
}

// A memory agent_id wraps the established scope digest: writes without one keep
// their stored digests, and a different agent is a different write.
@(test)
test_resource_digest_memory_agent_scope_is_additive :: proc(t:^testing.T) {
	a:=Resource_Arguments{request_id="r",memory_scope="global",template_id="tmpl_reviewer",fields=json.Object{"body"=json.String("Body")}}
	defer delete(a.fields)
	base:=a
	base.memory_scope="";base.template_id=""
	established:=resource_digest(struct {base, scope, project_id, template_id: string}{resource_write_digest(base), "global", "", "tmpl_reviewer"})
	testing.expect_value(t,resource_write_digest(a),established)
	a.agent_id="agt_a";with_agent:=resource_write_digest(a)
	testing.expect(t,with_agent!=established)
	a.agent_id="agt_b";testing.expect(t,resource_write_digest(a)!=with_agent)
}
