package bots

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:unicode/utf8"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import channel "odin_test:hub/service/channel"
import content "odin_test:hub/service/content"
import channelvault "odin_test:lib/channelvault"

MOBILE_QUESTION_TTL_MS :: 30 * 60 * 1000
MOBILE_QUESTION_CODE_LEN :: 20
MOBILE_QUESTION_BUTTON_PREFIX :: "mqa_"

queue_mobile_question :: proc(repo: ^iface.Bot_Repository,id: string) -> domain.Domain_Error {
	if repo.channel_question_insert==nil do return domain.domain_error(.Internal_Error,"mobile questions are not configured")
	code, ok := platform.random_hex(MOBILE_QUESTION_CODE_LEN/2,context.temp_allocator)
	if !ok do return domain.domain_error(.Internal_Error,"cannot create question code")
	return repo.channel_question_insert(repo.ctx,id,code)
}

mobile_question_is_latest :: proc(s: ^Bots_Service,p: Channel_Vault_Prepared) -> bool {
	context.allocator=context.temp_allocator
	if s.canonical_content==nil do return false
	row, found, err := iface.content_latest_user_visible_message(s.canonical_content.content,p.request.conversation_id,domain.User_ID(p.request.owner_user_id))
	return err.code==.None && found && row.message_id==p.request.reply_message_id
}

Mobile_Question_Presentation :: struct {
	text: string,
	buttons: []channel.Question_Button,
}

mobile_question_presentation :: proc(bundle: contracts.Bot_Channel_Question_Bundle,code,provider,href: string,native: bool) -> Mobile_Question_Presentation {
	context.allocator=context.temp_allocator
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b,bundle.body)
	if len(bundle.group.questions)==1 && bundle.group.questions[0].text==bundle.body {
		// Avoid showing the same prompt as both message headline and question.
		strings.builder_reset(&b)
	}
	for question, i in bundle.group.questions {
		if len(strings.to_string(b))>0 do strings.write_string(&b,"\n\n")
		fmt.sbprintf(&b,"%d. %s",i+1,question.text)
		if question.selection_mode=="multiple" do strings.write_string(&b," (choose one or more)")
		for opt, j in question.options do fmt.sbprintf(&b,"\n  %d) %s",j+1,opt.label)
	}
	if len(bundle.group.questions)==1 {
		fmt.sbprintf(&b,"\n\nReply /answer %s 1 (use the option number).",code)
		if bundle.group.questions[0].selection_mode=="multiple" do strings.write_string(&b," Use commas for multiple selections.")
		fmt.sbprintf(&b,"\nOr /answer %s text: your own answer",code)
	} else {
		fmt.sbprintf(&b,"\n\nReply in one message, with one answer per line:\n/answer %s",code)
		for _,i in bundle.group.questions do fmt.sbprintf(&b,"\n%d=1",i+1)
		strings.write_string(&b,"\nUse commas for multiple selections, or write 1=text: your own answer.")
	}
	if href!="" do fmt.sbprintf(&b,"\n\nOpen the signed-in form: %s",href)
	out := Mobile_Question_Presentation{text=strings.to_string(b)}
	if !native || len(bundle.group.questions)!=1 || bundle.group.questions[0].selection_mode!="single" do return out
	limit := 8 if provider=="telegram" else 3
	label_limit := 48 if provider=="telegram" else 20
	body_limit := 4000 if provider=="telegram" else 1024
	opts:=bundle.group.questions[0].options
	if len(opts)<1 || len(opts)>limit || len(out.text)>body_limit do return out
	buttons:=make([]channel.Question_Button,len(opts),context.temp_allocator)
	for opt,i in opts {
		title:=strings.trim_space(opt.label)
		if title=="" || title!=opt.label || utf8.rune_count_in_string(title)>label_limit ||
		   strings.contains_any(title,"\n\r\t") {
			return out
		}
		for previous in buttons[:i] do if previous.label==title do return out
		buttons[i]={title,fmt.tprintf("%s%s_%d",MOBILE_QUESTION_BUTTON_PREFIX,code,i+1)}
	}
	out.buttons=buttons
	return out
}

open_mobile_question_presentation :: proc(s: ^Bots_Service,expected: Channel_Vault_Prepared,text: string,native: bool) -> (Mobile_Question_Presentation,string) {
	if s.repo.channel_question_lookup==nil do return {},"failed"
	if !mobile_question_is_latest(s,expected) do return {},"stale"
	q, found, err := s.repo.channel_question_lookup(s.repo.ctx,expected.request.reply_message_id,"",false)
	if err.code!=.None do return {},"pending"
	if !found || q.binding_id!=expected.request.binding_id do return {},"stale"
	bundle: contracts.Bot_Channel_Question_Bundle
	if json.unmarshal_string(text,&bundle,allocator=context.temp_allocator)!=nil do return {},"failed"
	defer channelvault.wipe(bundle.body)
	defer for question in bundle.group.questions {
		channelvault.wipe(question.text)
		for opt in question.options do channelvault.wipe(opt.label)
	}
	href: string
	if s.ui_origin!="" {
		href=strings.concatenate({strings.trim_right(s.ui_origin,"/"),"/#/conversations/",expected.request.agent_instance_id,"?msg=",q.message_id},context.temp_allocator)
	}
	presentation := mobile_question_presentation(bundle,q.code,expected.provider,href,native)
	// Titles must outlive the just-opened bundle but not the egress scratch.
	for &button in presentation.buttons do button.label=strings.clone(button.label,context.temp_allocator)
	return presentation,""
}
