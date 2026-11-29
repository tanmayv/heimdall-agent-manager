package bots

import "core:fmt"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import agent "odin_test:hub/service/agent"
import channel "odin_test:hub/service/channel"

Restart_Admission :: struct {
	service: ^Bots_Service,
	event: channel.Inbound,
	menu: domain.Bot_Restart_Menu,
	choice: Restart_Choice,
}

// Called under the shared lifecycle operation lock and admission transaction,
// after any remote preflight and immediately before accepting the reservation.
// Rebind to current policy and provider readiness before any stop or launch.
restart_admission_guard :: proc(raw: rawptr) -> domain.Domain_Error {
	g := (^Restart_Admission)(raw)
	s := g.service
	current, valid, err := restart_capture(s,g.event)
	if err.code!=.None do return err
	if !valid || current.scope!=g.menu.scope do return domain.domain_error(.Conflict,"restart setup changed")
	menu, found, read_err := s.repo.restart_menu_get(s.repo.ctx,g.menu.binding_id)
	if read_err.code!=.None do return read_err
	if !found || !menu.consumed || menu.code!=g.menu.code || menu.expires_at_ms<=bots_now_ms(s) ||
	   restart_target_check(s,current,g.choice).code!=.None {
		return domain.domain_error(.Conflict,"restart menu is stale or target unavailable")
	}
	return {}
}

restart_apply :: proc(s: ^Bots_Service, event: channel.Inbound, snap: Restart_Snapshot, menu: domain.Bot_Restart_Menu, choice: Restart_Choice) {
	if restart_target_check(s,snap,choice).code!=.None {
		restart_notice(s,event,snap,RESTART_NONE)
		return
	}
	g := Restart_Admission{s,event,menu,choice}
	auth := contracts.Auth_Context{kind=.Internal_User,user_id=snap.binding.owner}
	key := fmt.tprintf("wa_restart_%s",menu.code)
	if choice.action==.Current {
		confirmed := snap.inst
		inst, ok, _ := agent.restart_confirmed_settings(s.agents,auth,&confirmed,key,&g,restart_admission_guard,s.uow_factory)
		current, valid, _ := restart_capture(s,event)
		receipt := RESTART_NONE
		if valid && current.inst.start_ref==key && current.inst.startup_status=="ready" && current.inst.runtime_status=="running" {
			receipt = "Agent is ready with the current settings."
		} else if valid && current.inst.start_ref==key && current.inst.runtime_status=="failed" {
			receipt = "The agent failed to start. Check the shared conversation for details."
		} else if ok {
			receipt = "Restart accepted. Check the shared conversation for readiness."
		} else if valid && current.inst.start_ref==key {
			receipt = "Restart was recorded, but launch delivery is not confirmed. Check the shared conversation before trying again."
		}
		restart_notice(s,event,snap,receipt)
		domain.agent_instance_destroy(&inst)
		return
	}
	op, ok, _ := agent.begin_instance_reconfiguration(s.agents,auth,snap.inst.agent_instance_id,{
		bridge_id=choice.bridge,project_id=string(snap.inst.project_id),provider=choice.provider,
		provider_profile=choice.profile,model=choice.model,runtime_transport=choice.transport,
		expected_revision=snap.inst.configuration_revision,idempotency_key=key,
	},&g,restart_admission_guard,s.uow_factory)
	defer domain.instance_reconfiguration_destroy(&op)
	if !ok {
		// Native admission can be committed before a bridge send fails. A
		// durable operation with this key is never retried as a new restart.
		prev, found, err := iface.instance_reconfiguration_get(s.agents.agents,snap.binding.owner,snap.inst.agent_instance_id,key)
		if !found || err.code!=.None {
			restart_notice(s,event,snap,RESTART_NONE)
			return
		}
		domain.instance_reconfiguration_destroy(&op)
		op = prev
	}
	switch op.phase {
	case .Ready:
		restart_notice(s,event,snap,"Agent is ready with the confirmed setup.")
	case .Failed, .Recovery_Required:
		restart_notice(s,event,snap,"The setup change needs attention. Check the shared conversation before trying again.")
	case .Prepared, .Stopping, .Source_Stopped, .Launching, .Waiting_For_Idle:
		restart_notice(s,event,snap,"Setup change accepted. Check the shared conversation for readiness.")
	}
}
