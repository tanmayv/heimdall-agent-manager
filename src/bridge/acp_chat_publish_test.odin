package main

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// G12 live cadence: the outbox publisher sends one entry per POST. These pin
// that a continuously changing entry cannot starve the entries behind it, and
// that a backlog drains back to back rather than one entry per idle sleep.

@(test)
g12_acp_outbox_superseded_head_yields_to_waiting_entries :: proc(t:^testing.T) {
    c4_chat_test(t,proc(t:^testing.T,f:^T4_Runtime_Test) {
        testing.expect(t,t16_input(f,"msg_original","start",.Steer))
        c4_text(f,t,1,"one ")
        t5_update(f,t,2,`{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"pondering"}}`)
        f.r.chat.last_aux_flush=0
        testing.expect(t,t4_runtime_call(f,"chat_tick"))
        d:=&f.r.chat.d
        if !testing.expect_value(t,len(d.outbox),2) do return
        in_flight:=strings.clone(f.r.chat.publication,context.temp_allocator)
        testing.expect_value(t,acp_event_string(acp_event_object(in_flight),"kind"),"")
        // The text keeps streaming while revision 1 is in flight.
        f.r.chat.last_flush=0
        c4_text(f,t,3,"two ")
        testing.expect(t,t4_runtime_call(f,strings.concatenate({"chat_saved:",in_flight},context.temp_allocator)))
        testing.expect_value(t,len(d.outbox),2)
        testing.expect(t,t4_runtime_call(f,"chat_tick"))
        next:=acp_event_object(f.r.chat.publication)
        testing.expect_value(t,acp_event_string(next,"kind"),ACP_CHAT_KIND_THOUGHT)
        // The superseded text is still queued at its newest revision.
        found:=false
        for entry in d.outbox do if entry.kind=="" { found=true;testing.expect_value(t,entry.revision,i64(2));c4_body(t,entry,"one two ") }
        testing.expect(t,found,"the superseded text stays queued")
    })
}

g12_posts:int
g12_count_relay :: proc(path:[]string,method,params:string,rec:Bridge_Local_Agent_Token_Record,timeout_ms:int) -> Bridge_Local_Relay_Result {
    if method=="agent.chat.assistant_message" do sync.atomic_add(&g12_posts,1)
    body:=`{"data":{"messages":[]}}` if method=="agent.chat.read" else `{"data":{}}`
    return {ok=true,status=200,body=strings.clone(body,runtime.heap_allocator())}
}

g12_segments_work :: proc(data:rawptr,c:^ACP_RPC_Client,arg:string) -> bool {
    f:=cast(^T4_Runtime_Test)data
    acp_chat_chunk(f.r,"first")
    for _ in 1..<20 { acp_chat_boundary(f.r);acp_chat_chunk(f.r,"next") }
    return acp_rpc_checkpoint(c)
}

@(test)
g12_acp_outbox_backlog_drains_back_to_back :: proc(t:^testing.T) {
    c4_chat_test(t,proc(t:^testing.T,f:^T4_Runtime_Test) {
        prev:=acp_chat_relay;acp_chat_relay=g12_count_relay;defer acp_chat_relay=prev
        sync.atomic_store(&g12_posts,0)
        testing.expect(t,t16_input(f,"msg_original","start",.Steer))
        cmd:=ACP_RPC_Command{kind=.Runtime,runtime_work=g12_segments_work,runtime_data=f}
        acp_rpc_call(f.r.client,&cmd)
        testing.expect(t,cmd.ok)
        testing.expect_value(t,len(f.r.chat.d.outbox),20)
        started:=time.tick_now()
        acp_chat_run(f.r)
        for sync.atomic_load(&g12_posts)<20 && time.tick_since(started)<3*time.Second do time.sleep(5*time.Millisecond)
        elapsed:=time.tick_since(started)
        acp_chat_stop(f.r)
        testing.expect_value(t,sync.atomic_load(&g12_posts),20)
        // One idle sleep per entry would take at least a second.
        testing.expectf(t,elapsed<600*time.Millisecond,"20 queued snapshots took %v",elapsed)
    })
}
