package main

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import platform "odin_test:hub/platform"
import vault "odin_test:lib/vault"

hint_route_test_begin :: proc() -> bool {
	previous := bridge_config.recall_message_context_enabled
	bridge_hint_queue.entries = make([dynamic]Recall_Hint_Entry,0,RECALL_HINT_CAPACITY,runtime.default_allocator())
	bridge_hint_queue.accepting = true
	sync.atomic_store(&bridge_hint_queue.trace_rejections,true)
	return previous
}
hint_route_test_end :: proc(previous: bool) {
	bridge_config.recall_message_context_enabled = previous
	sync.atomic_store(&bridge_hint_queue.trace_rejections,false)
	bridge_hint_wipe(&bridge_hint_queue,false)
	delete(bridge_hint_queue.entries)
	bridge_hint_queue.entries = nil
}
hint_route_test_reserve :: proc(t: ^testing.T, instance, conversation, msg, citation: string, generation := i64(-1)) -> string {
	now := time.now()
	tick := time.tick_now()
	_, admitted := bridge_hint_offer(&bridge_hint_queue,{instance,conversation,msg,platform.format_rfc3339_utc(now),tick,0})
	req,picked := bridge_hint_take(&bridge_hint_queue,now,tick)
	if !testing.expect(t,admitted && picked && req.message == msg) do return ""
	if !testing.expect(t,bridge_hint_reserve(&bridge_hint_queue,req.serial,{{id=citation}},generation=generation)) do return ""
	bridge_hint_finish(&bridge_hint_queue,req.serial)
	return bridge_hint_notice_id(req)
}
hint_route_test_seen :: proc(conversation,citation:string) -> bool {
	state := &bridge_task_chain_search_state
	sync.mutex_lock(&state.message_recall_seen_mu)
	defer sync.mutex_unlock(&state.message_recall_seen_mu)
	ids := state.message_recall_seen[conversation]
	return ids != nil && citation in ids^
}
hint_route_test_forget :: proc(conversation: string) {
	state:=&bridge_task_chain_search_state
	sync.mutex_lock(&state.message_recall_seen_mu)
	defer sync.mutex_unlock(&state.message_recall_seen_mu)
	ids:=state.message_recall_seen[conversation]
	if ids==nil do return
	for key in state.message_recall_seen {
		if key!=conversation do continue
		delete_key(&state.message_recall_seen,key)
		for id in ids^ do delete(id,runtime.default_allocator())
		delete(ids^);free(ids,runtime.default_allocator());delete(key,runtime.default_allocator())
		break
	}
}

@(test)
message_recall_pty_dropped_hint_can_be_discovered_again :: proc(t:^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator=runtime.heap_allocator()
	previous:=hint_route_test_begin();defer hint_route_test_end(previous)
	env:=pty_test_begin("hint-pty-dispatch");defer pty_test_end(&env)
	instance :: "inst_pty_hint_dispatch"
	room :: "chat_hint_pty_dispatch"
	topic :: "ktop_18ee000000000123"
	citation :: topic + ":section:1"
	state: Task_Chain_Search_State
	defer task_chain_search_index_close(&state.index)
	if !testing.expect(t,prompt_test_add(&state,{
		{kind="topic-section",id=topic,part=1,title="Older repair",owner_user_id="owner"},
	})) { return }
	state.vault_generation = 8
	defer bridge_runtime_set_status(instance,"stopped","idle")
	defer hint_route_test_forget(room)
	pty_test_activity(instance,"idle","pane_diff")
	one:=hint_route_test_reserve(t,instance,room,"msg_first",citation,state.vault_generation)
	if one=="" do return
	testing.expect(t,bridge_runtime_submit(instance,{kind=.Notification,id=one,text="Context you may need",origin=RECALL_HINT_NOTICE}))
	testing.expect_value(t,len(bridge_hint_pending_citations(&bridge_hint_queue,room)),1)
	testing.expect(t,!hint_route_test_seen(room,citation))
	bridge_hint_note_reply(instance,&bridge_hint_queue)
	bridge_inbox_drain_shared(instance,bridge_runtime_now_ms()+10_000)
	testing.expect_value(t,len(pty_test_queued(instance)),0)
	testing.expect_value(t,len(pty_test_ops),0)
	testing.expect(t,!hint_route_test_seen(room,citation))
	bridge_hint_flush_topic_usage(&bridge_hint_queue,&state)
	testing.expect_value(t,hint_test_topic_uses(&state.index,topic),i64(0))
	two:=hint_route_test_reserve(t,instance,room,"msg_second",citation,state.vault_generation)
	if two=="" do return
	testing.expect(t,bridge_runtime_submit(instance,{kind=.Notification,id=two,text="Context you may need",origin=RECALL_HINT_NOTICE}))
	bridge_inbox_drain_shared(instance,bridge_runtime_now_ms()+10_000)
	testing.expect(t,strings.contains(pty_test_trace(),"Context you may need"))
	testing.expect(t,hint_route_test_seen(room,citation))
	testing.expect_value(t,len(bridge_hint_pending_citations(&bridge_hint_queue,room)),0)
	testing.expect(t,hint_test_topic_uses(&state.index,topic)==0,"the dispatcher does not write to the index")
	bridge_hint_flush_topic_usage(&bridge_hint_queue,&state)
	bridge_hint_flush_topic_usage(&bridge_hint_queue,&state)
	testing.expect(t,hint_test_topic_uses(&state.index,topic)==1,"only the dispatched hint counts, exactly once")
}

@(test)
message_recall_acp_dropped_hint_can_be_discovered_again :: proc(t:^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex);defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator=runtime.heap_allocator()
	previous:=hint_route_test_begin();defer hint_route_test_end(previous)
	old,dir:=inbox_test_begin("hint-acp-dispatch");defer inbox_test_end(old,dir)
	records:=inbox_test_records()
	defer {delete(bridge_local_token_records); bridge_local_token_records=records}
	f:T4_Runtime_Test;t16_open(&f,"inst_hint_acp_dispatch");defer t16_close(&f)
	owners:=inbox_test_acp_own(&f)
	defer {delete(acp_runtimes); acp_runtimes=owners}
	room :: "chat_hint_acp_dispatch"
	citation :: "ktop_18ee000000000456:section:1"
	defer hint_route_test_forget(room)
	one:=hint_route_test_reserve(t,f.r.instance,room,"msg_first",citation)
	if one=="" do return
	acp_runtime_replace(&f.r.d.phase,"prompt")
	testing.expect(t,t16_input(&f,one,"Context you may need",.Batch,"",RECALL_HINT_NOTICE))
	testing.expect_value(t,len(f.r.inbox.queue),1)
	testing.expect(t,!hint_route_test_seen(room,citation))
	bridge_hint_note_reply(f.r.instance,&bridge_hint_queue)
	acp_runtime_replace(&f.r.d.phase,"ready")
	sync.atomic_store(&f.f.clock,103000)
	t4_runtime_call(&f,"inbox_tick")
	testing.expect_value(t,len(f.r.inbox.queue),0)
	testing.expect_value(t,t16_writes(&f),0)
	testing.expect(t,!hint_route_test_seen(room,citation))
	two:=hint_route_test_reserve(t,f.r.instance,room,"msg_second",citation)
	if two=="" do return
	testing.expect(t,t16_input(&f,two,"Context you may need",.Batch,"",RECALL_HINT_NOTICE))
	sync.atomic_store(&f.f.clock,106000)
	t4_runtime_call(&f,"inbox_tick")
	sync.mutex_lock(&f.f.mu)
	saved, checkpointed:=acp_state_decode(f.f.snapshot)
	sync.mutex_unlock(&f.f.mu)
	defer acp_state_delete(&saved)
	matched:=false
	for pending in saved.pending_outbound { if strings.contains(pending.params_json,"Context you may need") do matched=true }
	testing.expect(t,checkpointed && matched,"the real dispatcher staged the rediscovered hint in an outgoing prompt")
	testing.expect(t,hint_route_test_seen(room,citation))
	testing.expect_value(t,len(bridge_hint_pending_citations(&bridge_hint_queue,room)),0)
}

@(test)
message_recall_pty_primary_delivery_ignores_blocked_hint_worker :: proc(t:^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex);defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator=runtime.heap_allocator()
	previous:=hint_route_test_begin();defer hint_route_test_end(previous)
	env:=pty_test_begin("hint-pty-latency");defer pty_test_end(&env)
	instance :: "inst_pty_hint_latency"
	defer bridge_runtime_set_status(instance,"stopped","idle")
	pty_test_activity(instance,"idle","pane_diff")
	samples:[2][16]time.Duration
	for i in 0..<len(samples[0]) {
		for sample_mode in 0..<2 {
			mode := (sample_mode+i)%2
			stamp:=platform.format_rfc3339_utc(time.now())
			senders := [2]string{"User first","User second"}
			wire: [2]string
			expected: [2]string
			for sender,j in senders {
				msg:=fmt.tprintf("msg_hint_latency_%d_%d_%d",i,mode,j)
				wire[j]=fmt.tprintf(`{{"agent_instance_id":"%s","message_id":"%s","conversation_id":"chat_latency","direction":"user_to_agent","sender_display_name":"%s","created_at":"%s"}}`,
					instance,msg,sender,stamp)
				expected[j]=bridge_pty_host_message_notice(sender)
			}
			bridge_config.recall_message_context_enabled=mode==1
			pty_test_reset()
			sync.mutex_lock(&bridge_hint_queue.mu)
			start:=time.tick_now()
			for payload in wire {
				pty_test_forget_typed(instance)
				pty_test_activity(instance,"idle","pane_diff")
				bridge_hub_cmd_notify_agent_message(nil,payload)
				bridge_inbox_drain_shared(instance,bridge_runtime_now_ms()+10_000)
			}
			samples[mode][i]=time.tick_since(start)
			sync.mutex_unlock(&bridge_hint_queue.mu)
			testing.expect_value(t,pty_test_trace(),fmt.tprintf("%q Enter Enter %q Enter Enter",expected[0],expected[1]))
			for text in expected do delete(text)
			testing.expect_value(t,len(pty_test_queued(instance)),0)
		}
	}
	testing.expect_value(t,sync.atomic_load(&bridge_hint_queue.rejected[.Contended]),u64(2*len(samples[0])))
	sync.atomic_store(&bridge_hint_queue.rejected[.Contended],0)
	for &sample in samples do slice.sort(sample[:])
	log.infof("PTY real notification ingress + typing median us disabled=%d enabled-blocked=%d",
		i64(samples[0][8])/1000,i64(samples[1][8])/1000)
}

@(thread_local) hint_latency_rows:string
@(thread_local) hint_latency_acks:int

hint_latency_relay :: proc(path:[]string,method,params:string,rec:Bridge_Local_Agent_Token_Record,timeout_ms:int) -> Bridge_Local_Relay_Result {
	row:=acp_event_object(params)
	if _, ack := row["ack_message_ids"]; ack {
		hint_latency_acks+=1
		return {ok=true,status=200,body=strings.clone(`{"data":{"marked_count":2}}`)}
	}
	if hint_latency_acks > 0 do return {ok=true,status=200,body=strings.clone(`{"data":{"messages":[]}}`)}
	return {ok=true,status=200,body=strings.clone(hint_latency_rows)}
}

@(test)
message_recall_acp_primary_delivery_ignores_blocked_hint_worker :: proc(t:^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex);defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator=runtime.heap_allocator()
	previous:=hint_route_test_begin();defer hint_route_test_end(previous)
	old,dir:=inbox_test_begin("hint-acp-latency");defer inbox_test_end(old,dir)
	records:=inbox_test_records()
	defer {delete(bridge_local_token_records); bridge_local_token_records=records}
	saved_keys,saved_relay:=acp_chat_keyring,acp_chat_relay
	acp_chat_keyring,acp_chat_relay=t5_keyring,hint_latency_relay
	defer { acp_chat_keyring,acp_chat_relay=saved_keys,saved_relay;hint_latency_rows="" }
	sync.atomic_store(&t5_locked,false)
	kr,_:=t5_keyring();defer vault.keyring_wipe(&kr)
	one,_:=bridge_encrypt_vault_text("Original first message",&kr,context.temp_allocator)
	two,_:=bridge_encrypt_vault_text("Original second message",&kr,context.temp_allocator)
	samples:[2][8]time.Duration
	for i in 0..<len(samples[0]) {
		for sample_mode in 0..<2 {
			mode := (sample_mode+i)%2
			instance:=fmt.tprintf("inst_hint_latency_%d_%d",i,mode)
			f:T4_Runtime_Test;t16_open(&f,instance);defer t16_close(&f)
			if !testing.expect(t,acp_chat_prepare(f.r)) do return
			f.r.inbox_started=false
			acp_runtime_replace(&f.r.d.phase,"prompt")
				stamp:=platform.format_rfc3339_utc(time.now())
			hint_latency_rows=fmt.tprintf(`{{"data":{{"conversation":{{"agent_instance_id":"%s","conversation_id":"chat_latency"}},"recall_scope":{{"conversation_id":"chat_latency"}},"messages":[{{"message_id":"msg_first","body":"%s","direction":"user_to_agent","message_status":"complete","metadata":{{}},"created_at":"%s"}},{{"message_id":"msg_second","body":"%s","direction":"user_to_agent","message_status":"complete","metadata":{{}},"created_at":"%s"}}]}}}}`,
				instance,one,stamp,two,stamp)
			hint_latency_acks=0
			bridge_config.recall_message_context_enabled=mode==1
			sync.mutex_lock(&bridge_hint_queue.mu)
			start:=time.tick_now()
			ok:=acp_chat_fetch_inputs(f.r.chat)
			samples[mode][i]=time.tick_since(start)
			sync.mutex_unlock(&bridge_hint_queue.mu)
			if !testing.expectf(t,ok && hint_latency_acks==1 && len(f.r.inbox.queue)==2,
				"ok=%v acks=%d queued=%d runtime=%s",ok,hint_latency_acks,len(f.r.inbox.queue),f.r.d.error) { return }
			data,_:=acp_event_object(hint_latency_rows)["data"].(json.Object)
			rows,_:=data["messages"].(json.Array)
			for input,j in f.r.inbox.queue {
				row,_:=rows[j].(json.Object)
				expected,_:=acp_chat_input_text(row,&kr)
				testing.expect_value(t,input.id,acp_event_string(row,"message_id"))
				testing.expect_value(t,input.text,expected)
			}
		}
	}
	testing.expect_value(t,sync.atomic_load(&bridge_hint_queue.rejected[.Contended]),u64(2*len(samples[0])))
	sync.atomic_store(&bridge_hint_queue.rejected[.Contended],0)
	for &sample in samples do slice.sort(sample[:])
	log.infof("ACP real fetch, input queue and ack median us disabled=%d enabled-blocked=%d",
		i64(samples[0][4])/1000,i64(samples[1][4])/1000)
}

// REQ-HINT-1 bounded join. These drive the real ACP dispatcher: the hint
// queue steps are the worker's own (offer as acp_chat_fetch_inputs does,
// take, reserve, submit, bridge_hint_complete), interleaved with the turn
// and reply events that used to lose the hint.
hint_join_test_offer :: proc(t: ^testing.T, instance, conversation, msg: string) -> (Recall_Hint_Request, bool) {
	now, tick := time.now(), time.tick_now()
	_, admitted := bridge_hint_offer(&bridge_hint_queue,{instance,conversation,msg,platform.format_rfc3339_utc(now),tick,0},awaiting=true)
	req, picked := bridge_hint_take(&bridge_hint_queue,now,tick)
	return req, testing.expect(t,admitted && picked && req.message == msg)
}
// The worker found a hit: reserve its citation and submit the armored notice.
hint_join_test_hit :: proc(t: ^testing.T, f: ^T4_Runtime_Test, req: Recall_Hint_Request, citation: string) -> string {
	if !testing.expect(t,bridge_hint_reserve(&bridge_hint_queue,req.serial,{{id=citation}})) do return ""
	id := bridge_hint_notice_id(req)
	testing.expect(t,t16_input(f,id,"Context you may need",.Batch,"",RECALL_HINT_NOTICE))
	return id
}
hint_join_test_replied :: proc(instance, msg: string) -> bool {
	sync.mutex_lock(&bridge_hint_queue.mu); defer sync.mutex_unlock(&bridge_hint_queue.mu)
	for entry in bridge_hint_queue.entries do if entry.req.instance == instance && entry.req.message == msg do return entry.replied
	return false
}

@(test)
message_recall_acp_idle_join_sends_message_and_hint_in_one_prompt :: proc(t:^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex);defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator=runtime.heap_allocator()
	previous:=hint_route_test_begin();defer hint_route_test_end(previous)
	bridge_config.recall_message_context_enabled=true
	old,dir:=inbox_test_begin("hint-join-idle");defer inbox_test_end(old,dir)
	records:=inbox_test_records()
	defer {delete(bridge_local_token_records); bridge_local_token_records=records}
	f:T4_Runtime_Test;t16_open(&f,"inst_hint_join_idle");defer t16_close(&f)
	owners:=inbox_test_acp_own(&f)
	defer {delete(acp_runtimes); acp_runtimes=owners}
	room :: "chat_hint_join_idle"
	citation :: "ktop_18ee000000000601:section:1"
	defer hint_route_test_forget(room)
	req,ok:=hint_join_test_offer(t,f.r.instance,room,"msg_join_idle")
	if !ok do return
	testing.expect(t,t16_input(&f,"msg_join_idle","what did we decide about the cache",.Steer,"",""))
	testing.expect_value(t,t16_writes(&f),0) // held for its hint
	// The agent's reply to an EARLIER turn lands while the message is held.
	bridge_hint_note_reply(f.r.instance,&bridge_hint_queue)
	testing.expect(t,!hint_join_test_replied(f.r.instance,"msg_join_idle"),"an unseen message cannot have been answered")
	if hint_join_test_hit(t,&f,req,citation)=="" do return
	testing.expect_value(t,t16_writes(&f),0) // the join waits for the worker to finish
	bridge_hint_complete(&bridge_hint_queue,req) // the worker's real nudge
	if !acp_test_wait(t,&f.f,.Writes,1) do return
	line:=sn_write(&f,0)
	testing.expect(t,strings.contains(line,"session/prompt") && strings.contains(line,"what did we decide about the cache") &&
		strings.contains(line,"heimdall_notice_digest") && strings.contains(line,"Context you may need"),"message and hint share one prompt")
	testing.expect_value(t,len(f.r.inbox.queue),0)
	testing.expect(t,hint_route_test_seen(room,citation))
	testing.expect_value(t,len(bridge_hint_pending_citations(&bridge_hint_queue,room)),0)
	// Once seen, a reply is to this message again.
	bridge_hint_note_reply(f.r.instance,&bridge_hint_queue)
	testing.expect(t,hint_join_test_replied(f.r.instance,"msg_join_idle"))
	t4_runtime_reply(t,&f,0,`{"stopReason":"end_turn"}`,1)
	testing.expect_value(t,t16_writes(&f),1)
}

@(test)
message_recall_acp_midturn_steer_carries_its_hint :: proc(t:^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex);defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator=runtime.heap_allocator()
	previous:=hint_route_test_begin();defer hint_route_test_end(previous)
	bridge_config.recall_message_context_enabled=true
	old,dir:=inbox_test_begin("hint-join-steer");defer inbox_test_end(old,dir)
	records:=inbox_test_records()
	defer {delete(bridge_local_token_records); bridge_local_token_records=records}
	f:T4_Runtime_Test;t16_open(&f,"inst_hint_join_steer");defer t16_close(&f)
	owners:=inbox_test_acp_own(&f)
	defer {delete(acp_runtimes); acp_runtimes=owners}
	f.r.d.steering_supported=true
	room :: "chat_hint_join_steer"
	citation :: "ktop_18ee000000000602:section:1"
	defer hint_route_test_forget(room)
	testing.expect(t,t16_input(&f,"msg_busy","start real work",.Steer,"",""))
	if !acp_test_wait(t,&f.f,.Writes,1) do return
	testing.expect(t,f.r.d.phase=="prompt")
	req,ok:=hint_join_test_offer(t,f.r.instance,room,"msg_steer_join")
	if !ok do return
	testing.expect(t,t16_input(&f,"msg_steer_join","change direction",.Steer,"",""))
	testing.expect_value(t,t16_writes(&f),1) // the steer is held for its hint
	// The running turn streams its reply: it must not cancel the pending hint.
	bridge_hint_note_reply(f.r.instance,&bridge_hint_queue)
	notice:=hint_join_test_hit(t,&f,req,citation)
	if notice=="" do return
	bridge_hint_complete(&bridge_hint_queue,req)
	if !acp_test_wait(t,&f.f,.Writes,2) do return
	line:=sn_write(&f,1)
	testing.expect(t,strings.contains(line,"_session/steering") && strings.contains(line,"change direction") &&
		strings.contains(line,"heimdall_notice_digest") && strings.contains(line,"Context you may need"),"the steer carries its hint")
	// In flight: still queued armored, not yet counted as seen.
	testing.expect(t,len(f.r.inbox.queue)==1 && f.r.inbox.queue[0].id==notice)
	testing.expect(t,!hint_route_test_seen(room,citation))
	t4_runtime_reply(t,&f,1,`{"outcome":"injected"}`,1)
	testing.expect_value(t,len(f.r.inbox.queue),0)
	testing.expect(t,hint_route_test_seen(room,citation))
	testing.expect_value(t,len(bridge_hint_pending_citations(&bridge_hint_queue,room)),0)
	t4_runtime_reply(t,&f,0,`{"stopReason":"end_turn"}`,2)
	testing.expect_value(t,t16_writes(&f),2) // delivered once, never again as its own turn
}

@(test)
message_recall_acp_rejected_steer_keeps_hint_for_its_prompt :: proc(t:^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex);defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator=runtime.heap_allocator()
	previous:=hint_route_test_begin();defer hint_route_test_end(previous)
	bridge_config.recall_message_context_enabled=true
	old,dir:=inbox_test_begin("hint-join-reject");defer inbox_test_end(old,dir)
	records:=inbox_test_records()
	defer {delete(bridge_local_token_records); bridge_local_token_records=records}
	f:T4_Runtime_Test;t16_open(&f,"inst_hint_join_reject");defer t16_close(&f)
	owners:=inbox_test_acp_own(&f)
	defer {delete(acp_runtimes); acp_runtimes=owners}
	f.r.d.steering_supported=true
	room :: "chat_hint_join_reject"
	citation :: "ktop_18ee000000000603:section:1"
	defer hint_route_test_forget(room)
	testing.expect(t,t16_input(&f,"msg_busy","start real work",.Steer,"",""))
	if !acp_test_wait(t,&f.f,.Writes,1) do return
	req,ok:=hint_join_test_offer(t,f.r.instance,room,"msg_reject_join")
	if !ok do return
	testing.expect(t,t16_input(&f,"msg_reject_join","change direction",.Steer,"",""))
	if hint_join_test_hit(t,&f,req,citation)=="" do return
	bridge_hint_complete(&bridge_hint_queue,req)
	if !acp_test_wait(t,&f.f,.Writes,2) do return
	t4_runtime_reply(t,&f,1,`{"outcome":"promptRequired"}`,1)
	testing.expect(t,!hint_route_test_seen(room,citation))
	// Not injected, so unseen again: the running turn's reply is not to it.
	bridge_hint_note_reply(f.r.instance,&bridge_hint_queue)
	testing.expect(t,!hint_join_test_replied(f.r.instance,"msg_reject_join"))
	t4_runtime_reply(t,&f,0,`{"stopReason":"end_turn"}`,2)
	if !acp_test_wait(t,&f.f,.Writes,3) do return
	line:=sn_write(&f,2)
	testing.expect(t,strings.contains(line,"session/prompt") && strings.contains(line,"change direction") && strings.contains(line,"Context you may need"))
	testing.expect(t,hint_route_test_seen(room,citation))
	testing.expect_value(t,len(f.r.inbox.queue),0)
}

@(test)
message_recall_acp_queued_hint_waits_for_its_own_message :: proc(t:^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex);defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator=runtime.heap_allocator()
	previous:=hint_route_test_begin();defer hint_route_test_end(previous)
	bridge_config.recall_message_context_enabled=true
	old,dir:=inbox_test_begin("hint-join-order");defer inbox_test_end(old,dir)
	records:=inbox_test_records()
	defer {delete(bridge_local_token_records); bridge_local_token_records=records}
	f:T4_Runtime_Test;t16_open(&f,"inst_hint_join_order");defer t16_close(&f)
	owners:=inbox_test_acp_own(&f)
	defer {delete(acp_runtimes); acp_runtimes=owners}
	room :: "chat_hint_join_order"
	citation :: "ktop_18ee000000000606:section:1"
	defer hint_route_test_forget(room)
	// No steering: queued user input waits for the running turn to end.
	testing.expect(t,t16_input(&f,"msg_busy","start real work",.Steer,"",""))
	if !acp_test_wait(t,&f.f,.Writes,1) do return
	testing.expect(t,t16_input(&f,"msg_earlier","earlier question",.Steer,"",""))
	req,ok:=hint_join_test_offer(t,f.r.instance,room,"msg_later")
	if !ok do return
	testing.expect(t,t16_input(&f,"msg_later","later question",.Steer,"",""))
	if hint_join_test_hit(t,&f,req,citation)=="" do return
	bridge_hint_complete(&bridge_hint_queue,req)
	bridge_hint_note_reply(f.r.instance,&bridge_hint_queue) // the running turn answers msg_busy
	t4_runtime_reply(t,&f,0,`{"stopReason":"end_turn"}`,1)
	if !acp_test_wait(t,&f.f,.Writes,2) do return
	first:=sn_write(&f,1)
	testing.expect(t,strings.contains(first,"earlier question") && !strings.contains(first,"Context you may need"),"a hint never rides an earlier message")
	bridge_hint_note_reply(f.r.instance,&bridge_hint_queue) // msg_earlier is answered
	t4_runtime_reply(t,&f,1,`{"stopReason":"end_turn"}`,2)
	if !acp_test_wait(t,&f.f,.Writes,3) do return
	second:=sn_write(&f,2)
	testing.expect(t,strings.contains(second,"later question") && strings.contains(second,"Context you may need"))
	testing.expect_value(t,len(f.r.inbox.queue),0)
	testing.expect(t,hint_route_test_seen(room,citation))
	t4_runtime_reply(t,&f,2,`{"stopReason":"end_turn"}`,3)
	testing.expect_value(t,t16_writes(&f),3)
}

@(test)
message_recall_acp_join_is_bounded_and_late_hint_survives_the_turn :: proc(t:^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex);defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator=runtime.heap_allocator()
	previous:=hint_route_test_begin();defer hint_route_test_end(previous)
	bridge_config.recall_message_context_enabled=true
	old,dir:=inbox_test_begin("hint-join-bound");defer inbox_test_end(old,dir)
	records:=inbox_test_records()
	defer {delete(bridge_local_token_records); bridge_local_token_records=records}
	f:T4_Runtime_Test;t16_open(&f,"inst_hint_join_bound");defer t16_close(&f)
	owners:=inbox_test_acp_own(&f)
	defer {delete(acp_runtimes); acp_runtimes=owners}
	room :: "chat_hint_join_bound"
	citation :: "ktop_18ee000000000604:section:1"
	defer hint_route_test_forget(room)
	budget := i64(RECALL_HINT_JOIN_BUDGET/time.Millisecond)

	// 1. No hit: released by the finishing worker, not by the budget.
	miss,ok:=hint_join_test_offer(t,f.r.instance,room,"msg_miss")
	if !ok do return
	testing.expect(t,t16_input(&f,"msg_miss","no relevant history",.Steer,"",""))
	testing.expect_value(t,t16_writes(&f),0)
	bridge_hint_complete(&bridge_hint_queue,miss)
	if !acp_test_wait(t,&f.f,.Writes,1) do return
	testing.expect(t,strings.contains(sn_write(&f,0),"no relevant history"))
	t4_runtime_reply(t,&f,0,`{"stopReason":"end_turn"}`,1)

	// 2. Recall disabled: no wait at all, even with an unfinished query.
	bridge_config.recall_message_context_enabled=false
	disabled,disabled_ok:=hint_join_test_offer(t,f.r.instance,room,"msg_disabled")
	if !disabled_ok do return
	testing.expect(t,t16_input(&f,"msg_disabled","recall is off",.Steer,"",""))
	if !acp_test_wait(t,&f.f,.Writes,2) do return
	t4_runtime_reply(t,&f,1,`{"stopReason":"end_turn"}`,2)
	bridge_hint_complete(&bridge_hint_queue,disabled) // frees the instance's worker slot
	bridge_config.recall_message_context_enabled=true

	// 3. A query that outlives the budget: the message goes without it.
	sync.atomic_store(&f.f.clock,200000)
	slow,slow_ok:=hint_join_test_offer(t,f.r.instance,room,"msg_slow")
	if !slow_ok do return
	testing.expect(t,t16_input(&f,"msg_slow","slow lookup",.Steer,"",""))
	sync.atomic_store(&f.f.clock,200000+budget-1); t4_runtime_call(&f,"inbox_tick")
	testing.expect_value(t,t16_writes(&f),2)
	sync.atomic_store(&f.f.clock,200000+budget); t4_runtime_call(&f,"inbox_tick")
	if !acp_test_wait(t,&f.f,.Writes,3) do return
	testing.expect(t,strings.contains(sn_write(&f,2),"slow lookup") && !strings.contains(sn_write(&f,2),"Context you may need"))
	// Its hint lands mid-turn: the active-turn gate must not lose it, and a
	// recent notice turn must not throttle it into an expiring digest.
	f.r.inbox.last_notice_turn_ms=200000+budget
	if hint_join_test_hit(t,&f,slow,citation)=="" do return
	bridge_hint_complete(&bridge_hint_queue,slow)
	testing.expect_value(t,t16_writes(&f),3)
	sync.atomic_store(&f.f.clock,200000+budget+BRIDGE_INBOX_DEBOUNCE_MS)
	t4_runtime_reply(t,&f,2,`{"stopReason":"end_turn"}`,3) // the turn ended without a reply
	if !acp_test_wait(t,&f.f,.Writes,4) do return
	testing.expect(t,strings.contains(sn_write(&f,3),"Context you may need"),"the late hint goes with the next turn")
	testing.expect_value(t,len(f.r.inbox.queue),0)
	testing.expect(t,hint_route_test_seen(room,citation))
	t4_runtime_reply(t,&f,3,`{"stopReason":"end_turn"}`,4)

	// 4. Same, but the agent answered that message first: the hint is dropped.
	sync.atomic_store(&f.f.clock,300000)
	answered,answered_ok:=hint_join_test_offer(t,f.r.instance,room,"msg_answered")
	if !answered_ok do return
	testing.expect(t,t16_input(&f,"msg_answered","answered quickly",.Steer,"",""))
	sync.atomic_store(&f.f.clock,300000+budget); t4_runtime_call(&f,"inbox_tick")
	if !acp_test_wait(t,&f.f,.Writes,5) do return
	late_citation :: "ktop_18ee000000000605:section:1"
	if hint_join_test_hit(t,&f,answered,late_citation)=="" do return
	bridge_hint_complete(&bridge_hint_queue,answered)
	bridge_hint_note_reply(f.r.instance,&bridge_hint_queue) // the agent answers in this turn
	sync.atomic_store(&f.f.clock,300000+budget+BRIDGE_INBOX_DEBOUNCE_MS)
	t4_runtime_reply(t,&f,4,`{"stopReason":"end_turn"}`,5)
	t4_runtime_call(&f,"inbox_tick")
	testing.expect_value(t,t16_writes(&f),5)
	testing.expect_value(t,len(f.r.inbox.queue),0)
	testing.expect(t,!hint_route_test_seen(room,late_citation))
}

hint_test_topic_uses :: proc(index: ^Task_Chain_Search_Index, topic: string) -> i64 {
	stmt: Task_Chain_Search_Stmt
	if sqlite3_prepare_v2(index.db,"SELECT hits FROM recall_topic_usage WHERE topic_id=?",-1,&stmt,nil)!=TASK_CHAIN_SEARCH_SQLITE_OK do return -1
	defer sqlite3_finalize(stmt)
	if !task_chain_search_bind_text(stmt,1,topic) do return -1
	rc:=sqlite3_step(stmt)
	if rc==TASK_CHAIN_SEARCH_SQLITE_DONE do return 0
	return sqlite3_column_int64(stmt,0) if rc==TASK_CHAIN_SEARCH_SQLITE_ROW else -1
}

@(test)
message_recall_dispatched_topic_receipt_respects_vault_generation :: proc(t:^testing.T) {
	q:=Recall_Hint_Queue{accepting=true,entries=make([dynamic]Recall_Hint_Entry,0,RECALL_HINT_CAPACITY,runtime.default_allocator())}
	defer delete(q.entries)
	defer bridge_hint_wipe(&q,false)
	state:Task_Chain_Search_State
	defer task_chain_search_set_vault_locked(&state,true)
	topic :: "ktop_18ee000000000987"
	citation :: topic + ":section:1"
	if !testing.expect(t,prompt_test_add(&state,{
		{kind="topic-section",id=topic,part=1,title="Repair",owner_user_id="owner"},
	})) { return }
	now,tick:=time.now(),time.tick_now()
	state.vault_generation=7
	_,admitted:=bridge_hint_offer(&q,{"inst_old","chat_old","msg_old",platform.format_rfc3339_utc(now),tick,0})
	req,picked:=bridge_hint_take(&q,now,tick)
	if !testing.expect(t,admitted && picked && bridge_hint_reserve(&q,req.serial,{{id=citation}},&state,generation=7)) do return
	bridge_hint_notice_resolved(req.instance,bridge_hint_notice_id(req),true,&q,&state)
	testing.expect(t,q.entries[0].topic_usage_pending)
	// The receipt may sit with a worker while the vault epoch advances.
	state.vault_generation=8
	bridge_hint_flush_topic_usage(&q,&state)
	testing.expect_value(t,hint_test_topic_uses(&state.index,topic),i64(0))
	testing.expect(t,!q.entries[0].topic_usage_pending)
}
