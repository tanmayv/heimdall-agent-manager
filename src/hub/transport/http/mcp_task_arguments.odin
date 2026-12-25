package http

import "core:encoding/json"
import "core:strings"
import "core:crypto"
import mcp "odin_test:hub/service/mcp"
import vault "odin_test:lib/vault"

mcp_task_write_arguments :: proc(tool:string,value:json.Value)->(mcp.Control_Arguments,bool) {
	obj,typed:=mcp_arguments_object(value)
	if !typed do return mcp_not_object()
	allowed:[]string
	switch tool {
	case "tasks.create":allowed=[]string{"chain_id","request_id","title","description","goal","acceptance","assignee_agent_id","bridge_id","reviewers","depends_on","requires_user_approval","priority","runner"}
	case "tasks.update":allowed=[]string{"chain_id","task_id","request_id","expected_revision","reason","title","description","goal","acceptance","assignee_agent_id","bridge_id","reviewers","depends_on","requires_user_approval","priority","runner"}
	case "tasks.control":allowed=[]string{"chain_id","task_id","request_id","expected_revision","action","reason"}
	case "chains.configure":allowed=[]string{"chain_id","request_id","expected_revision","action","agent_id","bridge_id","provider","model","provider_profile","provider_group_id","provider_group_strategy","roles","capacity","paused","max_parallel","review_reserve","runner"}
	case "chains.update":allowed=[]string{"chain_id","request_id","expected_revision","title","description","action","work_revision","summary"}
	case:return mcp_refuse("unknown tool")
	}
	mask:u64
	for key,v in obj {
		known:=false
		for k in allowed do if key==k do known=true
		if !known do return mcp_extra_field(key)
		for k,i in mcp.TASK_TOOL_KEYS do if key==k do mask|=u64(1)<<u64(i)
		switch key {
		case "capacity":n,ok:=v.(json.Integer);if !ok || n<1 || n>8 do return mcp_bad_field(key)
		// Ranges between the two caps are validated by the chain service.
		case "max_parallel","review_reserve":n,ok:=v.(json.Integer);if !ok || n<0 || n>64 do return mcp_bad_field(key)
		case "work_revision":n,ok:=v.(json.Integer);if !ok || n<0 do return mcp_bad_field(key)
		case "requires_user_approval","paused":if _,ok:=v.(json.Boolean);!ok do return mcp_bad_field(key)
		case "acceptance","reviewers","depends_on","roles":
			items,ok:=v.(json.Array)
			if !ok || len(items)>100 || key=="acceptance" && (len(items)<1 || len(items)>20) do return mcp_bad_field(key)
			for item in items {
				s,is_text:=item.(json.String);if !is_text || len(s)<1 do return mcp_bad_field(key)
				if key=="acceptance" {if len(s)>200 || strings.trim_space(string(s))=="" do return mcp_bad_field(key)} else if len(s)>256 || !vault.valid_id_value(string(s)) do return mcp_bad_field(key)
			}
		case:
			s,ok:=v.(json.String);if !ok do return mcp_bad_field(key)
			limit:=256
			switch key {case "title":limit=500;case "goal":limit=2000;case "description","reason","summary":limit=20000}
			if len(s)>limit do return mcp_bad_field(key)
			if key=="title" || key=="goal" || key=="reason" || key=="summary" {if strings.trim_space(string(s))=="" do return mcp_bad_field(key)}
		}
	}
	encoded,err:=json.marshal(obj,allocator=context.temp_allocator)
	defer if len(encoded)>0 do crypto.zero_explicit(raw_data(encoded),len(encoded))
	if err!=nil do return mcp_refuse("arguments could not be read")
	args:mcp.Task_Tool_Arguments
	if json.unmarshal(encoded,&args,.JSON,context.temp_allocator)!=nil do return mcp_refuse("arguments could not be read")
	accepted:=false
	defer if !accepted {
		for text in ([]string{args.title,args.description,args.goal,args.reason,args.summary}) do if text!="" do crypto.zero_explicit(raw_data(text),len(text))
		for text in args.acceptance do if text!="" do crypto.zero_explicit(raw_data(text),len(text))
	}
	args.present=mask
	if mcp.task_argument_present(args,"priority") && args.priority!="p0" && args.priority!="p1" && args.priority!="p2" do return mcp_bad_field("priority")
	if args.request_id=="" || !vault.valid_id_value(args.request_id) do return mcp_need_field(obj,"request_id")
	if !mcp.control_id_ok(args.chain_id) do return mcp_need_field(obj,"chain_id")
	if tool=="tasks.update" || tool=="tasks.control" {if len(args.task_id)<=5 || !strings.has_prefix(args.task_id,"task_") || !vault.valid_id_value(args.task_id) do return mcp_need_field(obj,"task_id")}
	if tool!="tasks.create" && (len(args.expected_revision)!=64 || !vault.is_lower_hex(args.expected_revision)) do return mcp_need_field(obj,"expected_revision")
	if mcp.task_argument_present(args,"runner") && args.runner!="bridge" && args.runner!="external" do return mcp_bad_field("runner")
	// An external agent works from anywhere: it has no bridge to pin.
	if (tool=="tasks.create" || tool=="tasks.update") && args.runner=="external" && mcp.task_argument_present(args,"bridge_id") do return mcp_extra_field("bridge_id")
	if tool=="tasks.create" {if field,missing:=mcp_missing_field(obj,"title","goal","acceptance");missing do return mcp_need_field(obj,field)}
	if tool=="tasks.update" && len(obj)<5 do return mcp_no_change()
    if tool=="tasks.update" && (mcp.task_argument_present(args,"goal") || mcp.task_argument_present(args,"acceptance")) && args.reason=="" do return mcp_need_field(obj,"reason")
	if tool=="tasks.control" {
		valid:=false
		for action in ([]string{"publish","cancel","reopen","answer","hold","release","recheck"}) do if action==args.action do valid=true
		if !valid do return mcp_need_field(obj,"action")
		if (args.action=="hold" || args.action=="cancel" || args.action=="answer") && args.reason=="" do return mcp_need_field(obj,"reason")
	}
	if tool=="chains.configure" {
		if args.action!="publish" && args.action!="fleet" && args.action!="caps" do return mcp_need_field(obj,"action")
		has_caps:=mcp.task_argument_present(args,"max_parallel") || mcp.task_argument_present(args,"review_reserve")
		if args.action!="caps" && has_caps do return mcp_extra_field("max_parallel" if mcp.task_argument_present(args,"max_parallel") else "review_reserve")
		if args.action=="caps" {
			if !has_caps do return mcp_refuse("max_parallel or review_reserve is required")
			for key in obj do if key!="chain_id" && key!="request_id" && key!="expected_revision" && key!="action" && key!="max_parallel" && key!="review_reserve" do return mcp_extra_field(key)
		}
		// Whether provider/model are required or refused depends on the bridge's
		// Fleet settings, which the mutation reads in its transaction.
		if args.action=="fleet" && args.agent_id=="" do return mcp_need_field(obj,"agent_id")
		if args.action!="fleet" && mcp.task_argument_present(args,"runner") do return mcp_extra_field("runner")
		// An external row needs no bridge: runner external alone switches it.
		if args.action=="fleet" && args.bridge_id=="" && args.runner!="external" do return mcp_need_field(obj,"bridge_id")
		if args.action=="fleet" && args.bridge_id=="" {
			for key in ([]string{"provider","model","provider_profile","provider_group_id","provider_group_strategy"}) do if mcp.task_argument_present(args,key) do return mcp_refuse(strings.concatenate({key," needs bridge_id"},context.temp_allocator))
		}
		if args.action=="publish" {for key in obj do if key!="chain_id" && key!="request_id" && key!="expected_revision" && key!="action" do return mcp_extra_field(key)}
	}
	if tool=="chains.update" {
		// One call either edits the text or changes the status, never both.
		edits:=mcp.task_argument_present(args,"title") || mcp.task_argument_present(args,"description")
		finishes:=mcp.task_argument_present(args,"work_revision") || mcp.task_argument_present(args,"summary")
		edit_field:="title" if mcp.task_argument_present(args,"title") else "description"
		finish_field:="work_revision" if mcp.task_argument_present(args,"work_revision") else "summary"
		switch args.action {
		case "":
			if mcp.task_argument_present(args,"action") do return mcp_bad_field("action")
			if finishes do return mcp_extra_field(finish_field)
			if !edits do return mcp_refuse("title, description or action is required")
		case "complete":
			if edits do return mcp_extra_field(edit_field)
			if args.summary=="" do return mcp_need_field(obj,"summary")
			if !mcp.task_argument_present(args,"work_revision") do return mcp_need_field(obj,"work_revision")
		case "cancel","archive","reopen":
			if edits do return mcp_extra_field(edit_field)
			if finishes do return mcp_extra_field(finish_field)
		case:return mcp_bad_field("action")
		}
	}
	accepted=true
	return {task_write=args},true
}
