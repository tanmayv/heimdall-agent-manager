package actions

import "core:fmt"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import events "odin_test:hub/service/events"

// F3 (REQ-ALERT-1..3): one attention card per (automation, target) failure
// episode, resolved by the next delivered run.

ALERT_TEST_CARD :: domain.Card_ID("crd_automation_action_instance")

alert_test_instance :: proc(t:^testing.T,f:^Action_Test,status:string) {
 _,ok,err:=iface.agent_save_instance(&f.repos.agents,{agent_instance_id="instance",owner_user_id="owner",agent_id="agent",display_name="Night bot #1",runtime_status=status})
 testing.expectf(t,ok && err.code==.None,"seed instance: %v",err)
}
// Routes one run (a new tick) and finishes its delivery with state/reason.
alert_test_tick :: proc(t:^testing.T,f:^Action_Test,event:string,state:string,reason:="") {
 f.now_ms+=31000
 action_test_match(t,f,event);drain_due(&f.runtime.router)
 run,found,_:=f.repos.actions.run_open(f.repos.actions.ctx,"action")
 if !testing.expect(t,found && run.delivery_id!="","tick routed a run") do return
 uow,ok,_:=iface.unit_of_work_begin(&f.factory);assert(ok)
 err:=on_delivery_final(&f.runtime.router,&uow,{ref=fmt.tprintf("run:%s",run.run_id),delivery_id=run.delivery_id,state=state,reason=reason})
 testing.expect_value(t,err.code,domain.Error_Code.None)
 _,_=iface.unit_of_work_commit(&uow)
}
alert_test_card :: proc(t:^testing.T,f:^Action_Test)->(domain.Card,bool) {
 c,found,err:=iface.card_get(&f.repos.cards,ALERT_TEST_CARD)
 testing.expect(t,err.code==.None || err.code==.Not_Found)
 return c,found
}

alert_first_failure_scenario :: proc(t:^testing.T,f:^Action_Test) {
 alert_test_instance(t,f,"stopped")
 alert_test_tick(t,f,"one",domain.DELIVERY_FAILED,"no_answer")
 c,found:=alert_test_card(t,f)
 if !testing.expect(t,found,"first no_answer failure raises an alert") do return
 testing.expect_value(t,c.status,domain.CARD_STATUS_PENDING)
 testing.expect_value(t,string(c.owner_user_id),"owner")
 testing.expect_value(t,c.kind,domain.CARD_KIND_AUTOMATION)
 testing.expect_value(t,c.provider,domain.CARD_PROVIDER_AUTOMATION_DELIVERY)
 testing.expectf(t,strings.contains(c.title,"\"Action\"") && strings.contains(c.title,"Night bot #1"),"title names automation and target: %s",c.title)
 testing.expect(t,strings.contains(c.rationale,"did not pick up"),"rationale names the reason")
 testing.expect(t,strings.contains(c.details_json,`"reason":"no_answer"`) && strings.contains(c.details_json,`"action_name":"Action"`),"details carry reason and automation")
 testing.expect_value(t,c.operations_json,`[{"op":"agent.start","label":"Start agent","args":{"instance_id":"instance"}}]`)
 testing.expect(t,strings.contains(c.action_refs_json,`"agent_instance_id":"instance"`),"action refs name the target instance")
 testing.expect_value(t,f.attention_notes,1)
 rows:=action_test_rows(t,f)
 testing.expect(t,len(rows)==1 && rows[0].state=="failed" && rows[0].reason=="no_answer","run still recorded as failed")
}

alert_repeat_scenario :: proc(t:^testing.T,f:^Action_Test) {
 alert_test_instance(t,f,"stopped")
 alert_test_tick(t,f,"one",domain.DELIVERY_FAILED,"no_answer")
 first,_:=alert_test_card(t,f)
 since:=strings.clone(first.attention_since)
 // A later tick in the same episode, with another failure reason.
 alert_test_tick(t,f,"two",domain.DELIVERY_FAILED,"launch_failed")
 c,found:=alert_test_card(t,f)
 testing.expect(t,found && c.status==domain.CARD_STATUS_PENDING,"card stays pending")
 testing.expect_value(t,c.attention_since,since)
 testing.expect_value(t,f.attention_notes,1)
 // The user dismisses it; the target keeps failing: still the same episode.
 _,_=iface.card_update_status(&f.repos.cards,ALERT_TEST_CARD,domain.CARD_STATUS_DISCARDED,"2026-11-23T00:05:00Z")
 alert_test_tick(t,f,"three",domain.DELIVERY_FAILED,"no_answer")
 c,_=alert_test_card(t,f)
 testing.expect_value(t,c.status,domain.CARD_STATUS_DISCARDED)
 testing.expect_value(t,f.attention_notes,1)
 // Failures that are not start_failed / no_answer never alert on their own.
 testing.expect(t,!delivery_alert_reason_alerts("bridge_offline") && !delivery_alert_reason_alerts("not_read"))
}

alert_success_ends_episode_scenario :: proc(t:^testing.T,f:^Action_Test) {
 alert_test_instance(t,f,"stopped")
 alert_test_tick(t,f,"one",domain.DELIVERY_FAILED,"start_failed")
 first,_:=alert_test_card(t,f)
 since:=strings.clone(first.attention_since)
 alert_test_tick(t,f,"two",domain.DELIVERY_DONE)
 c,found:=alert_test_card(t,f)
 testing.expect(t,found && c.status==domain.CARD_STATUS_RESOLVED,"delivered run resolves the alert")
 testing.expect_value(t,f.attention_notes,2)
 // A success with no open episode writes nothing.
 alert_test_tick(t,f,"three",domain.DELIVERY_DONE)
 testing.expect_value(t,f.attention_notes,2)
 // The next failure is a new episode: the alert comes back.
 alert_test_tick(t,f,"four",domain.DELIVERY_FAILED,"no_answer")
 c,_=alert_test_card(t,f)
 testing.expect_value(t,c.status,domain.CARD_STATUS_PENDING)
 testing.expect(t,c.attention_since!=since,"new episode has a new start time")
 testing.expect(t,strings.contains(c.details_json,`"reason":"no_answer"`),"new episode carries its own reason")
 testing.expect_value(t,f.attention_notes,3)
}

alert_bridge_offline_scenario :: proc(t:^testing.T,f:^Action_Test) {
 alert_test_tick(t,f,"one",domain.DELIVERY_FAILED,"bridge_offline")
 _,found:=alert_test_card(t,f)
 testing.expect(t,!found,"bridge_offline does not alert")
 testing.expect_value(t,f.attention_notes,0)
}

alert_terminated_target_scenario :: proc(t:^testing.T,f:^Action_Test) {
 alert_test_instance(t,f,"terminated")
 alert_test_tick(t,f,"one",domain.DELIVERY_FAILED,"no_answer")
 c,found:=alert_test_card(t,f)
 testing.expect(t,found,"alert raised")
 testing.expect_value(t,c.operations_json,"[]")
}

alert_live_target_scenario :: proc(t:^testing.T,f:^Action_Test) {
 // no_answer usually means the agent is alive: never offer to replace it.
 for status in ([]string{"running","live","launching","starting","stopping"}) {
  alert_test_instance(t,f,status)
  _,_=iface.card_delete(&f.repos.cards,ALERT_TEST_CARD)
  alert_test_tick(t,f,status,domain.DELIVERY_FAILED,"no_answer")
  c,found:=alert_test_card(t,f)
  testing.expectf(t,found && c.operations_json=="[]","%s target: alert without Start agent",status)
 }
}

alert_rollback_scenario :: proc(t:^testing.T,f:^Action_Test) {
 f.now_ms+=31000
 action_test_match(t,f,"one");drain_due(&f.runtime.router)
 run,_,_:=f.repos.actions.run_open(f.repos.actions.ctx,"action")
 uow,ok,_:=iface.unit_of_work_begin(&f.factory);assert(ok)
 err:=on_delivery_final(&f.runtime.router,&uow,{ref=fmt.tprintf("run:%s",run.run_id),delivery_id=run.delivery_id,state=domain.DELIVERY_FAILED,reason="no_answer"})
 testing.expect_value(t,err.code,domain.Error_Code.None)
 iface.unit_of_work_rollback(&uow)
 _,found:=alert_test_card(t,f)
 testing.expect(t,!found,"rolled back alert is not stored")
 testing.expect_value(t,f.attention_notes,0)
}

alert_instance_stuck_scenario :: proc(t:^testing.T,f:^Action_Test) {
 alert_test_instance(t,f,"stopped")
 action_test_seed(t,f,"other_action","other_trigger","stranger")
 uow,ok,_:=iface.unit_of_work_begin(&f.factory);assert(ok)
 n,err:=alert_instance_stuck(&f.runtime.router,&uow,"owner","instance")
 testing.expect(t,err.code==.None && n==1,"stuck report alerts the automation targeting the instance")
 n,err=alert_instance_stuck(&f.runtime.router,&uow,"owner","instance")
 testing.expect(t,err.code==.None && n==0,"same episode: no second alert")
 n,err=alert_instance_stuck(&f.runtime.router,&uow,"stranger","instance")
 testing.expect(t,err.code==.None && n==1,"another owner's automation gets its own card")
 n,err=alert_instance_stuck(&f.runtime.router,&uow,"owner","elsewhere")
 testing.expect(t,err.code==.None && n==0,"unrelated instance raises nothing")
 // An automation the caller does not own is never alerted through it.
 raised,rerr:=raise_delivery_alert(&f.runtime.router,&uow,{owner="owner",action_id="other_action",target_instance_id="instance",reason="no_answer"})
 testing.expect(t,rerr.code==.None && !raised,"owner isolation")
 _,_=iface.unit_of_work_commit(&uow)
 c,found:=alert_test_card(t,f)
 testing.expect(t,found && strings.contains(c.details_json,`"reason":"wake_stuck"`),"wake_stuck reason recorded")
 testing.expect(t,strings.contains(c.rationale,"could not wake"),"wake_stuck rationale")
 other,ofound,_:=iface.card_get(&f.repos.cards,"crd_automation_other_action_instance")
 testing.expect(t,ofound && string(other.owner_user_id)=="stranger" && other.operations_json=="[]","stranger card owned by stranger, no Start for an instance it does not own")
 testing.expect_value(t,f.attention_notes,1)
}

// F4 (REQ-WAKE-4): the Bridge report path. Only the hosting Bridge may report
// an instance; the alert is raised once per episode and committed.
alert_bridge_wake_stuck_scenario :: proc(t:^testing.T,f:^Action_Test) {
 _,ok,err:=iface.agent_save_instance(&f.repos.agents,{agent_instance_id="instance",owner_user_id="owner",agent_id="agent",display_name="Night bot #1",runtime_status="stopped",bridge_id="brg_host"})
 testing.expectf(t,ok && err.code==.None,"seed instance: %v",err)
 n,rerr:=report_bridge_wake_stuck(&f.runtime.router,"brg_other","instance")
 testing.expect(t,rerr.code==.None && n==0,"another bridge cannot report the instance")
 n,rerr=report_bridge_wake_stuck(&f.runtime.router,"brg_host","missing")
 testing.expect(t,rerr.code==.None && n==0,"unknown instance is ignored")
 _,found:=alert_test_card(t,f)
 testing.expect(t,!found,"no alert yet")
 testing.expect_value(t,f.attention_notes,0)
 n,rerr=report_bridge_wake_stuck(&f.runtime.router,"brg_host","instance")
 testing.expect(t,rerr.code==.None && n==1,"hosting bridge report raises the alert")
 c,cfound:=alert_test_card(t,f)
 testing.expect(t,cfound && c.status==domain.CARD_STATUS_PENDING && string(c.owner_user_id)=="owner","alert committed for the owner")
 testing.expect(t,strings.contains(c.details_json,`"reason":"wake_stuck"`),"reason wake_stuck")
 testing.expect_value(t,f.attention_notes,1)
 // The bridge re-sends after a reconnect, or a second stuck episode starts
 // before any delivery succeeds: still one alert.
 n,rerr=report_bridge_wake_stuck(&f.runtime.router,"brg_host","instance")
 testing.expect(t,rerr.code==.None && n==0,"deduplicated per episode")
 testing.expect_value(t,f.attention_notes,1)
}

@(test) test_delivery_alert_bridge_wake_stuck_report :: proc(t:^testing.T) {action_test_case(t,alert_bridge_wake_stuck_scenario)}
@(test) test_delivery_alert_first_failure_alerts :: proc(t:^testing.T) {action_test_case(t,alert_first_failure_scenario)}
@(test) test_delivery_alert_same_episode_does_not_realert :: proc(t:^testing.T) {action_test_case(t,alert_repeat_scenario)}
@(test) test_delivery_alert_success_ends_episode :: proc(t:^testing.T) {action_test_case(t,alert_success_ends_episode_scenario)}
@(test) test_delivery_alert_ignores_bridge_offline :: proc(t:^testing.T) {action_test_case(t,alert_bridge_offline_scenario)}
@(test) test_delivery_alert_no_start_for_terminated_target :: proc(t:^testing.T) {action_test_case(t,alert_terminated_target_scenario)}
@(test) test_delivery_alert_no_start_for_live_target :: proc(t:^testing.T) {action_test_case(t,alert_live_target_scenario)}
@(test) test_delivery_alert_rollback_discards_alert :: proc(t:^testing.T) {action_test_case(t,alert_rollback_scenario)}
@(test) test_delivery_alert_instance_stuck_entry_point :: proc(t:^testing.T) {action_test_case(t,alert_instance_stuck_scenario)}

alert_live_arrival_scenario :: proc(t: ^testing.T, f: ^Action_Test) {
	Recorder :: struct { arrivals, changes: int }
	r: Recorder
	f.runtime.router.attention_changed = {
		ctx = &r,
		changed = proc(ctx: rawptr, owner, kind, card_id: string) { (^Recorder)(ctx).changes += 1 },
		arrived = proc(ctx: rawptr, owner, kind, card_id: string, a: events.Attention_Card_Arrival) {
			if a.kind == "other" && a.request_id != "" && card_id == string(ALERT_TEST_CARD) do (^Recorder)(ctx).arrivals += 1
		},
	}
	alert_test_instance(t, f, "stopped")
	alert_test_tick(t, f, "failure", domain.DELIVERY_FAILED, "no_answer")
	alert_test_tick(t, f, "same_episode", domain.DELIVERY_FAILED, "no_answer")
	testing.expect_value(t, r.arrivals, 1)
	alert_test_tick(t, f, "resolved", domain.DELIVERY_DONE)
	testing.expect_value(t, r.arrivals, 1)
	testing.expect_value(t, r.changes, 1)
	alert_test_tick(t, f, "next_episode", domain.DELIVERY_FAILED, "no_answer")
	testing.expect_value(t, r.arrivals, 2)
}

@(test)
test_delivery_alert_announces_only_new_episodes :: proc(t: ^testing.T) {
	action_test_case(t, alert_live_arrival_scenario)
}
