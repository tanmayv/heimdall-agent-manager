package main

import "core:encoding/json"
import "core:strings"
import taskseal "odin_test:lib/taskseal"

bridge_task_prose_method :: proc(method: string) -> bool {
	switch method {
	case "agent.lease.submit", "agent.lease.handoff", "agent.lease.switch", "agent.lease.block",
		"agent.task.create", "agent.task.update", "agent.task_chain.propose", "agent.chain.propose", "agent.work.complete":
		return true
	}
	return false
}

// Fail before invoking the relay transport. The CLI normally sends envelopes,
// but raw callers may choose to seal their own values or receive a local 400.
bridge_task_prose_sealed :: proc(method: string, params: json.Value) -> bool {
	if !bridge_task_prose_method(method) do return true
	obj, ok := params.(json.Object)
	if !ok do return false
	switch method {
	case "agent.lease.submit", "agent.lease.handoff", "agent.lease.switch", "agent.lease.block":
		return taskseal.lease(&obj, nil)
	case "agent.work.complete":
		summary, typed := obj["summary"].(json.String)
		return typed && taskseal.is_sealed(string(summary))
	case "agent.task_chain.propose", "agent.chain.propose":
		tasks, present := obj["tasks"]
		return !present || taskseal.proposal(tasks, nil)
	case "agent.task.create", "agent.task.update":
		// F6: a description becomes agent instructions; it is never sent in plain text.
		if desc, typed := obj["description"].(json.String); typed && strings.trim_space(string(desc)) != "" && !taskseal.is_sealed(strings.trim_space(string(desc))) do return false
		if brief, present := obj["brief"]; present {
			fields, typed := brief.(json.Object)
			if !typed do return false
			if _, sealed := taskseal.transform(&fields, .Brief, nil); !sealed do return false
			if goal, has := fields["goal"].(json.String); has && goal != "" do return true
		}
		if method == "agent.task.create" {
			desc, _ := obj["description"].(json.String)
			title, _ := obj["title"].(json.String)
			fallback := strings.trim_space(string(desc))
			if fallback == "" do fallback = strings.trim_space(string(title))
			return fallback == "" || taskseal.is_sealed(fallback)
		}
	}
	return true
}

bridge_task_prose_rest_sealed :: proc(target, body: string) -> bool {
	path := target
	if q := strings.index_byte(path, '?'); q >= 0 do path = path[:q]
	parts := strings.split(strings.trim_space(path), "/", context.temp_allocator)
	verb := ""
	wrapped := false
	if len(parts) == 6 && parts[1] == "api" && parts[2] == "v1" {
		switch parts[3] {
		case "agent-actions":
			wrapped = true
			switch parts[4] {
			case "work": if parts[5] == "complete" do verb = "agent.work.complete"
			case "lease": verb = strings.concatenate({"agent.lease.", parts[5]}, context.temp_allocator)
			case "tasks": verb = strings.concatenate({"agent.task.", parts[5]}, context.temp_allocator)
			case "chain": verb = strings.concatenate({"agent.task_chain.", parts[5]}, context.temp_allocator)
			}
		case "task-chains":
			if parts[5] == "propose" do verb = "agent.task_chain.propose"
			if parts[5] == "tasks" do verb = "agent.task.create"
		}
	} else if len(parts) == 7 && parts[1] == "api" && parts[2] == "v1" && parts[3] == "task-chains" && parts[5] == "work" && parts[6] == "complete" {
		verb = "agent.work.complete"
	} else if len(parts) == 7 && parts[1] == "api" && parts[2] == "v1" && parts[3] == "task-chains" && parts[5] == "tasks" {
		verb = "agent.task.update"
	}
	if !bridge_task_prose_method(verb) do return true
	obj, parsed := taskseal.object(body)
	if !parsed do return false
	return bridge_task_prose_sealed(verb, obj["params"] if wrapped else obj)
}

bridge_task_prose_relay_refusal :: proc() -> Bridge_Local_Relay_Result {
	return {status=400,ok=true,body=strings.clone(`{"error":{"code":"task_prose_unsealed","message":"seal task requirements and handoff text before sending to the Hub"}}`)}
}
