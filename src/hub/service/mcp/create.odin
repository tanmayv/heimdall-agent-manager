package mcp

import "core:strings"
import vault "odin_test:lib/vault"

// The adapter owns a native UOW: recheck delegated authority, prepare the chain
// and coordinator atomically, commit, then dispatch the launch. A nonempty
// chain_id on error means creation committed; callers must not retry it.
Control_Create_Proc :: proc(ctx:rawptr,raw:string,view:Access_View,args:Control_Arguments,title,description:string)->(chain_id,instance_id,error:string)

control_coordinator_arguments_ok :: proc(args:Control_Arguments)->bool {
	return control_coordinator_id_ok(args.coordinator_agent_id) && control_bridge_id_ok(args.bridge_id)
}
control_coordinator_id_ok :: proc(id:string)->bool {return strings.has_prefix(id,"agt_") && len(id)>4 && len(id)<=256 && vault.valid_id_value(id)}
control_bridge_id_ok :: proc(id:string)->bool {return strings.has_prefix(id,"brg_") && len(id)>4 && len(id)<=256 && vault.valid_id_value(id)}
