#+feature dynamic-literals
package mcp

import "core:encoding/json"
import "core:testing"
import domain "odin_test:hub/domain"

// A device released before chain publish_state drops the field. Its read must
// still pass; a forged value or any other missing field must not.
@(test)
test_chain_publish_state_tolerates_older_devices_only_by_omission :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	data:=Control_Data{chain=control_chain(domain.Task_Chain{chain_id="chain_a",title="Title",publish_state=.Draft})}
	reply :: proc(data:Control_Data,drop:string,forge:bool=false)->string {
		row:=json.Object{}
		for key,value in data.chain do if key!="owner_user_id" && key!=drop do row[key]=value
		if forge do row["publish_state"]=json.String("published")
		encoded,_:=json.marshal(json.Object{"chain"=row})
		return string(encoded)
	}
	testing.expect(t,control_result_ok(data,reply(data,"")))
	testing.expect(t,control_result_ok(data,reply(data,"publish_state")))
	testing.expect(t,!control_result_ok(data,reply(data,"status")))
	testing.expect(t,!control_result_ok(data,reply(data,"",true)))
}
