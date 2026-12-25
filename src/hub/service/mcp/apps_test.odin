package mcp

import "core:encoding/json"
import "core:strings"
import "core:testing"

apps_test_read :: proc(body:string,ids:..string)->Apps_Read {
	value,_:=json.parse_string(body,parse_integers=true,allocator=context.temp_allocator)
	read:=Apps_Read{body=value,names={records_kind="app"}}
	read.names.records=make([]json.Object,len(ids),context.temp_allocator)
	for id,i in ids do read.names.records[i]=apps_name_record("usr_a",id,"vault:v2:x","")
	return read
}

@(test)
apps_merge_puts_opened_text_and_fails_closed :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	read:=apps_test_read(`{"apps":[{"app_id":"app_a","name":"vault:v2:x","description":"","envs":[]},{"app_id":"app_b","name":"vault:v2:y","description":""}],"count":2}`,"app_a","app_b")
	merged,ok:=apps_merge(read,`{"records_kind":"app","records":[{"app_id":"app_a","name":"Alpha","description":"A"},{"app_id":"app_b","name":"Beta","description":""}]}`)
	testing.expectf(t,ok && strings.contains(merged,`"Alpha"`) && strings.contains(merged,`"Beta"`) && !strings.contains(merged,"vault:v2:"),"%s",merged)
	single:=apps_test_read(`{"app":{"app_id":"app_a","name":"vault:v2:x","description":"vault:v2:z"}}`,"app_a")
	merged,ok=apps_merge(single,`{"records_kind":"app","records":[{"app_id":"app_a","name":"Alpha","description_error":"field_too_large"}]}`)
	testing.expectf(t,ok && strings.contains(merged,`"description_error":"field_too_large"`) && !strings.contains(merged,`"description":`),"%s",merged)
	for bad in ([]string{
		`{"records_kind":"app","records":[{"app_id":"app_a","name":"Alpha"}]}`, // one app left sealed
		`{"records_kind":"app","records":[{"app_id":"app_a","name":"Alpha"},{"app_id":"app_a","name":"Again"}]}`, // duplicate
		`{"records_kind":"app","records":[{"app_id":"app_a","name":"Alpha"},{"app_id":"app_c","name":"Other"}]}`, // unknown app
		`{"records_kind":"app","records":[{"app_id":"app_a","name":"vault:v2:0123456789abcdef:e1:QUJD"},{"app_id":"app_b","name":"B"}]}`, // still sealed
		`not json`,
	}) {_,merged_ok:=apps_merge(apps_test_read(`{"apps":[{"app_id":"app_a","name":"vault:v2:x"},{"app_id":"app_b","name":"vault:v2:y"}]}`,"app_a","app_b"),bad);testing.expect(t,!merged_ok,bad)}
	// Opened text that only mentions the bare prefix is not ciphertext.
	merged,ok=apps_merge(single,`{"records_kind":"app","records":[{"app_id":"app_a","name":"Shows vault:v2:... names"}]}`)
	testing.expectf(t,ok && strings.contains(merged,"Shows vault:v2:... names"),"%s",merged)
	big:=apps_name_record("usr_a","app_a",strings.repeat("n",APPS_TEXT_MAX+1),"d")
	_,has_name:=big["name"];testing.expect(t,!has_name && big["name_error"].(json.String)=="field_too_large" && big["description"].(json.String)=="d")
}
