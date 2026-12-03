package mcp

import "core:crypto"
import "core:encoding/json"
import "core:strings"
import vault "odin_test:lib/vault"

// Apps & Scripts reads (docs/mcp-capabilities.md "Apps"). The Hub builds the
// whole reply from the apps service, which authorizes with app_authorize as the
// owner. Only an app's name and description may be vault-sealed: those travel
// through the ordinary read relay as `app` records and are merged back here.

// The one refusal for an owner whose `apps` experiment is off. It names no input.
APPS_EXPERIMENT_DISABLED :: "apps_experiment_disabled"
APPS_RUNS_DEFAULT :: 50
APPS_RUNS_MAX :: 200
// apps.get lists at most this many versions, newest first.
APPS_VERSIONS_MAX :: 20
// Larger sealed text is reported as <field>_error, as for projects.
APPS_TEXT_MAX :: 48*1024

apps_tool :: proc(tool:string)->bool {switch tool {case "apps.list","apps.get","apps.runs":return true};return false}

Apps_Arguments :: struct {app_id,project_id,env,run_id:string,limit:int}

// body: the reply with each app's name and description still as stored.
// names: the `app` records to open; empty when nothing needs a decrypting party.
Apps_Read :: struct {body:json.Value,names:Control_Data}
Apps_Proc :: proc(ctx:rawptr,view:Access_View,tool:string,args:Apps_Arguments)->(Apps_Read,string)

// apps_name_record is what the relay sees of one app: its id and its text, or
// <field>_error for text too large to relay.
apps_name_record :: proc(owner,app_id,name,description:string)->json.Object {
	row:=make(json.Object,4,context.temp_allocator)
	row["owner_user_id"]=json.String(owner);row["app_id"]=json.String(app_id)
	for field in ([][2]string{{"name",name},{"description",description}}) {
		if len(field[1])>APPS_TEXT_MAX {row[strings.concatenate({field[0],"_error"},context.temp_allocator)]=json.String("field_too_large")} else {row[field[0]]=json.String(field[1])}
	}
	return row
}

// apps_merge puts the opened text of a verified relay response into the reply.
// Every app in the reply must have exactly one opened record; anything else
// fails closed, so a sealed value is never returned.
apps_merge :: proc(read:Apps_Read,response:string)->(string,bool) {
	parsed,err:=json.parse_string(response,parse_integers=true,allocator=context.temp_allocator)
	defer vault.control_wipe_value(parsed)
	root,typed:=parsed.(json.Object);if err!=nil || !typed do return "",false
	rows,rows_typed:=root["records"].(json.Array);if !rows_typed || len(rows)!=len(read.names.records) do return "",false
	opened:=make(map[string]json.Object,len(rows),context.temp_allocator)
	for item in rows {
		row,object:=item.(json.Object);if !object do return "",false
		id,named:=row["app_id"].(json.String);if !named || string(id) in opened do return "",false
		opened[string(id)]=row
	}
	body,object:=read.body.(json.Object);if !object do return "",false
	used:=0
	// A fresh object per app: growing a map reached through a union copy would
	// leave the parent holding a stale header.
	apply :: proc(app:json.Value,opened:map[string]json.Object,used:^int)->(json.Value,bool) {
		row,object:=app.(json.Object);if !object do return nil,false
		id,named:=row["app_id"].(json.String);if !named do return nil,false
		source,found:=opened[string(id)];if !found do return nil,false
		out:=make(json.Object,len(row)+2,context.temp_allocator)
		for key,value in row do switch key {case "name","description","name_error","description_error":;case:out[key]=value}
		for key,value in source do if key!="app_id" && key!="owner_user_id" do out[key]=value
		used^+=1
		return out,true
	}
	if app,single:=body["app"];single {merged,ok:=apply(app,opened,&used);if !ok do return "",false;body["app"]=merged}
	if list,many:=body["apps"].(json.Array);many {for app,i in list {merged,ok:=apply(app,opened,&used);if !ok do return "",false;list[i]=merged}}
	if used!=len(opened) do return "",false
	encoded,merr:=json.marshal(body,allocator=context.temp_allocator)
	if merr!=nil {if len(encoded)>0 do crypto.zero_explicit(raw_data(encoded),len(encoded));return "",false}
	if strings.contains(string(encoded),vault.VAULT_V2_PREFIX) {crypto.zero_explicit(raw_data(encoded),len(encoded));return "",false}
	return string(encoded),true
}
