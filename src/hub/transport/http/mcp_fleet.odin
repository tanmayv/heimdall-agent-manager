package http

import "core:encoding/json"
import mcp "odin_test:hub/service/mcp"
import fleet "odin_test:hub/service/fleet_application"

mcp_fleet_arguments :: proc(tool:string,value:json.Value)->(mcp.Control_Arguments,bool) {
	o,ok:=mcp_arguments_object(value);if !ok do return mcp_not_object()
	a:mcp.Fleet_Arguments
	bridge,typed:=o["bridge_id"].(json.String)
	if !typed || !mcp_runtime_id(string(bridge),"brg_") do return mcp_need_field(o,"bridge_id")
	a.bridge_id=string(bridge)
	if tool!="fleet.apply" {
		for key,_ in o do if key!="bridge_id" && (key!="application_id" || tool=="fleet.read") do return mcp_extra_field(key)
		if tool!="fleet.read" {
			id,valid:=o["application_id"].(json.String)
			if !valid || !mcp_runtime_id(string(id),"fleet_apply_") do return mcp_need_field(o,"application_id")
			a.application_id=string(id)
		}
	} else {
		draft:=make(json.Object,context.temp_allocator)
		for key,v in o {
			if key=="bridge_id" do continue
			if key!="request_id" && key!="expected_revision" && key!="default_runtime" && key!="overrides" do return mcp_extra_field(key)
			draft[key]=v
		}
		field:string
		a.draft, field = fleet.parse_apply_field(draft)
		if field!="" do return mcp_need_field(o,field)
	}
	return {fleet=a},true
}
