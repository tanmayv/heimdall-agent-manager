package taskv2

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import agent "odin_test:hub/service/agent"
import jsonx "odin_test:lib/jsonx"

EV_ATTENTION_FIX_TAKEN :: "attention_fix_taken"
EV_ATTENTION_FIX_RESTORED :: "attention_fix_restored"

Attention_Assignment_Source :: struct {
	chain_id: domain.Task_Chain_ID,
	task_id: domain.Task_ID,
	marker: string,
	brief: string,
	targets: []domain.Attention_Assignment_Target,
	fix, review: bool,
}

Attention_Source_Reader :: proc(ctx: rawptr, auth: contracts.Auth_Context, card_id: domain.Card_ID) -> (Attention_Assignment_Source, domain.Domain_Error)

attention_assign :: proc(svc: ^Service, auth: contracts.Auth_Context, card_id: domain.Card_ID, input: contracts.Attention_Assign_Input, ctx: rawptr, resolve_source: Attention_Source_Reader) -> (domain.Attention_Assignment, domain.Domain_Error) {
	if !contracts.is_user_auth(auth) do return {}, domain.domain_error(.Forbidden, "only the user may assign an attention card")
	if svc == nil || svc.uow_factory == nil || svc.repo == nil || svc.repo.assignments.insert == nil || resolve_source == nil do return {}, domain.domain_error(.Internal_Error, "attention assignment is unavailable")
	if !strings.has_prefix(input.agent_id, "agt_") || strings.trim_space(input.request_id) == "" || len(input.request_id) > 128 || card_id == "" {
		return {}, domain.domain_error(.Validation_Failed, "card, durable agent and request ID are required")
	}
	payload := json_begin()
	json_str(&payload, "agent_id", input.agent_id)
	json_str(&payload, "chain_id", input.chain_id)
	if input.new_instance != nil {
		placement := json_begin()
		json_str(&placement, "bridge_id", input.new_instance.bridge_id)
		json_str(&placement, "provider", input.new_instance.provider)
		json_str(&placement, "model", input.new_instance.model)
		json_str(&placement, "provider_profile", input.new_instance.provider_profile)
		json_raw(&payload, "new_instance", json_end(&placement))
	}
	u, begun, err := begin_uow(svc)
	if !begun do return {}, err
	row, result := attention_assign_in_uow(svc, &u, auth, card_id, input, json_end(&payload), ctx, resolve_source)
	_, commit_err := end_uow(svc, &u, result.code == .None)
		if result.code != .None do return {}, result
	if commit_err.code != .None do return {}, commit_err
	// A synchronous transport failure can compensate after commit, during
	// dispatch. Reflect the durable receipt after that effect has run.
	if latest, e := iface.attention_assignment_list(svc.repo, row.owner, .Request, row.request_id, false); e.code == .None && len(latest) != 0 do row = latest[0]
	return row, {}
}

@(private = "file")
attention_assign_in_uow :: proc(svc: ^Service, u: ^Uow, auth: contracts.Auth_Context, card_id: domain.Card_ID, input: contracts.Attention_Assign_Input, payload: string, ctx: rawptr, resolve: Attention_Source_Reader) -> (domain.Attention_Assignment, domain.Domain_Error) {
	owner := domain.User_ID(auth.user_id)
	old, err := iface.attention_assignment_list(svc.repo, owner, .Request, input.request_id, false)
	if err.code != .None do return {}, err
	if len(old) != 0 {
		if old[0].card_id != card_id || old[0].request_payload != payload do return {}, domain.domain_error(.Conflict, "request ID belongs to a different assignment")
		return old[0], {}
	}
	open, open_err := iface.attention_assignment_list(svc.repo, owner, .Card, string(card_id))
	if open_err.code != .None do return {}, open_err
	if len(open) != 0 do return {}, domain.domain_error(.Conflict, "the card is already assigned")
	source, source_err := resolve(ctx, auth, card_id)
	if source_err.code != .None do return {}, source_err
	chain_id := source.chain_id
	if chain_id == "" do chain_id = domain.Task_Chain_ID(input.chain_id)
	if chain_id == "" do return {}, domain.domain_error(.Validation_Failed, "choose a chain for this card", `{"code":"chain_required"}`)
	if input.chain_id != "" && chain_id != domain.Task_Chain_ID(input.chain_id) do return {}, domain.domain_error(.Conflict, "the card belongs to a different chain")
	chain, chain_ok, chain_err := iface.taskchain_get_chain(svc.repo, chain_id)
	if !chain_ok || chain.owner_user_id != owner {
		if chain_err.code != .None && chain_err.code != .Not_Found do return {}, chain_err
		return {}, domain.domain_error(.Not_Found, "chain not found")
	}
	if chain.status != .Active || chain.publish_state != .Published do return {}, domain.domain_error(.Conflict, "the chain is not active and published")
	durable, present, agent_err := iface.agent_get(svc.agents, input.agent_id)
	if !present || durable.owner_user_id != owner || durable.state != .Active {
		if agent_err.code != .None && agent_err.code != .Not_Found do return {}, agent_err
		return {}, domain.domain_error(.Not_Found, "active agent not found")
	}
	task: domain.Task
	machine := ""
	if source.task_id != "" {
		found: bool
		task, found, err = iface.taskchain_get_task(svc.repo, source.task_id)
		if !found || task.owner_user_id != owner || task.chain_id != chain_id do return {}, domain.domain_error(.Not_Found, "source task not found")
		if !source.fix {
			if err = attention_task_decider_check(svc, chain, task, input.agent_id, source.review); err.code != .None do return {}, err
		}
	}
	if source.fix {
		task, err = attention_fix_target(svc, chain, task)
		if err.code != .None do return {}, err
		for reviewer in brief_reviewer_agents(task.brief_json, context.temp_allocator) do if reviewer == input.agent_id do return {}, domain.domain_error(.Forbidden, "the replacement assignee is a reviewer of this task", `{"code":"reviewer_is_assignee"}`)
		machine, err = attention_fix_machine(svc, task)
		if err.code != .None do return {}, err
	}
	if !source.fix {
		for target in source.targets {
			if target.kind != "task" || target.id == string(source.task_id) do continue
			related, found, e := iface.taskchain_get_task(svc.repo, domain.Task_ID(target.id))
			if !found {
				if e.code != .Not_Found do return {}, e
				continue
			}
			if related.owner_user_id != owner do continue
			related_chain, chain_found, chain_err := iface.taskchain_get_chain(svc.repo, related.chain_id)
			if !chain_found do return {}, chain_err
			if e = attention_task_decider_check(svc, related_chain, related, input.agent_id, target.review); e.code != .None do return {}, e
		}
	}
	inst, inst_err := attention_select_instance(svc, u, auth, chain, input, machine)
	if inst_err.code != .None do return {}, inst_err
	defer domain.agent_instance_destroy(&inst)
	// Explicit identity only admits the first grant. The native matcher needs
	// a fleet row to resume a blocked or changes-requested attempt. Keep any
	// existing row, and exempt the coordinator's pull-only durable identity.
	if chain_coordinator_agent_id(svc, chain) != inst.agent_id {
		now := platform.clock_now(svc.clock)
		if e := iface.taskchain_ensure_fleet(svc.repo, {
			task_chain_id=chain.chain_id, agent_id=inst.agent_id,
			capacity=1, idle_ttl_seconds=600, created_at=now, updated_at=now,
		}); e.code != .None do return {}, e
	}
	a := domain.Attention_Assignment{
		owner=owner, request_id=input.request_id, request_payload=payload, card_id=card_id, source_marker=source.marker,
		source_task_id=source.task_id, chain_id=chain_id, agent_id=input.agent_id, instance_id=inst.agent_instance_id,
		agent_name=durable.name, fix=source.fix, status="assigned",
	}
	view: Task_View
	if source.fix {
		events, event_err := task_fold_events(svc, task)
		if event_err.code != .None do return {}, event_err
		view = fold_task(events, fold_input_for_task(task, true))
		a.previous_assignee = brief_assignee(task.brief_json)
		b := json_begin()
		if task.blocked_on_json != "" do json_raw(&b, "waiting_on", task.blocked_on_json)
		json_bool(&b, "in_review", view.in_review)
		json_int(&b, "previous_attempt", i64(view.attempt_no))
		json_bool(&b, "budget_exhausted", view.budget_exhausted)
		json_bool(&b, "oscillating", view.oscillating)
		a.previous_block = json_end(&b)
	} else {
		task, err = attention_recommendation_task(svc, u, chain, a, source)
		if err.code != .None do return {}, err
	}
	a.work_task_id = task.task_id
	if len(source.targets) != 0 {
		buf, write_err := json.marshal(source.targets, allocator=context.temp_allocator)
		if write_err != nil do return {}, domain.domain_error(.Internal_Error, "could not encode the card decision targets")
		a.decision_targets_json = string(buf)
	}
	if e := svc.repo.assignments.insert(svc.repo.ctx, a); e.code != .None do return {}, e
	if source.fix {
		task, err = attention_fix_start(svc, u, task, input.agent_id)
		if err.code != .None do return {}, err
	}
	if err = attention_grant(svc, u, auth, task, inst); err.code != .None do return {}, err
	if _, err = after_chain_change(svc, u, task.chain_id, task.owner_user_id, .Task_Updated); err.code != .None do return {}, err
	attention_assignment_notify(svc, u, a)
	return a, {}
}

@(private = "file")
attention_fix_target :: proc(svc: ^Service, chain: domain.Task_Chain, source: domain.Task) -> (domain.Task, domain.Domain_Error) {
	if source.task_id == "" do return {}, domain.domain_error(.Conflict, "this fix has no ticket to take over")
	target := source
	if is_recovery_escalated_block(source.blocked_on_json) {
		edges, err := iface.taskchain_list_work_dependencies(svc.repo, chain.chain_id, chain.owner_user_id)
		if err.code != .None do return {}, err
		for edge in edges {
			if edge.edge_kind != domain.WORK_EDGE_RECOVERY || edge.removed_at != "" || edge.dependent != task_item_ref(source.task_id) do continue
			work, found, e := iface.taskchain_get_task(svc.repo, domain.Task_ID(edge.prerequisite.id))
			if !found do return {}, e
			if work.owner_user_id != source.owner_user_id || work.chain_id != source.chain_id do return {}, domain.domain_error(.Conflict, "recovery task is not in the source chain")
			if !domain.task_state_is_terminal(work.state) do target = work
		}
	}
	if target.kind == .Gate || domain.task_state_is_terminal(target.state) || task_is_held(target) || is_recovery_block(target.blocked_on_json) {
		return {}, domain.domain_error(.Conflict, "the ticket cannot be taken over in its current state")
	}
	return target, {}
}

@(private = "file")
attention_fix_machine :: proc(svc: ^Service, task: domain.Task) -> (string, domain.Domain_Error) {
	leases, err := iface.taskchain_list_leases_by_task(svc.repo, task.task_id)
	if err.code != .None do return "", err
	for claim in leases do if claim.kind == domain.LEASE_KIND_WORK && claim.bridge_id != "" do return claim.bridge_id, {}
	events, event_err := task_fold_events(svc, task)
	if event_err.code != .None do return "", event_err
	#reverse for e in events {
		if e.kind != EV_LEASE_GRANTED || jsonx.extract_string(e.payload_json, "kind", domain.LEASE_KIND_WORK, true, context.temp_allocator) != domain.LEASE_KIND_WORK do continue
		if id := jsonx.extract_string(e.payload_json, "bridge_id", "", true, context.temp_allocator); id != "" do return id, {}
	}
	return task.bridge_id, {}
}

@(private = "file")
attention_select_instance :: proc(svc: ^Service, u: ^Uow, auth: contracts.Auth_Context, chain: domain.Task_Chain, input: contracts.Attention_Assign_Input, machine: string) -> (domain.Agent_Instance, domain.Domain_Error) {
	placement := contracts.Attention_New_Instance{}
	// An external-runner row is taken by an external session, never by a
	// Bridge instance picked or created here (12.7 R1).
	if rows, rerr := iface.taskchain_list_fleets_by_chain(svc.repo, chain.chain_id, chain.owner_user_id); rerr.code != .None {
		return {}, rerr
	} else {
		row, has_row := fleet_row_for_agent(rows, input.agent_id)
		delete(rows)
		if has_row && domain.fleet_is_external(row) do return {}, domain.domain_error(.Conflict, "this agent works in the chain only as an external agent; an external session takes the task", `{"code":"external_runner"}`)
	}
	if input.new_instance != nil {
		placement = input.new_instance^
		if placement.bridge_id == "" do return {}, domain.domain_error(.Validation_Failed, "choose a machine for the new instance")
		if machine != "" && machine != placement.bridge_id do return {}, attention_wrong_machine()
	} else {
		instances, err := iface.agent_list_instances_by_chain(svc.agents, chain.owner_user_id, string(chain.chain_id))
		if err.code != .None do return {}, err
		defer {
			for &inst in instances do domain.agent_instance_destroy(&inst)
			delete(instances)
		}
		other_machine := false
		for inst in instances {
			if inst.agent_id != input.agent_id || inst.stopped_by != "" || is_coordinator(svc, chain, inst.agent_instance_id) do continue
			if machine != "" && machine != inst.bridge_id { other_machine = true; continue }
			if _, busy, e := iface.taskchain_get_lease_by_holder(svc.repo, inst.agent_instance_id); busy || e.code != .None && e.code != .Not_Found do continue
			if match_process_fact(svc, u, inst, chain.chain_id).state == .Alive do return domain.agent_instance_clone(inst), {}
		}
		// An enrolled durable agent can use its configured chain placement to
		// launch when no existing instance is idle.
		fleets, fleet_err := iface.taskchain_list_fleets_by_chain(svc.repo, chain.chain_id, chain.owner_user_id)
		if fleet_err.code != .None do return {}, fleet_err
		fleet, fitted := fleet_row_for_agent(fleets, input.agent_id)
		if fitted && fleet.paused do return {}, domain.domain_error(.Conflict, "the agent's chain fleet is paused")
		if !fitted do fleet.agent_id = input.agent_id
		p, placed := resolve_placement_for_assignment(svc, chain, fleet, machine)
		if p.bridge_id == "" && other_machine || machine != "" && p.bridge_id != machine do return {}, attention_wrong_machine()
		if !placed do return {}, domain.domain_error(.Conflict, "no usable default placement for this agent; choose a new instance")
		placement = {p.bridge_id, p.provider, p.model, p.provider_profile}
	}
	if svc.agent_service == nil do return {}, domain.domain_error(.Internal_Error, "instance creation is unavailable")
	inst, ok, err := agent.create_instance_stopped(svc.agent_service, auth, {
		fleet_scope="manual" if input.new_instance != nil else "chain", agent_id=input.agent_id, chain_id=string(chain.chain_id), member_role="worker",
		bridge_id=placement.bridge_id, provider=placement.provider, model=placement.model, provider_profile=placement.provider_profile,
	})
	if !ok do return {}, err
	effect_instance_changed(u, inst.agent_instance_id, "created")
	return inst, {}
}

@(private = "file")
resolve_placement_for_assignment :: proc(svc: ^Service, chain: domain.Task_Chain, fleet: domain.Task_Chain_Fleet, machine: string) -> (Placement, bool) {
	ctx, ok, _ := load_match_context(svc, chain, with_tasks=false)
	if !ok do return {}, false
	defer destroy_match_context(&ctx)
	return resolve_placement(&ctx, domain.Task{bridge_id=machine}, fleet, true)
}

@(private = "file")
attention_wrong_machine :: proc() -> domain.Domain_Error {
	return domain.domain_error(.Conflict, "the replacement must run on the ticket’s worktree machine", `{"code":"wrong_machine"}`)
}

@(private = "file")
attention_recommendation_task :: proc(svc: ^Service, u: ^Uow, chain: domain.Task_Chain, a: domain.Attention_Assignment, source: Attention_Assignment_Source) -> (domain.Task, domain.Domain_Error) {
	now := platform.clock_now(svc.clock)
	b := json_begin()
	json_str(&b, "goal", "Investigate the attention card and submit a recommendation for the user.")
	json_str_array(&b, "acceptance", {"Submit a short recommendation and your reason in the handoff summary", "Do not decide, answer, approve or change the original source"})
	json_str(&b, "assignee", a.agent_id)
	if source.task_id != "" do json_str_array(&b, "inputs", {fmt.tprintf("task:%s", source.task_id)})
	task := domain.Task{
		task_id=domain.Task_ID(platform.generate_id(svc.ids,"task_")), chain_id=chain.chain_id, owner_user_id=chain.owner_user_id,
		title="Recommend a response to the attention card", description=source.brief,
		state=.Ready, kind=.Task, priority=.P1, publish_state=.Published, brief_json=json_end(&b),
		generated_by_json=`{"kind":"attention_recommendation"}`, created_at=now, updated_at=now, published_at=now, ready_since=now,
	}
	saved, ok, err := iface.taskchain_insert_task(svc.repo, task)
	if !ok do return {}, err
	if _, written, e := append_event(svc.repo, svc.clock, saved, hub_actor(), EV_CREATED, "{}"); !written do return {}, e
	if _, written, e := append_event(svc.repo, svc.clock, saved, hub_actor(), EV_PUBLISHED, "{}"); !written do return {}, e
	effect_publish_task(u, saved, "created")
	return saved, {}
}

@(private = "file")
attention_fix_start :: proc(svc: ^Service, u: ^Uow, task: domain.Task, agent_id: string) -> (domain.Task, domain.Domain_Error) {
	task := task
	claims, err := iface.taskchain_list_leases_by_task(svc.repo, task.task_id)
	if err.code != .None do return {}, err
	for claim in claims {
		if ok, e := revoke_claim_in_uow(svc, u, task, claim, hub_actor(), "attention_fix_takeover"); !ok do return {}, e
	}
	fresh, found, e := iface.taskchain_get_task(svc.repo, task.task_id)
	if !found do return {}, e
	if e = attention_replace_assignee(svc, &fresh, agent_id); e.code != .None do return {}, e
	next, _, ok, record_err := record_event(svc, u, fresh, hub_actor(), EV_ATTENTION_FIX_TAKEN, "{}")
	if !ok do return {}, record_err
	return next, {}
}

@(private = "file")
attention_replace_assignee :: proc(svc: ^Service, task: ^domain.Task, agent_id: string) -> domain.Domain_Error {
	value, err := json.parse_string(task.brief_json, allocator=context.temp_allocator)
	b, ok := value.(json.Object)
	if err != nil || !ok do return domain.domain_error(.Internal_Error, "the ticket brief is invalid")
	b["assignee"] = json.String(agent_id)
	encoded, enc_err := json.marshal(b, allocator=context.temp_allocator)
	if enc_err != nil do return domain.domain_error(.Internal_Error, "could not encode the ticket brief")
	task.brief_json = string(encoded)
	_, _, write_err := iface.taskchain_save_task(svc.repo, task^)
	return write_err
}

@(private = "file")
attention_grant :: proc(svc: ^Service, u: ^Uow, auth: contracts.Auth_Context, task: domain.Task, inst: domain.Agent_Instance) -> domain.Domain_Error {
	if rerr := instance_runner_refusal(svc, task, inst); rerr.code != .None do return rerr
	if !ownership_cleanup_pending(svc, task) {
		_, ok, e := lease_claim_in_uow(svc, u, auth, {task_id=task.task_id, instance_id=inst.agent_instance_id})
		if !ok do return e
		return {}
	}
	// Same reservation and receipt activation path as an explicit transfer.
	if _, held, _ := iface.taskchain_get_lease_by_holder(svc.repo, inst.agent_instance_id); held do return domain.domain_error(.Conflict, "the replacement already owns a task")
	lease := domain.Task_Lease{
		lease_id=platform.generate_id(svc.ids,"lease_"), task_id=task.task_id, chain_id=task.chain_id, owner_user_id=task.owner_user_id,
		holder_instance_id=inst.agent_instance_id, kind=domain.LEASE_KIND_WORK, bridge_id=inst.bridge_id,
		attempt_no=task.attempt_no+1, phase=domain.LEASE_PHASE_WAITING, delivery=domain.LEASE_DELIVERY_WAKE,
		granted_at=platform.clock_now(svc.clock), last_beat_at=platform.clock_now(svc.clock),
	}
	if _, ok, err := iface.taskchain_save_lease(svc.repo, lease); !ok do return err
	set_instance_pointer(svc,u,inst.agent_instance_id,string(task.task_id),.Work)
	p := json_begin()
	json_str(&p, "reservation_lease_id", lease.lease_id)
	json_str(&p, "previous_phase", domain.LEASE_PHASE_ACTIVE)
	json_str(&p, "target_instance_id", inst.agent_instance_id)
	_, _, _, err := record_event(svc,u,task,hub_actor(),EV_OWNERSHIP_TRANSFER_REQUESTED,json_end(&p))
	return err
}

attention_assignment_notify :: proc(svc: ^Service, u: ^Uow, a: domain.Attention_Assignment) {
	effect_attention_source(u, string(a.owner), contracts.ATTENTION_SOURCE_ASSIGNMENT, string(a.card_id))
	if a.source_task_id != "" {
		if task, ok, _ := iface.taskchain_get_task(svc.repo, a.source_task_id); ok do effect_attention(u, task)
	}
}

attention_take_back :: proc(svc: ^Service, auth: contracts.Auth_Context, card_id: domain.Card_ID, request_id: string) -> (domain.Attention_Assignment, domain.Domain_Error) {
	if !contracts.is_user_auth(auth) do return {}, domain.domain_error(.Forbidden, "only the user may take back an attention card")
	if svc == nil || svc.uow_factory == nil || svc.repo == nil || svc.repo.assignments.update == nil do return {}, domain.domain_error(.Internal_Error, "attention assignment is unavailable")
	if card_id == "" || strings.trim_space(request_id) == "" do return {}, domain.domain_error(.Validation_Failed, "card and request ID are required")
	u, ok, err := begin_uow(svc)
	if !ok do return {}, err
	rows, e := iface.attention_assignment_list(svc.repo, domain.User_ID(auth.user_id), .Request, request_id, false)
	row: domain.Attention_Assignment
	if e.code == .None {
		if len(rows) == 0 || rows[0].card_id != card_id {
			e = domain.domain_error(.Not_Found, "assignment not found")
		} else {
			row = rows[0]
			switch row.status {
			case "assigned": e = attention_return_in_uow(svc, &u, &row, "taken_back")
			case "returned": e = domain.domain_error(.Conflict, "the agent already submitted")
			}
		}
	}
	_, commit_err := end_uow(svc, &u, e.code == .None)
	if e.code != .None do return {}, e
	return row, commit_err
}

attention_return_in_uow :: proc(svc: ^Service, u: ^Uow, a: ^domain.Attention_Assignment, status: string, reconcile := true) -> domain.Domain_Error {
	task, found, err := iface.taskchain_get_task(svc.repo, a.work_task_id)
	if !found do return err
	if task.owner_user_id != a.owner do return domain.domain_error(.Not_Found, "assigned ticket not found")
	claims, claim_err := iface.taskchain_list_leases_by_task(svc.repo, task.task_id)
	if claim_err.code != .None do return claim_err
	for claim in claims {
		if claim.kind != domain.LEASE_KIND_WORK || claim.holder_instance_id != a.instance_id do continue
		if ok, e := revoke_claim_in_uow(svc, u, task, claim, hub_actor(), "attention_assignment_returned"); !ok do return e
	}
	// Re-read after revocation. The previous attempt's worktree and review
	// ledger are untouched. Only the assignee and block snapshot are restored.
	task, found, err = iface.taskchain_get_task(svc.repo, a.work_task_id)
	if !found do return err
	a.status = status
	if err = svc.repo.assignments.update(svc.repo.ctx, a^); err.code != .None do return err
	if !domain.task_state_is_terminal(task.state) {
		if a.fix {
			if err = attention_replace_assignee(svc, &task, a.previous_assignee); err.code != .None do return err
			_, _, _, err = record_event(svc, u, task, hub_actor(), EV_ATTENTION_FIX_RESTORED, a.previous_block)
		} else {
			// Stop/Take back cancels only the bounded recommendation task.
			_, _, _, err = record_event(svc, u, task, hub_actor(), EV_CANCELLED, `{"reason":"attention_assignment_returned"}`)
		}
		if err.code != .None do return err
	}
	attention_assignment_notify(svc, u, a^)
	if reconcile {
		match_scope_note_task(task.chain_id, task.task_id)
		_, err = after_chain_change(svc, u, task.chain_id, task.owner_user_id, .Task_Updated)
	}
	return err
}

attention_return_for_lease :: proc(svc: ^Service, u: ^Uow, lease: domain.Task_Lease, reconcile := true) -> (bool, domain.Domain_Error) {
	if lease.kind != domain.LEASE_KIND_WORK do return false, {}
	rows, err := iface.attention_assignment_list(svc.repo, lease.owner_user_id, .Work_Task, string(lease.task_id))
	if err.code != .None || len(rows) == 0 || rows[0].instance_id != lease.holder_instance_id do return false, err
	row := rows[0]
	return true, attention_return_in_uow(svc, u, &row, "stopped", reconcile)
}

attention_handoff_return :: proc(svc: ^Service, u: ^Uow, lease: domain.Task_Lease) -> (domain.Task, bool, domain.Domain_Error) {
	handled, err := attention_return_for_lease(svc, u, lease)
	if !handled || err.code != .None do return {}, handled, err
	task, _, read_err := iface.taskchain_get_task(svc.repo, lease.task_id)
	return task, true, read_err
}

attention_return_for_instance :: proc(svc: ^Service, u: ^Uow, instance_id: string) -> (bool, domain.Domain_Error) {
	rows, err := iface.attention_assignment_list(svc.repo, "", .Instance, instance_id)
	if err.code != .None do return false, err
	for &row in rows {
		if err = attention_return_in_uow(svc, u, &row, "stopped"); err.code != .None do return false, err
	}
	return len(rows) != 0, {}
}

attention_record_submission :: proc(svc: ^Service, u: ^Uow, lease: domain.Task_Lease) -> domain.Domain_Error {
	rows, err := iface.attention_assignment_list(svc.repo, lease.owner_user_id, .Work_Task, string(lease.task_id))
	if err.code != .None || len(rows) == 0 do return err
	a := rows[0]
	if a.instance_id != lease.holder_instance_id do return domain.domain_error(.Conflict, "only the assigned instance may submit")
	a.status = "returned"
	a.attempt_no = lease.attempt_no
	if err = svc.repo.assignments.update(svc.repo.ctx, a); err.code != .None do return err
	attention_assignment_notify(svc, u, a)
	return {}
}

attention_record_withdrawal :: proc(svc: ^Service, u: ^Uow, task: domain.Task, instance_id: string) -> domain.Domain_Error {
	rows, err := iface.attention_assignment_list(svc.repo, task.owner_user_id, .Work_Task, string(task.task_id))
	if err.code != .None || len(rows) == 0 do return err
	a := rows[0]
	if a.status != "returned" || a.attempt_no != task.attempt_no || a.instance_id != instance_id do return {}
	a.status = "assigned"
	a.attempt_no = 0
	if err = svc.repo.assignments.update(svc.repo.ctx, a); err.code != .None do return err
	attention_assignment_notify(svc, u, a)
	return {}
}

attention_assignment_decision_guard :: proc(repo: ^iface.Taskchain_Repository, owner: domain.User_ID, task_id: domain.Task_ID, agent_id: string) -> domain.Domain_Error {
	if agent_id == "" || task_id == "" do return {}
	rows, err := iface.attention_assignment_list(repo, owner, .Agent, agent_id)
	if err.code != .None do return err
	denied := domain.domain_error(.Forbidden, "the assigned agent may recommend but cannot decide this card", `{"code":"assigned_agent_cannot_decide"}`)
	for a in rows {
		if a.fix do continue
		if a.source_task_id == task_id do return denied
		for target in attention_assignment_targets(a.decision_targets_json) {
			if target.kind == "task" && target.id == string(task_id) do return denied
		}
	}
	return {}
}

attention_assignment_targets :: proc(raw: string) -> []domain.Attention_Assignment_Target {
	if raw == "" do return nil
	result: []domain.Attention_Assignment_Target
	if json.unmarshal(transmute([]u8)raw, &result, allocator=context.temp_allocator) != nil do return nil
	return result
}

@(private = "file")
attention_task_decider_check :: proc(svc: ^Service, chain: domain.Task_Chain, task: domain.Task, agent_id: string, review: bool) -> domain.Domain_Error {
	// Task control gives the coordinator standing authority even on an Answer
	// card. Memory, permission and generic cards have no coordinator proxy.
	author := task_author_agent(svc, task)
	if review && author == agent_id do return domain.domain_error(.Forbidden, "the author cannot review its own work", `{"code":"author_self_review"}`)
	if chain_coordinator_agent_id(svc, chain) == agent_id do return domain.domain_error(.Forbidden, "choose an agent who cannot decide this ticket", `{"code":"deciding_identity"}`)
	if !review do return {}
	for pin in gate_plan_pins(task) {
		upstream, present, _ := iface.taskchain_get_task(svc.repo, pin.task_id)
		if !present || upstream.owner_user_id != task.owner_user_id do continue
		attempts, attempt_err := iface.taskchain_list_attempts_by_task(svc.repo, upstream.task_id, task.owner_user_id)
		if attempt_err.code != .None do return attempt_err
		for attempt in attempts {
			if attempt.attempt_no != pin.attempt_no do continue
			inst, exists, _ := iface.agent_get_instance(svc.agents, attempt.holder_instance_id)
			if !exists do continue
			defer domain.agent_instance_destroy(&inst)
			if inst.agent_id == agent_id do return domain.domain_error(.Forbidden, "the author cannot review its own plan", `{"code":"author_self_review"}`)
		}
	}
	for reviewer in required_reviewers(task, author) do if reviewer == agent_id do return domain.domain_error(.Forbidden, "choose an agent who cannot decide this review", `{"code":"deciding_identity"}`)
	return {}
}

attention_assignment_details :: proc(svc: ^Service, a: domain.Attention_Assignment) -> string {
	if a.status != "returned" || a.fix || a.attempt_no <= 0 do return ""
	task, found, _ := iface.taskchain_get_task(svc.repo, a.work_task_id)
	if !found || task.owner_user_id != a.owner do return ""
	handoff, have := get_facet(svc, task, a.attempt_no, FACET_HANDOFF)
	if !have do return ""
	return jsonx.extract_string(handoff.body_json, "summary", "", true, context.temp_allocator)
}

attention_assignment_holder_guard :: proc(svc: ^Service, task: domain.Task, instance_id: string) -> domain.Domain_Error {
	rows, err := iface.attention_assignment_list(svc.repo, task.owner_user_id, .Work_Task, string(task.task_id))
	if err.code != .None do return err
	if len(rows) > 0 && rows[0].instance_id != instance_id do return domain.domain_error(.Conflict, "this work is reserved for the assigned instance")
	return {}
}

task_is_attention_recommendation :: proc(task: domain.Task) -> bool {
	return jsonx.extract_string(task.generated_by_json, "kind", "", true, context.temp_allocator) == "attention_recommendation"
}

attention_assignment_option :: proc(svc: ^Service, a: domain.Attention_Assignment) -> string {
	if a.status != "returned" || a.fix || a.attempt_no <= 0 do return ""
	task, found, _ := iface.taskchain_get_task(svc.repo, a.work_task_id)
	if !found || task.owner_user_id != a.owner do return ""
	facet, have := get_facet(svc, task, a.attempt_no, FACET_USER_ASK)
	if !have do return ""
	ask, why := contracts.user_ask_parse(facet.body_json)
	return ask.recommended if why == "" else ""
}

// Central terminal transition: a cancelled recommendation is auxiliary work,
// not a failed requirement of the user's chain. Its native scope decision and
// assignment closure commit together, including when the chain is closing.
attention_task_terminal :: proc(svc: ^Service, u: ^Uow, task: domain.Task) -> domain.Domain_Error {
	rows, err := iface.attention_assignment_list(svc.repo, task.owner_user_id, .Work_Task, string(task.task_id))
	if err.code != .None do return err
	if len(rows) != 0 {
		a := rows[0]
		a.status = "cancelled" if task.state == .Cancelled else "returned"
		if err = svc.repo.assignments.update(svc.repo.ctx, a); err.code != .None do return err
		attention_assignment_notify(svc, u, a)
	}
	if task.state == .Cancelled && task_is_attention_recommendation(task) {
		_, saved, scope_err := iface.taskchain_append_work_scope_decision(svc.repo, {
			chain_id=task.chain_id, owner_user_id=task.owner_user_id, item=task_item_ref(task.task_id),
			action="exclude", reason="Recommendation cancelled; not required for chain completion",
			actor_kind=ACTOR_HUB, created_at=platform.clock_now(svc.clock),
		})
		if !saved do return scope_err
		effect_publish_chain(u, task.chain_id, task.owner_user_id, "work_scope_changed")
	}
	return {}
}
