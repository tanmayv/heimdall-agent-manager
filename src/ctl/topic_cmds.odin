package main

import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"
import schedule "odin_test:lib/schedule"
import topicvault "odin_test:lib/topicvault"
import vault "odin_test:lib/vault"

ctl_topic_value_flag :: proc(flag: string) -> bool {
	switch flag {
	case "--key", "--content-file", "--sections-file", "--session-cookie-file": return true
	}
	return false
}

print_help_topic :: proc() {
	fmt.println(`ham-ctl topic create --key <slug> --scope global|project --title <question>
  [--project <id>] [--role <template-id>] [--content-file <text> | --sections-file <json>] [--pinned]
ham-ctl topic list [--project <id>] [--cursor <id>] [--include-archived]
ham-ctl topic show <topic-id> [--include-archived]
ham-ctl topic append <topic-id> (--content-file <text> | --sections-file <json>)
ham-ctl topic edit <topic-id> [--title <question>] [--sections-file <json> | --content-file <text> | --clear-sections] [--mark-verified]
ham-ctl topic batch --file <json> [--reason <text>]
ham-ctl topic pin <topic-id> [--unpin]
ham-ctl topic archive <topic-id>... [--reason <text>]
ham-ctl topic unarchive <topic-id> [--reason <text>]

The vault must be unlocked. Agents use their current project if --project is
omitted. Operator-mode project creation requires --project. An unanswered
question needs no content file. Agent edits, pin and archive changes return a card ID. An archive batch
(up to 64 topics) returns one card. Archived topics can be restored.

Batch files are JSON arrays of 1–64 entries. Actions:
  {"action":"replace","topic_id":"ktop_123","expected_revision":2,"content":"New answer"}
  {"action":"metadata","topic_id":"ktop_456","expected_revision":1,"title":"New question","verify":true}
  {"action":"create","scope":"global","key":"new-question","title":"New question"}
Replace also accepts "sections" (the same shape as --sections-file) or
"clear_sections":true. Create accepts "content", "sections", "pinned", "role",
and "project_id" when applicable. Get revisions with topic show. An agent batch
creates one approval card. Owners apply directly. Any failed entry rejects the whole batch.

For owner edits outside agent mode, use an existing OIDC browser session:
  ham-ctl topic list --hub-url https://hub.example --session-cookie-file <file>
The file holds only the session cookie value, not a legacy or bearer token.`)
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
		verify=has_flag(args, "--mark-verified"), include_archived=has_flag(args, "--include-archived"),
	}
	switch verb {
	case "list", "create":
		if len(rest)>1 do ctl_topic_failure("unexpected positional arguments")
	case "archive", "unarchive":
		if !contracts.topic_archive_ids_valid(rest[1:], verb=="archive") do ctl_topic_failure("supply valid, distinct topic IDs (archive: 1–64, unarchive: 1)")
		row.topic_ids = rest[1:]
		row.reason = option_value(args, "--reason", "")
		if has_flag(args, "--reason") && (strings.trim_space(row.reason)=="" || strings.has_prefix(row.reason,"--")) do ctl_topic_failure("missing topic archive reason")
	case "show", "append", "edit", "pin":
		if len(rest)!=2 || !contracts.topic_id_valid(rest[1]) do ctl_topic_failure("a valid topic ID is required")
		row.topic_id = rest[1]
	case: ctl_topic_failure("unknown topic command")
	}
	if row.include_archived && verb!="list" && verb!="show" do ctl_topic_failure("--include-archived only applies to list or show")
	if has_flag(args, "--reason") && !contracts.topic_archive_action(verb) do ctl_topic_failure("--reason only applies to archive or unarchive")
	file := option_value(args, "--content-file", "")
	sections_file := option_value(args, "--sections-file", "")
	clear := has_flag(args, "--clear-sections")
	if (has_flag(args, "--content-file") && (file=="" || strings.has_prefix(file,"--"))) ||
	   (has_flag(args, "--sections-file") && (sections_file=="" || strings.has_prefix(sections_file,"--"))) {
		ctl_topic_failure("missing topic content file path")
	}
	if (file!="" && sections_file!="") || (clear && (file!="" || sections_file!="" || verb!="edit")) do ctl_topic_failure("choose one source of topic content")
	if (file!="" || sections_file!="") && contracts.topic_archive_action(verb) do ctl_topic_failure("archive commands do not accept topic content")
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
	if len(rest) > 0 && rest[0] == "batch" {
		input := ctl_topic_batch_params(rest, args)
		raw, err := json.marshal(input, allocator=context.temp_allocator)
		if err != nil || len(raw) > contracts.TOPIC_BATCH_BODY_LIMIT do ctl_topic_failure("could not encode topic batch within its size limit")
		ctl_agent_call_exit(endpoint, token, "agent.topic.batch", string(raw))
		return
	}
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

Ctl_Topic_Hub :: struct {
	url: httpc.Url,
	headers: [3]httpc.Header,
}

ctl_topic_hub_make :: proc(base, session, user: string) -> (Ctl_Topic_Hub, bool) {
	raw := strings.trim_space(session)
	raw = strings.trim_prefix(raw,"__Host-heimdall_session=")
	if len(raw)<32 || len(raw)>128 || user=="" do return {},false
	for c in transmute([]u8)raw {
		if !(c>='a' && c<='z') && !(c>='A' && c<='Z') && !(c>='0' && c<='9') && c!='-' && c!='_' do return {},false
	}
	url, err := httpc.parse_url(base)
	if err!=.None do return {},false
	canonical, build_err := httpc.build_url(url, allocator=context.temp_allocator)
	if build_err!=.None || !strings.has_prefix(canonical,"https://") do return {},false
	end := strings.index_any(canonical[len("https://"):],"/?#")
	origin := canonical if end<0 else canonical[:len("https://")+end]
	return {url=url,headers={
		{name="Cookie",value=strings.concatenate({"__Host-heimdall_session=",raw},context.temp_allocator)},
		{name="Origin",value=origin},
		{name="X-Heimdall-Expected-User",value=user},
	}},true
}

// Unlike legacy ctl_hub_request_string, never decode a non-2xx response as
// data. Return the refusal to the command so all failures have a nonzero exit.
ctl_topic_fetch :: proc(hub: Ctl_Topic_Hub, req: Ctl_Request, batch := false) -> (body, failure: string) {
	send := ctl_hub_send if ctl_hub_send!=nil else httpc.send
	headers := hub.headers
	resp,err := send({
		method=req.method,url=hub.url,path=req.path,query=req.query,body=req.body,
		headers=headers[:],timeout_ms=httpc.DEFAULT_TIMEOUT_MS,
	},context.allocator)
	defer httpc.response_destroy(&resp)
	if err!=.None do return "", "could not reach the Hub"
	if resp.status<200 || resp.status>=300 {
		// Only format the batch's typed, non-content error fields.
		if batch {
			if why := topicvault.batch_error_message(httpc.text(resp)); why != "" do return "", why
		}
		// Do not echo a server response body into a shell error.
		if api, ok := contracts.wire_error_parse(httpc.text(resp),context.temp_allocator); ok {
			return "",fmt.tprintf("Hub refused knowledge topic request (HTTP %d, %s)",resp.status,api.code)
		}
		return "",fmt.tprintf("Hub refused knowledge topic request (HTTP %d)",resp.status)
	}
	return strings.clone(httpc.text(resp),context.temp_allocator),""
}

ctl_topic_encode :: proc(value: $T) -> (string,string) {
	data,err := json.marshal(value,allocator=context.temp_allocator)
	if err!=nil do return "", "could not encode topic output"
	return string(data),""
}

ctl_hub_topic_run :: proc(hub: Ctl_Topic_Hub, verb: string, input: contracts.Topic_Input, kr: ^vault.Vault_Keyring) -> (string,string) {
	path := ctl_api("knowledge-topics")
	if contracts.topic_archive_action(verb) {
		w, failure := topicvault.archive_write(verb, input, kr)
		if failure!="" do return "",failure
		return ctl_topic_fetch(hub,{method=.POST,path=path,body=httpc.json_body(w)})
	}
	include := "true" if input.include_archived else ""
	if verb=="list" {
		body, failure := ctl_topic_fetch(hub, {method=.GET,path=path,query={{"project_id",input.project_id},{"after_id",input.after_id},{"include_archived",include}}})
		if failure!="" do return "",failure
		page: contracts.Topic_Page
		if !ctl_topic_read_body(body,&page) do return "","invalid topic page from Hub"
		views:=make([]contracts.Topic_View,len(page.topics),context.temp_allocator)
		for row,i in page.topics {
			views[i],_=topicvault.open(row,kr)
		}
		return ctl_topic_encode(contracts.Topic_View_Page{topics=views,next_id=page.next_id,project_id=page.project_id})
	}
	w: contracts.Topic_Wire_Write
	view: contracts.Topic_View
	if verb=="create" {
		if !contracts.topic_key_valid(input.key) || strings.trim_space(input.title)=="" ||
		   (input.scope!="global" && input.scope!="project") || (input.scope=="global" && input.project_id!="") ||
		   (input.scope=="project" && (input.project_id=="" || input.key=="about-the-user")) {
			return "","creation requires a slug key, question, and global or explicit project scope"
		}
		w.write.action="create"
		w.write.project_id=input.project_id
		w.write.template_id=input.role
		tag, tag_ok:=topicvault.key_tag(input.key,input.project_id,input.role,kr)
		sealed_key,key_ok:=vault.seal_string(input.key,kr,context.temp_allocator)
		if !tag_ok || !key_ok do return "","could not derive and seal the knowledge topic key"
		w.write.key_tag=tag
		w.write.sealed_key=sealed_key
		view.header={key=input.key,title=input.title,pinned=input.pinned}
	} else {
		body, failure:=ctl_topic_fetch(hub,{method=.GET,path=path,query={{"topic_id",input.topic_id},{"include_archived",include}}})
		if failure!="" do return "",failure
		row: contracts.Topic_Sealed
		if !ctl_topic_read_body(body,&row) || row.topic_id!=input.topic_id do return "","invalid topic from Hub"
		opened: bool
		view,opened=topicvault.open(row,kr)
		if !opened do return "","could not open the sealed knowledge topic"
		if verb=="show" do return ctl_topic_encode(view)
		w.write.topic_id=row.topic_id
		w.write.expected_revision=row.revision
		w.write.action="replace" if verb=="edit" else verb
		if input.title!="" {
			if strings.trim_space(input.title)=="" do return "","topic title cannot be blank"
			view.header.title=input.title
		}
		if verb=="pin" do view.header.pinned=input.pinned
	}
	now:=schedule.format_rfc3339_utc(time.to_unix_nanoseconds(time.now())/1_000_000)
	defer delete(now)
	stamp:=now if now>=view.header.last_updated else view.header.last_updated
	if verb!="append" {
		view.header.last_updated=stamp
		if input.verify do view.header.last_verified=now
		sealed,ok:=topicvault.seal_header(view.header,kr)
		if !ok do return "","could not seal knowledge topic header"
		w.write.header=sealed
	} else {
		sealed,ok:=topicvault.seal(stamp,kr)
		if !ok do return "","could not seal knowledge topic timestamp"
		w.write.freshness=sealed
	}
	sections:=input.sections
	if input.content!="" {
		sections=make([]contracts.Topic_Section,1,context.temp_allocator)
		sections[0]={title="Answer",claims={contracts.Topic_Claim{text=input.content}}}
	}
	if verb=="edit" && !input.clear_sections && len(input.sections)==0 && input.content=="" do w.write.action="metadata"
	if verb=="append" && len(sections)==0 do return "","append requires content or sections"
	if verb=="pin" do sections=nil
	w.write.sections=make([]string,len(sections),context.temp_allocator)
	for original,i in sections {
		if !topicvault.section_valid(original) do return "","invalid topic section: each needs a title and claims with valid sources"
		section:=original
		section.last_updated=now
		sealed,ok:=topicvault.seal(section,kr)
		if !ok do return "","could not seal knowledge topic section"
		w.write.sections[i]=sealed
	}
	return ctl_topic_fetch(hub,{method=.POST,path=path,body=httpc.json_body(w)})
}

ctl_hub_topic :: proc(rest,args: []string) {
	if has_flag(args,"--help") || has_flag(args,"-h") || (len(rest)>0 && rest[0]=="help") { print_help_topic(); return }
	verb: string
	input: contracts.Topic_Input
	batch: contracts.Topic_Batch_Input
	if len(rest) > 0 && rest[0] == "batch" {
		verb = "batch"
		batch = ctl_topic_batch_params(rest, args)
	} else {
		verb, input = ctl_topic_params(rest, args)
	}
	kr, ready := ctl_read_vault_keyring(args, context.temp_allocator)
	if !ready do ctl_topic_failure("unlock the local vault keyring to read or write knowledge topics")
	file := option_value(args,"--session-cookie-file","")
	if file=="" do ctl_topic_failure("owner topic mode requires --session-cookie-file with an active Hub session cookie")
	raw,err := os.read_entire_file(file,context.temp_allocator)
	if err!=nil do ctl_topic_failure("could not read the Hub session cookie file")
	hub,ok := ctl_topic_hub_make(hub_user_mode_url(args),string(raw),vault.keyring_user_id(kr))
	if len(raw)>0 do crypto.zero_explicit(raw_data(raw),len(raw))
	if !ok do ctl_topic_failure("expected an HTTPS Hub URL and a valid session cookie")
	body, failure: string
	if verb == "batch" {
		body, failure = ctl_hub_topic_batch_run(hub, batch, kr)
	} else {
		body, failure = ctl_hub_topic_run(hub,verb,input,kr)
	}
	if failure!="" do ctl_topic_failure(failure)
	fmt.println(body)
}

ctl_topic_batch_params :: proc(rest, args: []string) -> contracts.Topic_Batch_Input {
	file := option_value(args, "--file", "")
	reason := option_value(args, "--reason", "")
	if len(rest) != 1 || file == "" || strings.has_prefix(file, "--") do ctl_topic_failure("topic batch requires --file <json>")
	if has_flag(args, "--reason") && (strings.trim_space(reason) == "" || strings.has_prefix(reason, "--")) do ctl_topic_failure("missing topic batch reason")
	data, err := os.read_entire_file(file, context.temp_allocator)
	input := contracts.Topic_Batch_Input{reason=reason}
	if err != nil || !topicvault.batch_entries_decode(string(data), &input.entries) {
		ctl_topic_failure("batch file must be a JSON array of 1–64 topic entries within the size limit (see ham-ctl topic help)")
	}
	return input
}

ctl_topic_batch_load :: proc(ctx: rawptr, id: string) -> (contracts.Topic_Sealed, string) {
	hub := (^Ctl_Topic_Hub)(ctx)
	body, failure := ctl_topic_fetch(hub^, {method=.GET,path=ctl_api("knowledge-topics"),query={{"topic_id",id}}})
	if failure != "" do return {}, failure
	row: contracts.Topic_Sealed
	if !ctl_topic_read_body(body, &row) do return {}, "invalid topic from Hub"
	return row, ""
}

ctl_hub_topic_batch_run :: proc(hub: Ctl_Topic_Hub, input: contracts.Topic_Batch_Input, kr: ^vault.Vault_Keyring) -> (string, string) {
	source := hub
	now := schedule.format_rfc3339_utc(time.to_unix_nanoseconds(time.now())/1_000_000)
	defer delete(now)
	w, failure := topicvault.batch_write(input, now, kr, &source, ctl_topic_batch_load)
	if failure != "" do return "", failure
	raw, err := json.marshal(w, allocator=context.temp_allocator)
	if err != nil || len(raw) > contracts.TOPIC_BATCH_BODY_LIMIT do return "", "sealed knowledge topic batch exceeds its size limit"
	body, why := ctl_topic_fetch(hub, {method=.POST,path=ctl_api("knowledge-topics", "batch"),body=httpc.Json_Body{encoded=raw}}, batch=true)
	if why != "" do return "", why
	result: contracts.Topic_Batch_Result
	if !ctl_topic_read_body(body, &result) || result.card_id != "" || len(result.results) != len(input.entries) {
		return "", "invalid topic batch result from Hub"
	}
	return body, ""
}
