package http

import "core:encoding/json"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import content "odin_test:hub/service/content"

quote_http_fixture :: proc(raw: rawptr,m: domain.Chat_Message) -> content.Channel_Quote_Display {
	return (^content.Channel_Quote_Display)(raw)^
}

@(test)
test_channel_quote_http_wire_separates_verified_source_and_unavailable_marker :: proc(t: ^testing.T) {
	projection := content.Channel_Quote_Display{true,"msg_original","sealed-original"}
	svc := content.Content_Service{channel_quote={ctx=&projection,get=quote_http_fixture}}
	Wire :: struct {channel_quote: struct {status,message_id,sealed_body: string}}
	for want in ([]Wire{
		{{"available","msg_original","sealed-original"}},
		{{"unavailable","",""}},
	}) {
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b,`{"body":"new reply"`)
		write_channel_quote_json(&b,{},&svc)
		strings.write_byte(&b,'}')
		json_response := strings.to_string(b)
		got: Wire
		testing.expect(t,json.unmarshal_string(json_response,&got,allocator=context.temp_allocator)==nil && got==want,json_response)
		projection={present=true}
	}
}
