package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"
import schedule "odin_test:lib/schedule"
import topicvault "odin_test:lib/topicvault"

print_help_topic :: proc() {
	fmt.println(`ham-ctl topic create --key <slug> --scope global|project --title <question>
  [--project <id>] [--role <template-id>] [--content-file <text> | --sections-file <json>] [--pinned]
ham-ctl topic list [--project <id>] [--cursor <id>]
ham-ctl topic show <topic-id>
ham-ctl topic append <topic-id> (--content-file <text> | --sections-file <json>)
ham-ctl topic edit <topic-id> [--title <question>] [--sections-file <json> | --content-file <text> | --clear-sections] [--mark-verified]
ham-ctl topic pin <topic-id> [--unpin]

The vault must be unlocked. Agents use their current project if --project is
omitted. Operator-mode project creation requires --project. An unanswered
question needs no content file. Agent edits and pin changes return a card ID.`)
}

ctl_topic_failure :: proc(why: string) {
	fmt.println(ctl_error_json(why))
	os.exit(1)
}

ctl_topic_params :: proc(rest, args: []string) -> (string, contracts.Topic_Input) {
	verb := rest[0] if len(rest)>0 else "list"
	row := contracts.Topic_Input{
		key=option_value(args, "--key", ""), title=option_value(args, "--title", ""),
		scope=option_value(args, "--scope", ""), project_id=option_value(args, "--project", ""),
		role=option_value(args, "--role", ""), after_id=option_value(args, "--cursor", ""),
		pinned=has_flag(args, "--pinned") || (verb=="pin" && !has_flag(args, "--unpin")),
		verify=has_flag(args, "--mark-verified"),
	}
	switch verb {
	case "list", "create":
		if len(rest)>1 do ctl_topic_failure("unexpected positional arguments")
	case "show", "append", "edit", "pin":
		if len(rest)!=2 || !contracts.topic_id_valid(rest[1]) do ctl_topic_failure("a valid topic ID is required")
		row.topic_id = rest[1]
	case: ctl_topic_failure("unknown topic command")
	}
	file := option_value(args, "--content-file", "")
	sections_file := option_value(args, "--sections-file", "")
	clear := has_flag(args, "--clear-sections")
	if (has_flag(args, "--content-file") && (file=="" || strings.has_prefix(file,"--"))) ||
	   (has_flag(args, "--sections-file") && (sections_file=="" || strings.has_prefix(sections_file,"--"))) {
		ctl_topic_failure("missing topic content file path")
	}
	if (file!="" && sections_file!="") || (clear && (file!="" || sections_file!="" || verb!="edit")) do ctl_topic_failure("choose one source of topic content")
	if file!="" || sections_file!="" {
		data, err := os.read_entire_file(file if file!="" else sections_file, context.temp_allocator)
		if err != nil || len(data)>contracts.TOPIC_CONTENT_LIMIT do ctl_topic_failure("could not read topic content within size limit")
		if file!="" { row.content = string(data) } else {
			if json.unmarshal(data, &row.sections, allocator=context.temp_allocator)!=nil do ctl_topic_failure("sections file must contain a JSON array of topic sections")
			if row.sections==nil do row.sections=make([]contracts.Topic_Section,0,context.temp_allocator)
		}
	}
	row.clear_sections=clear || (sections_file!="" && len(row.sections)==0)
	return verb, row
}

ctl_v2_topic :: proc(endpoint, token: string, rest, args: []string) {
	verb, row := ctl_topic_params(rest, args)
	raw, err := json.marshal(row, allocator=context.temp_allocator)
	if err!=nil do ctl_topic_failure("could not encode topic input")
	ctl_agent_call_exit(endpoint, token, fmt.tprintf("agent.topic.%s", verb), string(raw))
}

ctl_topic_read_body :: proc(body: string, out: ^$T) -> bool {
	wire: struct {data: T}
	if json.unmarshal_string(body, &wire, allocator=context.temp_allocator)!=nil do return false
	out^=wire.data
	return true
}

ctl_hub_topic :: proc(hub: Ctl_Hub, rest, args: []string) {
	verb, input := ctl_topic_params(rest, args)
	kr, ready := ctl_read_vault_keyring(args, context.temp_allocator)
	if !ready do ctl_topic_failure("unlock the local vault keyring to read or write knowledge topics")
	path := ctl_api("knowledge-topics")
	if verb=="list" {
		body, ok := ctl_hub_request_string(hub, {method=.GET,path=path,query={{"project_id",input.project_id},{"after_id",input.after_id}}})
		if !ok do os.exit(1)
		page: contracts.Topic_Page
		if !ctl_topic_read_body(body,&page) do ctl_topic_failure("invalid topic page from Hub")
		views:=make([]contracts.Topic_View,len(page.topics),context.temp_allocator)
		for row,i in page.topics {
			v, opened:=topicvault.open(row,kr)
			if !opened do ctl_topic_failure("could not open the sealed knowledge topic")
			views[i]=v
		}
		out,_:=json.marshal(contracts.Topic_View_Page{topics=views,next_id=page.next_id,project_id=page.project_id},allocator=context.temp_allocator)
		fmt.println(string(out))
		return
	}
	w: contracts.Topic_Wire_Write
	view: contracts.Topic_View
	if verb=="create" {
		if !contracts.topic_key_valid(input.key) || strings.trim_space(input.title)=="" ||
		   (input.scope!="global" && input.scope!="project") || (input.scope=="global" && input.project_id!="") ||
		   (input.scope=="project" && (input.project_id=="" || input.key=="about-the-user")) {
			ctl_topic_failure("creation requires a slug key, question, and global or explicit project scope")
		}
		w.write.action="create"
		w.write.project_id=input.project_id
		w.write.template_id=input.role
		after:=""
		for {
			body, ok:=ctl_hub_request_string(hub,{method=.GET,path=path,query={{"project_id",input.project_id},{"after_id",after}}})
			if !ok do os.exit(1)
			page: contracts.Topic_Page
			if !ctl_topic_read_body(body,&page) do ctl_topic_failure("invalid topic page from Hub")
			for row in page.topics {
				if row.project_id!=input.project_id || row.template_id!=input.role do continue
				w.write.scope_count+=1
				current, opened:=topicvault.open(row,kr)
				if !opened do ctl_topic_failure("could not check an existing sealed topic")
				if current.header.key==input.key do ctl_topic_failure("that scope already has a topic with this key")
			}
			if page.next_id=="" do break
			if page.next_id<=after do ctl_topic_failure("invalid topic page cursor")
			after=page.next_id
		}
		view.header={key=input.key,title=input.title,pinned=input.pinned}
	} else {
		body, ok:=ctl_hub_request_string(hub,{method=.GET,path=path,query={{"topic_id",input.topic_id}}})
		if !ok do os.exit(1)
		row: contracts.Topic_Sealed
		if !ctl_topic_read_body(body,&row) do ctl_topic_failure("invalid topic from Hub")
		opened: bool
		view,opened=topicvault.open(row,kr)
		if !opened do ctl_topic_failure("could not open the sealed knowledge topic")
		if verb=="show" {
			out,_:=json.marshal(view,allocator=context.temp_allocator)
			fmt.println(string(out))
			return
		}
		w.write.topic_id=row.topic_id
		w.write.expected_revision=row.revision
		w.write.action="replace" if verb=="edit" else verb
		if input.title!="" {
			if strings.trim_space(input.title)=="" do ctl_topic_failure("topic title cannot be blank")
			view.header.title=input.title
		}
		if verb=="pin" do view.header.pinned=input.pinned
	}
	now:=schedule.format_rfc3339_utc(time.to_unix_nanoseconds(time.now())/1_000_000)
	if verb!="append" {
		view.header.last_updated=now
		if input.verify do view.header.last_verified=now
		sealed,ok:=topicvault.seal(view.header,kr)
		if !ok do ctl_topic_failure("could not seal knowledge topic header")
		w.write.header=sealed
	}
	sections:=input.sections
	if input.content!="" {
		sections=make([]contracts.Topic_Section,1,context.temp_allocator)
		sections[0]={title="Answer",claims={contracts.Topic_Claim{text=input.content}}}
	}
	if verb=="edit" && !input.clear_sections && len(input.sections)==0 && input.content=="" do sections=view.sections
	if verb=="append" && len(sections)==0 do ctl_topic_failure("append requires content or sections")
	if verb=="pin" do sections=nil
	w.write.sections=make([]string,len(sections),context.temp_allocator)
	for original,i in sections {
		if !topicvault.section_valid(original) do ctl_topic_failure("invalid topic section: each needs a title and claims with valid sources")
		section:=original
		section.last_updated=now
		sealed,ok:=topicvault.seal(section,kr)
		if !ok do ctl_topic_failure("could not seal knowledge topic section")
		w.write.sections[i]=sealed
	}
	ctl_hub_request(hub,{method=.POST,path=path,body=httpc.json_body(w)})
}
