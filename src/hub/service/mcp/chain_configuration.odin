#+feature dynamic-literals
package mcp

import "core:encoding/json"
import "core:crypto"
import auth "odin_test:hub/service/auth"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// Control_Configuration_Chain holds the Task_Chain fields that are chain
// configuration. Timestamps, work_revision, completion_summary, pins, title
// nudges and defaults_json (it holds the task proposal) are left out, so task
// writes do not change configuration_revision.
Control_Configuration_Chain :: struct {
	chain_id:                      domain.Task_Chain_ID,
	owner_user_id:                 domain.User_ID,
	title:                         string,
	description:                   string,
	publish_state:                 domain.Publish_State,
	status:                        domain.Task_Chain_Status,
	kind:                          string,
	coordinator_agent_instance_id: string,
	max_parallel:                  int,
	review_reserve:                int,
}
// Control_Configuration_Fleet is a fleet row without its timestamps.
Control_Configuration_Fleet :: struct {
	agent_id:           string,
	bridge_id:          string,
	provider:           string,
	provider_profile:   string,
	model:              string,
	capacity:           int,
	min_warm:           int,
	idle_ttl_seconds:   int,
	paused:             bool,
	bridge_models_json: string,
	runner:             string,
}
Control_Configuration_Fields :: struct {chain:Control_Configuration_Chain,fleet:[]Control_Configuration_Fleet}

control_configuration_fields :: proc(chain:domain.Task_Chain,rows:[]domain.Task_Chain_Fleet)->Control_Configuration_Fields {
	fleet:=make([]Control_Configuration_Fleet,len(rows),context.temp_allocator)
	for row,i in rows do fleet[i]={row.agent_id,row.bridge_id,row.provider,row.provider_profile,row.model,row.capacity,row.min_warm,row.idle_ttl_seconds,row.paused,row.bridge_models_json,row.runner if row.runner!="" else domain.FLEET_RUNNER_BRIDGE}
	return {chain={chain.chain_id,chain.owner_user_id,chain.title,chain.description,chain.publish_state,chain.status,chain.kind,chain.coordinator_agent_instance_id,chain.max_parallel,chain.review_reserve},fleet=fleet}
}

// control_configuration returns chains.get configuration_revision: a hash of
// the chain's configuration fields and its fleet rows. Creating or updating a
// task leaves it unchanged unless the task names an assignee without a fleet
// row, which adds one.
control_configuration :: proc(s:^Control_Service,chain:domain.Task_Chain)->(revision:string,fleet:json.Array,ok:bool) {
	rows,err:=iface.taskchain_list_fleets_by_chain(s.chains.repo,chain.chain_id,chain.owner_user_id)
	if err.code!=.None do return "",nil,false
	encoded,eerr:=json.marshal(control_configuration_fields(chain,rows),allocator=context.temp_allocator)
	defer if len(encoded)>0 do crypto.zero_explicit(raw_data(encoded),len(encoded))
	if eerr!=nil do return "",nil,false
	visible:=make(json.Array,0,len(rows),context.temp_allocator)
	for row in rows do append(&visible,json.Object{"agent_id"=json.String(row.agent_id),"bridge_id"=json.String(row.bridge_id),"provider"=json.String(row.provider),"provider_profile"=json.String(row.provider_profile),"model"=json.String(row.model),"capacity"=json.Integer(row.capacity),"paused"=json.Boolean(row.paused),"runner"=json.String(row.runner if row.runner!="" else domain.FLEET_RUNNER_BRIDGE),"bridge_models_json"=json.String(row.bridge_models_json)})
	return auth.sha256_hex(string(encoded)),visible,true
}

control_configuration_revision :: proc(s:^Control_Service,chain:domain.Task_Chain)->(string,bool) {revision,_,ok:=control_configuration(s,chain);return revision,ok}
