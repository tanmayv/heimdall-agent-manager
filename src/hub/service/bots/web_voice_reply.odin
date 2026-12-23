package bots

import "base:runtime"
import "core:encoding/json"
import "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

WEB_VOICE_REPLY_QUEUE_LIMIT :: 32
Web_Voice_Reply_Job :: struct {id: string, queued: time.Tick}
Web_Voice_Reply_Queue :: struct {
	mutex: sync.Mutex,
	wake: sync.Cond,
	thread: ^thread.Thread,
	stop: bool,
	count: int,
	jobs: [WEB_VOICE_REPLY_QUEUE_LIMIT]Web_Voice_Reply_Job,
}

web_voice_reply_worker_start :: proc(s: ^Bots_Service) {
	q := &s.web_voice_replies
	sync.mutex_lock(&q.mutex)
	defer sync.mutex_unlock(&q.mutex)
	if q.thread!=nil || s.canonical_content==nil do return
	q.stop=false
	worker := context
	worker.allocator=runtime.heap_allocator()
	worker.temp_allocator=runtime.heap_allocator()
	context.allocator=worker.allocator
	// thread-spawn: startup (heap allocator set above; one bounded observer per Hub, joined with Bots_Runtime).
	q.thread=thread.create_and_start_with_data(s,web_voice_reply_worker,init_context=worker)
}

web_voice_reply_worker_stop :: proc(s: ^Bots_Service) {
	q := &s.web_voice_replies
	sync.mutex_lock(&q.mutex)
	q.stop=true
	for job in q.jobs[:q.count] do delete(job.id,runtime.heap_allocator())
	q.count=0
	t := q.thread
	sync.cond_broadcast(&q.wake)
	sync.mutex_unlock(&q.mutex)
	if t!=nil {
		thread.join(t)
		thread.destroy(t)
	}
	sync.mutex_lock(&q.mutex)
	q.thread=nil
	sync.mutex_unlock(&q.mutex)
}

observe_web_voice_note_reply :: proc(s: ^Bots_Service, row: domain.Chat_Message) {
	if s==nil || s.canonical_content==nil || web_voice_reply_source(s.canonical_content.content,row)=="" do return
	q := &s.web_voice_replies
	sync.mutex_lock(&q.mutex)
	defer sync.mutex_unlock(&q.mutex)
	if q.thread==nil || q.stop || q.count>=len(q.jobs) do return // ordinary text already delivered
	q.jobs[q.count]={strings.clone(row.message_id,runtime.heap_allocator()),time.tick_now()}
	q.count+=1
	sync.cond_signal(&q.wake)
}

@(private="file")
web_voice_reply_source :: proc(repo: ^iface.Content_Repository, row: domain.Chat_Message) -> string {
	context.allocator=context.temp_allocator
	if row.direction!="agent_to_user" || row.message_type!="text" do return ""
	meta: struct {reply_origin: domain.Reply_Origin}
	if json.unmarshal_string(row.metadata_json,&meta,allocator=context.temp_allocator)!=nil ||
	   meta.reply_origin.origin!=domain.REPLY_ORIGIN_LOCAL || len(meta.reply_origin.answered_message_ids)==0 {return ""}
	return voice_reply_input(repo,row,meta.reply_origin.answered_message_ids[len(meta.reply_origin.answered_message_ids)-1])
}

@(private="file")
web_voice_reply_worker :: proc(raw: rawptr) {
	s := (^Bots_Service)(raw)
	q := &s.web_voice_replies
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch)!=nil do return
	defer virtual.arena_destroy(&scratch)
	context.temp_allocator=virtual.arena_allocator(&scratch)
	for {
		sync.mutex_lock(&q.mutex)
		for q.count==0 && !q.stop do sync.cond_wait(&q.wake,&q.mutex)
		if q.stop {
			sync.mutex_unlock(&q.mutex)
			return
		}
		job := q.jobs[0]
		copy(q.jobs[:q.count-1],q.jobs[1:q.count])
		q.count-=1
		sync.mutex_unlock(&q.mutex)
		if time.tick_since(job.queued)<time.Duration(contracts.VOICE_NOTE_TIMEOUT_MS)*time.Millisecond do complete_web_voice_reply(s,job.id)
		delete(job.id,runtime.heap_allocator())
		free_all(context.temp_allocator)
	}
}

complete_web_voice_reply :: proc(s: ^Bots_Service, id: string) {
	context.allocator=context.temp_allocator
	row, found, _ := iface.content_get_message(s.canonical_content.content,id)
	if !found do return
	audio := synthesize_voice_reply(s,row,web_voice_reply_source(s.canonical_content.content,row),"web")
	if audio.sealed=="" do return
	uow, began, _ := iface.unit_of_work_begin(s.uow_factory)
	if !began do return
	defer if uow.ctx!=nil do iface.unit_of_work_rollback(&uow)
	repo := &uow.repos.content
	if repo.set_message_artifacts==nil do return
	current, still_found, _ := iface.content_get_message(repo,id)
	if !still_found || current.owner_user_id!=row.owner_user_id || current.conversation_id!=row.conversation_id || current.body!=row.body do return
	ids: [dynamic]string
	if current.artifact_ids_json!="" &&
	   json.unmarshal_string(current.artifact_ids_json,&ids,allocator=context.temp_allocator)!=nil {return}
	art, stored := store_voice_reply_artifact(s,repo,current,audio)
	if !stored do return
	append(&ids,art.artifact_id)
	wire, err := json.marshal(ids[:],allocator=context.temp_allocator)
	if err!=nil do return
	if write_err:=repo.set_message_artifacts(repo.ctx,row.owner_user_id,row.conversation_id,id,string(wire)); write_err.code!=.None do return
	committed,_:=iface.unit_of_work_commit(&uow)
	uow.ctx=nil
	if committed do publish_canonical_channel_change(s,row,"messages_delivery")
}
