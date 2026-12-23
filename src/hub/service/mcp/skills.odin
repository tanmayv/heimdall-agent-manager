package mcp

import "core:crypto"
import "core:encoding/json"
import "core:strings"
import vault "odin_test:lib/vault"

// Skill catalog tools (docs/reference/skills-catalog.md "MCP"; plan
// docs/plans/skills-catalog-and-usage.md §3.5). The Hub builds each reply from
// the skill service as the owner (control_auth), so ownership and the
// read-only rules are the owner's own REST rules. A skill's title, description
// and body may be vault-sealed: only those travel through the read relay as
// `skill` records (one per skill that holds sealed text) and are merged back
// by skills_merge, which fails closed. Slugs, installs and usage are plaintext.
//
// skills.list, skills.get and skills.usage need mcp:skills:read;
// skills.install needs mcp:skills:write. Creating, editing, archiving and
// uninstalling stay in the UI and the owner's ham-ctl.

SKILLS_LIST_DEFAULT :: 50
SKILLS_LIST_MAX :: 100
// skills.usage with events: the usage service's own page bounds.
SKILLS_USAGE_EVENTS_DEFAULT :: 50
SKILLS_USAGE_EVENTS_MAX :: 200
// Sealed text larger than these is reported as <field>_error. A body holds at
// most 256 KiB of plaintext (contracts.SKILL_BODY_MAX_BYTES), which seals to
// well under SKILLS_BODY_MAX.
SKILLS_TEXT_MAX :: 48*1024
SKILLS_BODY_MAX :: 512*1024

skills_tool :: proc(tool:string)->bool {switch tool {case "skills.list","skills.get","skills.usage":return true};return false}
skills_write :: proc(tool:string)->bool {return tool=="skills.install"}

Skills_Arguments :: struct {
	slug,source,status,cursor,scope_kind,scope_id,agent_id,provider,from,to,group_by:string,
	limit:int,
	revision,pinned_revision:i64,
	installed,events,enabled,has_enabled:bool,
}

// A read: the reply with sealed text as stored, plus the `skill` records the
// relay must open. Empty records: nothing sealed, no decrypting party needed.
Skills_Proc :: proc(ctx:rawptr,view:Access_View,tool:string,args:Skills_Arguments)->(Apps_Read,string)
// skills.install: the encoded reply (no sealed text) or a refusal code.
Skills_Write_Proc :: proc(ctx:rawptr,raw:string,view:Access_View,tool:string,args:Skills_Arguments)->(string,string)

skills_sealed :: proc(text:string)->bool {return strings.contains(text,vault.VAULT_V2_PREFIX)}

// skills_text_record is what the relay sees of one skill: its slug and its
// sealed text, or <field>_error for text too large to relay. The second
// result is false when no field is sealed (nothing to relay for this skill).
skills_text_record :: proc(owner,slug,title,description,body:string,with_body:bool)->(json.Object,bool) {
	if !skills_sealed(title) && !skills_sealed(description) && !(with_body && skills_sealed(body)) do return nil,false
	row:=make(json.Object,5,context.temp_allocator)
	row["owner_user_id"]=json.String(owner);row["slug"]=json.String(slug)
	fields:=[3]struct {key,text:string,max:int}{{"title",title,SKILLS_TEXT_MAX},{"description",description,SKILLS_TEXT_MAX},{"body",body,SKILLS_BODY_MAX}}
	for f in fields {
		if f.key=="body" && !with_body do continue
		if len(f.text)>f.max {row[strings.concatenate({f.key,"_error"},context.temp_allocator)]=json.String("field_too_large")} else {row[f.key]=json.String(f.text)}
	}
	return row,true
}

// skills_merge puts the opened text of a verified relay response into the
// reply ("skill" for skills.get, "skills" for skills.list). Every record must
// match exactly one skill of the reply; a skill without a record must hold no
// sealed text, and the merged reply must hold none at all: anything else fails
// closed, so a sealed value is never returned.
skills_merge :: proc(read:Apps_Read,response:string)->(string,bool) {
	parsed,err:=json.parse_string(response,parse_integers=true,allocator=context.temp_allocator)
	defer vault.control_wipe_value(parsed)
	root,typed:=parsed.(json.Object);if err!=nil || !typed do return "",false
	rows,rows_typed:=root["records"].(json.Array);if !rows_typed || len(rows)!=len(read.names.records) do return "",false
	opened:=make(map[string]json.Object,len(rows),context.temp_allocator)
	for item in rows {
		row,object:=item.(json.Object);if !object do return "",false
		slug,named:=row["slug"].(json.String);if !named || string(slug) in opened do return "",false
		opened[string(slug)]=row
	}
	body,object:=read.body.(json.Object);if !object do return "",false
	used:=0
	// A fresh object per skill: growing a map reached through a union copy
	// would leave the parent holding a stale header.
	apply :: proc(skill:json.Value,opened:map[string]json.Object,used:^int)->(json.Value,bool) {
		row,object:=skill.(json.Object);if !object do return nil,false
		slug,named:=row["slug"].(json.String);if !named do return nil,false
		source,found:=opened[string(slug)];if !found do return skill,true
		out:=make(json.Object,len(row)+3,context.temp_allocator)
		for key,value in row do switch key {case "title","description","body","title_error","description_error","body_error":;case:out[key]=value}
		for key,value in source do if key!="slug" && key!="owner_user_id" do out[key]=value
		used^+=1
		return out,true
	}
	if skill,single:=body["skill"];single {merged,ok:=apply(skill,opened,&used);if !ok do return "",false;body["skill"]=merged}
	if list,many:=body["skills"].(json.Array);many {for skill,i in list {merged,ok:=apply(skill,opened,&used);if !ok do return "",false;list[i]=merged}}
	if used!=len(opened) do return "",false
	encoded,merr:=json.marshal(body,allocator=context.temp_allocator)
	if merr!=nil {if len(encoded)>0 do crypto.zero_explicit(raw_data(encoded),len(encoded));return "",false}
	if strings.contains(string(encoded),vault.VAULT_V2_PREFIX) {crypto.zero_explicit(raw_data(encoded),len(encoded));return "",false}
	return string(encoded),true
}
