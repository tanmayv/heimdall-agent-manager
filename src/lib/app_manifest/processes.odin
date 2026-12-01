package app_manifest

import "core:strings"

@(private)
parse_processes :: proc(p: ^Parser, m: ^Manifest, object: ^Json_Value) -> bool {
	path :: "processes"
	object_value(p, path, object) or_return
	if len(object.members) == 0 do return fail(p, path, "must name at least one process")
	if len(object.members) > MAX_PROCESSES do return fail(p, path, "has more than %d entries", MAX_PROCESSES)

	m.processes = make_list(p, Process, len(object.members)) or_return
	for &member, i in object.members {
		at := path_key(p, path, member.key)
		if !name_valid(member.key) do return fail(p, at, "has an invalid name: %s", NAME_RULE)
		m.processes[i].name = member.key
		parse_process(p, at, &member.value, &m.processes[i]) or_return
	}
	return true
}

@(private)
NAME_RULE :: "use a-z, 0-9 and inner dashes, starting with a letter, at most 63 characters"
@(private)
ENV_RULE :: "use A-Z, 0-9 and underscores, starting with a letter, at most 63 characters"

@(private)
parse_process :: proc(p: ^Parser, path: string, value: ^Json_Value, out: ^Process) -> bool {
	object_value(p, path, value) or_return
	only_fields(
		p, path, value,
		"run", "build", "role", "port", "needs", "expose", "health", "volumes", "secrets", "migrate", "snapshot", "restart",
	) or_return
	parse_command(p, path, value, out) or_return
	out.migrate = text_field(p, path, value, "migrate", COMMAND_MAX_BYTES) or_return
	out.snapshot = text_field(p, path, value, "snapshot", COMMAND_MAX_BYTES) or_return

	port := text_field(p, path, value, "port", NAME_MAX_BYTES) or_return
	switch port {
	case "":
	case "http": out.port = .HTTP
	case "tcp": out.port = .TCP
	case: return fail(p, path_key(p, path, "port"), "must be \"http\" or \"tcp\"; the machine picks the number")
	}

	out.expose = bool_field(p, path, value, "expose") or_return
	if out.expose {
		at := path_key(p, path, "expose")
		if out.port != .HTTP do return fail(p, at, "needs port \"http\"")
	}
	parse_restart(p, path, value, out) or_return
	return parse_health(p, path, value, out)
}

// parse_command reads what processes and scripts have in common.
@(private)
parse_command :: proc(p: ^Parser, path: string, value: ^Json_Value, out: ^Process) -> bool {
	out.run = text_field(p, path, value, "run", COMMAND_MAX_BYTES, required = true) or_return
	out.build = text_field(p, path, value, "build", COMMAND_MAX_BYTES) or_return
	out.role = text_field(p, path, value, "role", NAME_MAX_BYTES, required = true) or_return
	if !name_valid(out.role) do return fail(p, path_key(p, path, "role"), "is not a valid role: %s", NAME_RULE)
	parse_needs(p, path, value, out) or_return
	parse_volumes(p, path, value, out) or_return
	return parse_secrets(p, path, value, out)
}

@(private)
parse_restart :: proc(p: ^Parser, path: string, value: ^Json_Value, out: ^Process) -> bool {
	at := path_key(p, path, "restart")
	restart := text_field(p, path, value, "restart", NAME_MAX_BYTES) or_return
	switch restart {
	case "": out.restart = .On_Failure
	case "never": out.restart = .Never
	case "on-failure": out.restart = .On_Failure
	case "always": out.restart = .Always
	case: return fail(p, at, "must be \"never\", \"on-failure\" or \"always\"")
	}
	return true
}

@(private)
parse_health :: proc(p: ^Parser, path: string, value: ^Json_Value, out: ^Process) -> bool {
	health := json_member(value, "health")
	if health == nil do return true
	at := path_key(p, path, "health")
	object_value(p, at, health) or_return
	only_fields(p, at, health, "http") or_return
	http := json_member(health, "http")
	http_path := path_key(p, at, "http")
	if http == nil do return fail(p, http_path, "is required")
	if http.kind != .String do return fail(p, http_path, "must be text")
	if problem := url_path_problem(http.text); problem != "" do return fail(p, http_path, "%s", problem)
	if out.port != .HTTP do return fail(p, at, "needs port \"http\"")
	out.health = http.text
	return true
}

@(private)
parse_needs :: proc(p: ^Parser, path: string, value: ^Json_Value, out: ^Process) -> bool {
	needs := json_member(value, "needs")
	if needs == nil do return true
	at := path_key(p, path, "needs")
	list_value(p, at, needs, MAX_NEEDS) or_return
	out.needs = make_list(p, string, len(needs.items)) or_return
	for &item, i in needs.items {
		item_path := path_index(p, at, i)
		if item.kind != .String || !name_valid(item.text) do return fail(p, item_path, "must be the name of a process")
		for earlier in out.needs[:i] do if earlier == item.text do return fail(p, item_path, "is listed twice")
		out.needs[i] = item.text
	}
	return true
}

@(private)
parse_volumes :: proc(p: ^Parser, path: string, value: ^Json_Value, out: ^Process) -> bool {
	volumes := json_member(value, "volumes")
	if volumes == nil do return true
	at := path_key(p, path, "volumes")
	object_value(p, at, volumes) or_return
	if len(volumes.members) > MAX_VOLUMES do return fail(p, at, "has more than %d entries", MAX_VOLUMES)
	out.volumes = make_list(p, Volume, len(volumes.members)) or_return
	for &member, i in volumes.members {
		item_path := path_key(p, at, member.key)
		volume_name(p, item_path, member.key) or_return
		env := env_value(p, item_path, &member.value) or_return
		for earlier in out.volumes[:i] do if earlier.env == env do return fail(p, item_path, "uses an environment variable that another volume here already uses")
		out.volumes[i] = {member.key, env}
	}
	return true
}

@(private)
parse_secrets :: proc(p: ^Parser, path: string, value: ^Json_Value, out: ^Process) -> bool {
	secrets := json_member(value, "secrets")
	if secrets == nil do return true
	at := path_key(p, path, "secrets")
	list_value(p, at, secrets, MAX_SECRETS) or_return
	out.secrets = make_list(p, string, len(secrets.items)) or_return
	for &item, i in secrets.items {
		item_path := path_index(p, at, i)
		env := env_value(p, item_path, &item) or_return
		for earlier in out.secrets[:i] do if earlier == env do return fail(p, item_path, "is listed twice")
		for volume in out.volumes do if volume.env == env do return fail(p, item_path, "uses the environment variable of a volume here")
		out.secrets[i] = env
	}
	return true
}

// env_value reads an environment variable name. The text is never echoed: people paste values
// where names belong.
@(private)
env_value :: proc(p: ^Parser, path: string, value: ^Json_Value) -> (env: string, ok: bool) {
	if value.kind != .String do return "", fail(p, path, "must be the name of an environment variable")
	if !env_name_valid(value.text) do return "", fail(p, path, "is not a valid environment variable name: %s", ENV_RULE)
	if env_name_reserved(value.text) do return "", fail(p, path, "is an environment variable the platform reserves")
	return value.text, true
}

@(private)
volume_owner :: proc(m: ^Manifest, name: string) -> ^Process {
	for &process in m.processes do for volume in process.volumes do if volume.name == name do return &process
	return nil
}

// check_volumes requires every used volume to be declared, and keeps each to one process. Shared
// or not, a volume never has two processes: sharing is with scripts.
@(private)
check_volumes :: proc(p: ^Parser, m: ^Manifest) -> bool {
	declared :: proc(p: ^Parser, m: ^Manifest, path: string, used: []Volume) -> bool {
		for volume in used do if find_volume(m, volume.name) == nil {
			return fail(p, path_key(p, path_key(p, path, "volumes"), volume.name), "is not declared in the package's volumes")
		}
		return true
	}
	for process in m.processes do declared(p, m, path_key(p, "processes", process.name), process.volumes) or_return
	for &script in m.scripts {
		path := path_key(p, "scripts", script.name)
		declared(p, m, path, script.volumes) or_return
		// It could never run: its volume needs the app stopped and its process needs it started.
		if len(script.needs) > 0 && script_needs_app_stopped(m, &script) {
			return fail(p, path_key(p, path, "needs"), "needs a process, but uses a process's volume that is not shared")
		}
	}
	for process, i in m.processes {
		for volume in process.volumes {
			for earlier in m.processes[:i] {
				for other in earlier.volumes {
					if other.name != volume.name do continue
					at := path_key(p, path_key(p, path_key(p, "processes", process.name), "volumes"), volume.name)
					return fail(p, at, "already belongs to process %s: a volume has one owner", earlier.name)
				}
			}
		}
	}
	return true
}

// check_needs requires every target to be a process and the graph to have no cycle. Nothing can need
// a script, so a script is never part of a cycle.
@(private)
check_needs :: proc(p: ^Parser, m: ^Manifest) -> bool {
	index_of :: proc(m: ^Manifest, name: string) -> int {
		for process, i in m.processes do if process.name == name do return i
		return -1
	}
	for process in m.processes {
		for need, i in process.needs {
			at := path_key(p, path_key(p, "processes", process.name), "needs")
			if index_of(m, need) < 0 do return fail(p, path_index(p, at, i), "is not a process in this manifest")
		}
	}
	for script in m.scripts {
		for need, i in script.needs {
			at := path_key(p, path_key(p, "scripts", script.name), "needs")
			if index_of(m, need) < 0 do return fail(p, path_index(p, at, i), "is not a process in this manifest")
		}
	}
	// Repeatedly settle processes whose needs are all settled. Whatever is left cannot start.
	settled: [MAX_PROCESSES]bool
	for progress := true; progress; {
		progress = false
		next: for process, i in m.processes {
			if settled[i] do continue
			for need in process.needs do if !settled[index_of(m, need)] do continue next
			settled[i] = true
			progress = true
		}
	}
	start := -1
	for _, i in m.processes do if !settled[i] {
		start = i
		break
	}
	if start < 0 do return true

	// Every unsettled process needs another unsettled one, so following them must repeat.
	trail: [MAX_PROCESSES]int
	seen_at: [MAX_PROCESSES]int
	for &at in seen_at do at = -1
	length := 0
	current := start
	for seen_at[current] < 0 {
		seen_at[current] = length
		trail[length] = current
		length += 1
		for need in m.processes[current].needs {
			target := index_of(m, need)
			if settled[target] do continue
			current = target
			break
		}
	}
	names := make([dynamic]string, p.arena)
	for at in trail[seen_at[current]:length] do append(&names, m.processes[at].name)
	append(&names, m.processes[current].name)
	at := path_key(p, path_key(p, "processes", m.processes[current].name), "needs")
	cycle, err := strings.join(names[:], " -> ", p.arena)
	if err != nil do return fail_memory(p)
	return fail(p, at, "is a dependency cycle: %s", cycle)
}
