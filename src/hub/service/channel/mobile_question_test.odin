package channel

import "core:encoding/json"
import "core:testing"
import httpc "odin_test:lib/httpc"

@(test)
test_telegram_question_buttons_are_distinct_from_messages :: proc(t: ^testing.T) {
	f: Telegram_Test_Fixture
	defer telegram_test_stop(&f)
	if !telegram_test_start(t,&f) do return
	a:=telegram_adapter(&f.telegram)
	id,err:=a.send_question(a.ctx,"111","Pick one","70",{{"West","mqa_token_1"},{"East","mqa_token_2"}})
	defer delete(id)
	if !testing.expect(t,err.kind==.None && id!="",err.message) do return
	base,_:=httpc.parse_url(f.base)
	r,transport:=httpc.send({url=base,path={"_control","sent"}})
	defer httpc.response_destroy(&r)
	sent: struct {messages: []struct {reply_markup: struct {inline_keyboard: [][]struct {text,callback_data: string}}}}
	if !testing.expect(t,transport==.None && json.unmarshal(r.body,&sent,allocator=context.temp_allocator)==nil &&
		len(sent.messages)==1 && len(sent.messages[0].reply_markup.inline_keyboard)==2,r.detail) {
		return
	}
	button:=sent.messages[0].reply_markup.inline_keyboard[1][0]
	testing.expect(t,button.text=="East" && button.callback_data=="mqa_token_2")
	raw:=`{"raw_update":{"update_id":10,"callback_query":{"id":"cb-1","data":"mqa_token_2","from":{"id":222},"message":{"message_id":1,"chat":{"id":111,"type":"private"},"text":"not a prompt"}}}}`
	injected,inject_err:=httpc.send({method=.POST,url=base,path={"_control","inject"},body=httpc.raw_body("application/json",transmute([]byte)raw)})
	defer httpc.response_destroy(&injected)
	if !testing.expect(t,inject_err==.None && injected.status==200) do return
	batch,next,poll_err:=a.poll(a.ctx,"",nil)
	defer inbound_destroy_batch(batch)
	defer delete(next)
	if !testing.expect(t,poll_err.kind==.None && next=="11" && len(batch)==1,poll_err.message) do return
	row:=batch[0]
	testing.expect(t,row.kind==.Question_Choice && row.chat_is_private && row.text=="" &&
		row.external_chat_id=="111" && row.external_user_id=="222" && row.update_key=="telegram:123456:10" &&
		row.choice.callback_id=="cb-1" && row.choice.payload=="mqa_token_2" && row.choice.presented_message_id=="1")
	testing.expect_value(t,a.answer_question_callback(a.ctx,row.choice.callback_id,"Answer saved.").kind,Channel_Error_Kind.None)
}

@(test)
test_whatsapp_question_buttons_require_a_signed_interactive_reply :: proc(t: ^testing.T) {
	f: WhatsApp_Test_Fixture
	defer whatsapp_test_stop(&f)
	if !whatsapp_test_start(t,&f) do return
	a:=whatsapp_adapter(&f.whatsapp)
	id,closed:=a.send_question(a.ctx,"15551230001","Pick one","",{{"West","mqa_token_1"}})
	defer delete(id)
	testing.expect(t,closed.kind==.Window_Closed && id=="")
	whatsapp_test_control(t,&f,"inject",struct {from: string}{"15551230001"})
	ok,err:=a.send_question(a.ctx,"15551230001","Pick one","wamid.parent",{{"West","mqa_token_1"},{"East","mqa_token_2"}})
	defer delete(ok)
	if !testing.expect(t,err.kind==.None && ok!="",err.message) do return
	sent:=whatsapp_array(whatsapp_test_get(t,&f,"sent")["messages"])
	if !testing.expect(t,len(sent)==1) do return
	message:=whatsapp_object(sent[0])
	interactive:=whatsapp_object(message["interactive"])
	action:=whatsapp_object(interactive["action"])
	buttons:=whatsapp_array(action["buttons"])
	if !testing.expect(t,whatsapp_string(interactive["type"])=="button" && len(buttons)==2) do return
	button:=whatsapp_object(whatsapp_object(buttons[1])["reply"])
	testing.expect(t,whatsapp_string(button["title"])=="East" && whatsapp_string(button["id"])=="mqa_token_2")
	raw:=whatsapp_test_envelope(`[{"from":"15551230001","from_user_id":"US.alice","id":"wamid.reply","timestamp":"1794916801","context":{"id":"wamid.FAKE1"},"type":"interactive","interactive":{"type":"button_reply","button_reply":{"id":"mqa_token_2","title":"untrusted title"}}}]`)
	denied,verdict:=a.push_parse(a.ctx,whatsapp_test_signature(raw,"wrong"),raw)
	defer inbound_destroy_batch(denied)
	testing.expect(t,verdict==.Bad_Signature && len(denied)==0)
	rows,accepted:=a.push_parse(a.ctx,whatsapp_test_signature(raw),raw)
	defer inbound_destroy_batch(rows)
	if !testing.expect(t,accepted==.Accepted && len(rows)==1) do return
	row:=rows[0]
	testing.expect(t,row.kind==.Question_Choice && row.text=="" && row.external_user_id=="US.alice" &&
		row.choice.payload=="mqa_token_2" && row.choice.presented_message_id=="wamid.FAKE1")
}
