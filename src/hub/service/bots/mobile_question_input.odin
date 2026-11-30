package bots

import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import contracts "odin_test:contracts"
import channel "odin_test:hub/service/channel"
import vault "odin_test:lib/vault"

Mobile_Question_Request :: struct {
	recognized, button: bool,
	code, answers: string,
	ordinal: int,
}

mobile_question_request :: proc(event: channel.Inbound) -> Mobile_Question_Request {
	if event.kind==.Question_Choice {
		out:=Mobile_Question_Request{recognized=true,button=true}
		payload:=event.choice.payload
		start:=len(MOBILE_QUESTION_BUTTON_PREFIX)
		cut:=start+MOBILE_QUESTION_CODE_LEN
		if len(payload)<=cut+1 || !strings.has_prefix(payload,MOBILE_QUESTION_BUTTON_PREFIX) || payload[cut]!='_' do return out
		code:=payload[start:cut]
		n,ok:=mobile_question_ordinal(payload[cut+1:],contracts.MULTI_QUESTION_MAX_OPTIONS)
		if !ok || !vault.is_lower_hex(code) do return out
		out.code,out.ordinal=code,n
		return out
	}
	if event.kind!=.Text do return {}
	text:=strings.trim_space(event.text)
	prefix :: "/answer"
	if text==prefix do return {recognized=true}
	if !strings.has_prefix(text,prefix) || len(text)<=len(prefix) || !mobile_question_space(text[len(prefix)]) do return {}
	rest:=strings.trim_space(text[len(prefix):])
	if len(rest)<=MOBILE_QUESTION_CODE_LEN || !mobile_question_space(rest[MOBILE_QUESTION_CODE_LEN]) ||
	   !vault.is_lower_hex(rest[:MOBILE_QUESTION_CODE_LEN]) {
		return {recognized=true}
	}
	return {recognized=true,code=rest[:MOBILE_QUESTION_CODE_LEN],answers=strings.trim_space(rest[MOBILE_QUESTION_CODE_LEN:])}
}

@(private="file")
mobile_question_space :: proc(c: u8) -> bool {return c==' ' || c=='\t' || c=='\r' || c=='\n'}

@(private="file")
mobile_question_ordinal :: proc(value: string,limit: int) -> (int,bool) {
	s:=strings.trim_space(value)
	if len(s)<1 || len(s)>2 || s[0]=='0' do return 0,false
	for c in s do if c<'0' || c>'9' do return 0,false
	n, ok := strconv.parse_int(s)
	return n,ok && n>=1 && n<=limit
}

Mobile_Question_Answer :: struct {choices: []contracts.Multi_Question_Answer, summary: string}

parse_mobile_question_answers :: proc(req: Mobile_Question_Request,group: contracts.Multi_Question_Group) -> (Mobile_Question_Answer,bool) {
	n:=len(group.questions)
	if n==0 || n>contracts.MULTI_QUESTION_MAX_QUESTIONS do return {},false
	out:=Mobile_Question_Answer{choices=make([]contracts.Multi_Question_Answer,n,context.temp_allocator)}
	values:=make([]string,n,context.temp_allocator)
	if req.button {
		if n!=1 || group.questions[0].selection_mode!="single" || req.ordinal<1 || req.ordinal>len(group.questions[0].options) do return {},false
		values[0]=fmt.tprintf("%d",req.ordinal)
	} else if n==1 && !strings.contains(req.answers,"\n") {
		value:=req.answers
		// Single question may omit "1=". Do not reinterpret "=" in a custom answer.
		if strings.has_prefix(value,"1=") do value=value[2:]
		values[0]=strings.trim_space(value)
	} else {
		for line in strings.split(req.answers,"\n",context.temp_allocator) {
			line:=strings.trim_space(line)
			if line=="" do continue
			eq:=strings.index_byte(line,'=')
			if eq<1 do return {},false
			number, valid:=mobile_question_ordinal(line[:eq],n)
			if !valid || values[number-1]!="" do return {},false
			values[number-1]=strings.trim_space(line[eq+1:])
			if values[number-1]=="" do return {},false
		}
	}
	b:=strings.builder_make(context.temp_allocator)
	strings.write_string(&b,"Answers from mobile")
	for question,i in group.questions {
		value:=values[i]
		out.choices[i].question_id=question.id
		if strings.has_prefix(value,"text:") {
			custom:=strings.trim_space(value[len("text:"):])
			if !utf8.valid_string(custom) || !contracts.multi_question_valid_text(custom,false,8192) do return {},false
			out.choices[i].custom_text=custom
			fmt.sbprintf(&b,"\n%d. %s",i+1,custom)
			continue
		}
		indices:=strings.split(value,",",context.temp_allocator)
		if len(indices)==0 || len(indices)>len(question.options) || (question.selection_mode=="single" && len(indices)!=1) do return {},false
		out.choices[i].option_ids=make([]string,len(indices),context.temp_allocator)
		seen: [contracts.MULTI_QUESTION_MAX_OPTIONS]bool
		fmt.sbprintf(&b,"\n%d. Option",i+1)
		for part,j in indices {
			index, valid:=mobile_question_ordinal(part,len(question.options))
			if !valid || seen[index-1] do return {},false
			seen[index-1]=true
			out.choices[i].option_ids[j]=question.options[index-1].id
			fmt.sbprintf(&b,"%s%d"," " if j==0 else ", ",index)
		}
	}
	out.summary=strings.to_string(b)
	return out,true
}
