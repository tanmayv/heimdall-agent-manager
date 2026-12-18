package agent

import "core:strings"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// Own-chain confinement for sandboxed agents (docs/specs/sandboxed-agents.md,
// M1.9): an instance whose CURRENT generation was launched sandboxed may only
// act within its own task chain. The sole sandbox signal is the hub's launch
// record (iface.agent_instance_launch_mode); nothing the caller sends counts.
// Host-mode instances are never affected.

SANDBOX_OWN_CHAIN_REFUSAL :: "sandboxed agents may only act within their own task chain"

sandbox_chain_refusal :: proc() -> domain.Domain_Error {
	return domain.domain_error(.Capability_Refused, SANDBOX_OWN_CHAIN_REFUSAL)
}

// instance_is_sandboxed: one launch-mode read.
instance_is_sandboxed :: proc(s: ^Agent_Service, inst: domain.Agent_Instance) -> bool {
	if s == nil do return false
	return iface.agent_instance_launch_mode(s.agents, inst) == domain.EXECUTION_MODE_SANDBOX
}

// sandbox_require_own_chain refuses a sandboxed caller whose target lives in a
// different chain than its own (or when either chain is unknown).
sandbox_require_own_chain :: proc(s: ^Agent_Service, inst: domain.Agent_Instance, target_chain_id: string) -> domain.Domain_Error {
	if !instance_is_sandboxed(s, inst) do return {}
	return own_chain_check(inst, target_chain_id)
}

// sandbox_require_own_chain_task resolves the task's chain only for sandboxed
// callers (host callers pay just the launch-mode read). Handlers call it BEFORE
// their own read, and an unknown task is refused exactly like a foreign one, so
// a box cannot probe which task ids exist in other chains.
sandbox_require_own_chain_task :: proc(s: ^Agent_Service, tasks: ^iface.Taskchain_Repository, inst: domain.Agent_Instance, task_id: domain.Task_ID) -> domain.Domain_Error {
	if !instance_is_sandboxed(s, inst) do return {}
	if tasks == nil do return sandbox_chain_refusal()
	task, found, _ := iface.taskchain_get_task(tasks, task_id)
	if !found do return sandbox_chain_refusal()
	return own_chain_check(inst, string(task.chain_id))
}

// sandbox_require_own_chain_instance: chat to another agent is confined to the
// instances of the caller's own chain (its coordinator included).
sandbox_require_own_chain_instance :: proc(s: ^Agent_Service, inst: domain.Agent_Instance, target_instance_id: string) -> domain.Domain_Error {
	if !instance_is_sandboxed(s, inst) do return {}
	target, found, _ := iface.agent_get_instance(s.agents, strings.trim_space(target_instance_id))
	if !found do return sandbox_chain_refusal()
	return own_chain_check(inst, target.chain_id)
}

// sandbox_require_own_chain_fetch covers task.fetch: the task itself and every
// task or directory a ref names (output:<task>, facet:<task>:<n>:<kind>,
// dir:<directory>:<rev>:<path>) must belong to the caller's chain. Other ref
// forms (#<event>, <path>[@<rev>]) only resolve inside the task's own chain.
sandbox_require_own_chain_fetch :: proc(s: ^Agent_Service, tasks: ^iface.Taskchain_Repository, inst: domain.Agent_Instance, task: domain.Task, ref: string) -> domain.Domain_Error {
	if !instance_is_sandboxed(s, inst) do return {}
	if err := own_chain_check(inst, string(task.chain_id)); err.code != .None do return err
	if tasks == nil do return sandbox_chain_refusal()
	r := strings.trim_space(ref)
	named_task := ""
	switch {
	case strings.has_prefix(r, "output:"):
		named_task = strings.trim_space(r[len("output:"):])
	case strings.has_prefix(r, "facet:"):
		rest := r[len("facet:"):]
		if i := strings.index_byte(rest, ':'); i >= 0 do rest = rest[:i]
		named_task = strings.trim_space(rest)
	case strings.has_prefix(r, "dir:"):
		rest := r[len("dir:"):]
		if i := strings.index_byte(rest, ':'); i >= 0 do rest = rest[:i]
		dir_id := strings.trim_space(rest)
		if dir_id == "" do return sandbox_chain_refusal()
		_, found, _ := iface.taskchain_get_directory(tasks, dir_id, domain.Task_Chain_ID(inst.chain_id), task.owner_user_id)
		if !found do return sandbox_chain_refusal()
		return {}
	}
	if named_task == "" || named_task == string(task.task_id) do return {}
	other, found, _ := iface.taskchain_get_task(tasks, domain.Task_ID(named_task))
	if !found do return sandbox_chain_refusal()
	return own_chain_check(inst, string(other.chain_id))
}

@(private = "file")
own_chain_check :: proc(inst: domain.Agent_Instance, target_chain_id: string) -> domain.Domain_Error {
	if inst.chain_id == "" || target_chain_id == "" || inst.chain_id != target_chain_id do return sandbox_chain_refusal()
	return {}
}
