#+feature dynamic-literals
package mcp

import "core:encoding/json"
import "core:strings"
import "core:testing"

skills_test_read :: proc(body:string,records:..json.Object)->Apps_Read {
	value,_:=json.parse_string(body,parse_integers=true,allocator=context.temp_allocator)
	read:=Apps_Read{body=value,names={records_kind="skill"}}
	read.names.records=make([]json.Object,len(records),context.temp_allocator)
	for r,i in records do read.names.records[i]=r
	return read
}

@(test)
skills_text_record_relays_only_sealed_skills :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	// Built-ins and vaultless owners' plaintext need no decrypting party.
	_,builtin:=skills_text_record("usr_a","deploy","","","plain body",true)
	_,plain:=skills_text_record("usr_a","notes","Title","Desc","",false)
	testing.expect(t,!builtin && !plain)
	row,sealed:=skills_text_record("usr_a","notes","vault:v2:t","","vault:v2:b",true)
	testing.expect(t,sealed && row["slug"].(json.String)=="notes" && row["body"].(json.String)=="vault:v2:b" && row["owner_user_id"].(json.String)=="usr_a")
	// A list record never carries a body, even when one is passed.
	listed,_:=skills_text_record("usr_a","notes","vault:v2:t","","vault:v2:b",false)
	_,has_body:=listed["body"];testing.expect(t,!has_body)
	big,_:=skills_text_record("usr_a","notes","vault:v2:t",strings.concatenate({"vault:v2:",strings.repeat("d",SKILLS_TEXT_MAX)}),"",false)
	_,has_description:=big["description"]
	testing.expect(t,!has_description && big["description_error"].(json.String)=="field_too_large" && big["title"].(json.String)=="vault:v2:t")
}

@(test)
skills_merge_opens_sealed_text_and_fails_closed :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	list_body:=`{"skills":[{"slug":"deploy","title":"","description":""},{"slug":"notes","title":"vault:v2:t","description":"vault:v2:d"}],"count":2}`
	rec:=json.Object{"owner_user_id"=json.String("usr_a"),"slug"=json.String("notes"),"title"=json.String("vault:v2:t"),"description"=json.String("vault:v2:d")}
	merged,ok:=skills_merge(skills_test_read(list_body,rec),`{"records_kind":"skill","records":[{"slug":"notes","title":"Release notes","description":"How to write them"}]}`)
	testing.expectf(t,ok && strings.contains(merged,`"Release notes"`) && strings.contains(merged,`"deploy"`) && !strings.contains(merged,"vault:v2:"),"%s",merged)
	// One skill: the opened body, or body_error for one too large to relay.
	one:=`{"skill":{"slug":"notes","title":"vault:v2:t","description":"","body":"vault:v2:b","installs":[]}}`
	body_rec:=json.Object{"slug"=json.String("notes"),"title"=json.String("vault:v2:t"),"body"=json.String("vault:v2:b")}
	merged,ok=skills_merge(skills_test_read(one,body_rec),`{"records_kind":"skill","records":[{"slug":"notes","title":"T","description":"","body_error":"field_too_large"}]}`)
	testing.expectf(t,ok && strings.contains(merged,`"body_error":"field_too_large"`) && !strings.contains(merged,`"body":`) && strings.contains(merged,`"installs":[]`),"%s",merged)
	for bad in ([]string{
		`{"records_kind":"skill","records":[]}`, // a record went missing
		`{"records_kind":"skill","records":[{"slug":"notes","title":"A"},{"slug":"notes","title":"B"}]}`, // duplicate
		`{"records_kind":"skill","records":[{"slug":"other","title":"A"}]}`, // unknown skill
		`{"records_kind":"skill","records":[{"slug":"notes","title":"vault:v2:0123456789abcdef:e1:QUJD","description":"D"}]}`, // still sealed
		`not json`,
	}) {_,merged_ok:=skills_merge(skills_test_read(list_body,rec),bad);testing.expect(t,!merged_ok,bad)}
	// Sealed text without a record is never passed through.
	_,leak:=skills_merge(skills_test_read(`{"skills":[{"slug":"x","title":"vault:v2:0123456789abcdef:e1:QUJD"}]}`),`{"records_kind":"skill","records":[]}`)
	testing.expect(t,!leak)
	// Opened text that only mentions the bare prefix is not ciphertext.
	merged,ok=skills_merge(skills_test_read(one,body_rec),`{"records_kind":"skill","records":[{"slug":"notes","title":"T","description":"","body":"Names show as vault:v2:... when locked"}]}`)
	testing.expectf(t,ok && strings.contains(merged,"Names show as vault:v2:... when locked"),"%s",merged)
}

@(test)
skills_capabilities_are_explicit :: proc(t:^testing.T) {
	read:="mcp:chains mcp:skills:read"
	write:="mcp:chains mcp:skills:write"
	for tool in ([]string{"skills.list","skills.get","skills.usage"}) {
		testing.expect(t,scope_allows_tool(read,tool),tool)
		testing.expect(t,!scope_allows_tool(write,tool),"write never implies read")
		testing.expect(t,!scope_allows_tool("mcp:chains mcp:memories:read mcp:memories:write mcp:apps:read",tool),"existing grants gain nothing")
	}
	testing.expect(t,scope_allows_tool(write,"skills.install") && !scope_allows_tool(read,"skills.install"))
	canonical,ok:=canonical_scopes("mcp:skills:write mcp:chains mcp:skills:read mcp:topics:read")
	testing.expect(t,ok && canonical=="mcp:chains mcp:topics:read mcp:skills:read mcp:skills:write")
	testing.expect(t,skills_tool("skills.usage") && !skills_tool("skills.install") && skills_write("skills.install") && !skills_write("skills.get"))
}
