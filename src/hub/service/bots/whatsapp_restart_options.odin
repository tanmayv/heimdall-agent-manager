package bots

import "core:fmt"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import agent "odin_test:hub/service/agent"
import channel "odin_test:hub/service/channel"
import placement "odin_test:hub/service/placement"
import provider "odin_test:hub/service/provider"

restart_current :: proc(inst: domain.Agent_Instance) -> Restart_Choice {
	return {.Current,inst.bridge_id,inst.provider,domain.profile_effective_id(inst.provider,inst.provider_profile),
		inst.model,contracts.runtime_transport_or_pty(inst.runtime_transport),0}
}

// A menu reads readiness, it does not ask the Bridge to re-detect a profile.
restart_resolve_transport :: proc(s: ^Bots_Service, target: Restart_Choice, mode: string) -> (string,domain.Domain_Error) {
	ps := provider.Provider_Service{repo=s.providers.repo,bridges=s.bridges}
	return provider.resolve_runtime_transport(&ps,target.bridge,target.provider,target.profile,mode)
}

restart_modes :: proc(s: ^Bots_Service, target: Restart_Choice) -> []string {
	if s.providers==nil do return nil
	modes := make([dynamic]string,0,2,context.temp_allocator)
	for mode in ([]string{"acp","pty"}) {
		selected, err := restart_resolve_transport(s,target,mode)
		if err.code==.None && selected==mode do append(&modes,mode)
	}
	return modes[:]
}

restart_target_check :: proc(s: ^Bots_Service, snap: Restart_Snapshot, target: Restart_Choice) -> domain.Domain_Error {
	inst := snap.inst
	if target.bridge=="" || target.provider=="" || target.model=="" || !contracts.runtime_transport_valid(target.transport) {
		return domain.domain_error(.Validation_Failed,"launch setup is incomplete")
	}
	ps := bots_placement(s)
	bridge, found, read_err := iface.bridge_get_bridge(ps.bridges,target.bridge)
	if !found || read_err.code!=.None do return domain.domain_error(.Bridge_Offline,"machine is unavailable")
	req := placement.Requirements{owner=snap.binding.owner,agent_id=inst.agent_id}
	if target.action!=.Current {
		req.features = {"instance_reconfiguration_v1"}
		source, source_found, _ := iface.bridge_get_bridge(ps.bridges,inst.bridge_id)
		if !source_found || !placement.bridge_has_feature(source,"instance_reconfiguration_v1") {
			return domain.domain_error(.Conflict,"machine does not support configuration changes")
		}
	}
	if eligible, reason := placement.bridge_eligible(&ps,bridge,req); !eligible do return placement.eligibility_error(&ps,bridge,reason)
	inst.bridge_id,inst.provider,inst.provider_profile,inst.model = target.bridge,target.provider,target.profile,target.model
	auth := contracts.Auth_Context{kind=.Internal_User,user_id=snap.binding.owner}
	if _, ok, err := agent.validate_pinned_provider_model(s.agents,auth,inst,target.provider,target.model); !ok {
		return err if err.code!=.None else domain.domain_error(.Provider_Unavailable,"provider is unavailable")
	}
	selected, err := restart_resolve_transport(s,target,target.transport)
	if err.code!=.None do return err
	if selected!=target.transport do return domain.domain_error(.Invalid_Transport,"saved transport is unavailable")
	return {}
}

restart_unavailable_reason :: proc(err: domain.Domain_Error) -> string {
	#partial switch err.code {
	case .Bridge_Offline,.Bridge_Busy:
		return "Its machine is offline or unreachable."
	case .Invalid_Transport,.ACP_Unavailable,.ACP_Installing:
		return "Its saved runtime mode is no longer available."
	case .Provider_Unavailable,.Unprocessable_Entity:
		return "Its provider, profile or model is no longer available."
	case .Forbidden:
		return "Current placement settings do not allow it."
	}
	return "Its configuration is not currently launchable."
}

restart_label :: proc(value: string, limit: int) -> string {
	// Provider and bridge labels are data, never menu markup or new rows.
	b := strings.builder_make(context.temp_allocator)
	for r in value {
		c := r
		if strings.builder_len(b)>=limit-4 {
			strings.write_string(&b,"…")
			break
		}
		if c<32 || c==127 || c==0x2028 || c==0x2029 || c==0x200e || c==0x200f ||
		   (c>=0x202a && c<=0x202e) || (c>=0x2066 && c<=0x2069) { c = ' ' }
		strings.write_rune(&b,c)
	}
	return strings.to_string(b)
}

restart_bridge_label :: proc(s: ^Bots_Service, bridge_id: string) -> string {
	b, found, _ := iface.bridge_get_bridge(s.bridges,bridge_id)
	if !found do return restart_label(bridge_id,96)
	name := b.label if b.label!="" else b.machine_hostname
	if name=="" || name==bridge_id do return restart_label(bridge_id,96)
	return fmt.tprintf("%s (%s)",restart_label(name,96),restart_label(bridge_id,96))
}

restart_full_label :: proc(s: ^Bots_Service, c: Restart_Choice) -> string {
	// Display only: the canonical transport name, upper-cased (unknown reads as PTY).
	name := contracts.runtime_transport_canonical(c.transport)
	transport := strings.to_upper(name if name != "" else "pty", context.temp_allocator)
	return fmt.tprintf("%s · %s · %s · profile %s · %s",restart_bridge_label(s,c.bridge),
		restart_label(c.provider,96),restart_label(c.model,264),restart_label(c.profile,96),transport)
}

// Shared placement supplies online, owner-scoped detected models. Use the
// same explicit-destination predicate as launch (not automatic placement,
// which collapses wildcard rules to a single model).
restart_candidates :: proc(s: ^Bots_Service, snap: Restart_Snapshot, bridge_id: string) -> []Restart_Choice {
	ps := bots_placement(s)
	source, found, _ := iface.bridge_get_bridge(ps.bridges,snap.inst.bridge_id)
	if !found || !placement.bridge_has_feature(source,"instance_reconfiguration_v1") do return nil
	state, active, _ := iface.bot_web_activation_get(s.repo,snap.binding.owner)
	if !active do return nil
	bot, owned, _ := iface.bot_get(s.repo,state.bot_id)
	if !owned || bot.owner_user_id!=snap.binding.owner do return nil
	policy, err := iface.placement_list(s.repo,state.bot_id)
	if err.code!=.None do return nil
	rules := bots_rules(policy)
	rows := placement.candidates(&ps,{owner=snap.binding.owner,agent_id=snap.inst.agent_id,only_bridge=bridge_id,
		features={"instance_reconfiguration_v1"}},context.temp_allocator)
	support := make(map[string]bool,context.temp_allocator)
	available := make(map[[3]string]bool,context.temp_allocator)
	choices := make([dynamic]Restart_Choice,context.temp_allocator)
	for c in rows {
		if !placement.allows_explicit_destination(rules,c) do continue
		allowed, checked := support[c.bridge_id]
		if !checked {
			allowed = bot.agent_id==snap.inst.agent_id || placement.agent_bridge_support_check(&ps,bot.agent_id,c.bridge_id).code==.None
			support[c.bridge_id] = allowed
		}
		if !allowed do continue
		next := Restart_Choice{.Model,c.bridge_id,c.provider,c.provider_profile,c.model,"",0}
		key := [3]string{c.bridge_id,c.provider,c.provider_profile}
		has_mode, checked_mode := available[key]
		if !checked_mode {
			has_mode = len(restart_modes(s,next))>0
			available[key] = has_mode
		}
		if has_mode do append(&choices,next)
	}
	return choices[:]
}

restart_choice_menu :: proc(s: ^Bots_Service, event: channel.Inbound, snap: Restart_Snapshot, select: Restart_Choice) -> domain.Domain_Error {
	if select.action==.Model {
		choices := make([dynamic]Restart_Choice,context.temp_allocator)
		labels := make([dynamic]string,context.temp_allocator)
		for mode in restart_modes(s,select) {
			opt := select
			opt.action,opt.transport = .Apply,mode
			if restart_target_check(s,snap,opt).code!=.None do continue
			action := "Move and restart" if opt.bridge!=snap.inst.bridge_id else "Restart with this setup"
			append(&choices,opt)
			append(&labels,fmt.tprintf("%s\n   %s",action,restart_full_label(s,opt)))
		}
		if len(choices)>0 do return restart_save_and_send(s,event,snap,"Confirm the full setup. Selecting an option restarts the agent.",choices[:],labels[:])
		restart_notice(s,event,snap,RESTART_NONE)
		return {}
	}

	choices := make([dynamic]Restart_Choice,context.temp_allocator)
	labels := make([dynamic]string,context.temp_allocator)
	rows := restart_candidates(s,snap,select.bridge)
	title := "Choose a machine."
	if select.bridge=="" {
		machine: for c in rows {
			for seen in choices do if seen.bridge==c.bridge do continue machine
			append(&choices,Restart_Choice{action=.Bridge,bridge=c.bridge})
			append(&labels,restart_bridge_label(s,c.bridge))
		}
	} else {
		title = fmt.tprintf("Choose a provider and model on %s.",restart_bridge_label(s,select.bridge))
		counts := make(map[string]int,context.temp_allocator)
		// Prefer the current/default profile for a given model, then a
		// detected alternative. Cap distinct models across all profiles.
		for priority in 0..<3 {
			outer: for c in rows {
				rank := 2
				if c.profile==c.provider do rank=1
				if c.provider==snap.inst.provider && c.profile==domain.profile_effective_id(snap.inst.provider,snap.inst.provider_profile) do rank=0
				if rank!=priority || counts[c.provider]>=RESTART_MAX_MODELS do continue
				for seen in choices do if seen.provider==c.provider && seen.model==c.model do continue outer
				counts[c.provider]+=1
				append(&choices,c)
				append(&labels,fmt.tprintf("%s · %s · profile %s",restart_label(c.provider,64),
					restart_label(c.model,264),restart_label(c.profile,80)))
			}
		}
	}
	start := select.page*RESTART_PAGE_SIZE
	if start<0 || start>=len(choices) {
		restart_notice(s,event,snap,RESTART_NONE)
		return {}
	}
	end := min(start+RESTART_PAGE_SIZE,len(choices))
	page := make([dynamic]Restart_Choice,context.temp_allocator)
	page_labels := make([dynamic]string,context.temp_allocator)
	append(&page,..choices[start:end])
	append(&page_labels,..labels[start:end])
	if end<len(choices) {
		append(&page,Restart_Choice{action=.Bridge_Page if select.bridge=="" else .Model_Page,bridge=select.bridge,page=select.page+1})
		append(&page_labels,"More options")
	}
	return restart_save_and_send(s,event,snap,title,page[:],page_labels[:])
}
