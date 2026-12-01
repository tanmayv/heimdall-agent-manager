package app_manifest

import "core:mem"
import "core:strings"

@(private)
parse_scripts :: proc(p: ^Parser, m: ^Manifest, object: ^Json_Value) -> bool {
	path :: "scripts"
	object_value(p, path, object) or_return
	if len(object.members) == 0 do return fail(p, path, "must name at least one script")
	if len(object.members) > MAX_SCRIPTS do return fail(p, path, "has more than %d entries", MAX_SCRIPTS)

	m.scripts = make_list(p, Script, len(object.members)) or_return
	for &member, i in object.members {
		at := path_key(p, path, member.key)
		if !name_valid(member.key) do return fail(p, at, "has an invalid name: %s", NAME_RULE)
		if find_process(m, member.key) != nil do return fail(p, at, "is also the name of a process")
		m.scripts[i].name = member.key
		parse_script(p, at, &member.value, &m.scripts[i]) or_return
	}
	return true
}

@(private)
parse_script :: proc(p: ^Parser, path: string, value: ^Json_Value, out: ^Script) -> bool {
	object_value(p, path, value) or_return
	if json_member(value, "expose") != nil do return fail(p, path_key(p, path, "expose"), "is not allowed: a script is never exposed")
	only_fields(p, path, value, "run", "build", "role", "inputs", "timeout", "needs", "volumes", "secrets") or_return
	parse_command(p, path, value, &out.command) or_return
	timeout := count_field(p, path, value, "timeout", 1, MAX_TIMEOUT_SECONDS) or_return
	out.timeout_seconds = timeout.? or_else 0
	inputs := json_member(value, "inputs")
	if inputs == nil do return true
	out.inputs = parse_inputs(p, path_key(p, path, "inputs"), inputs) or_return
	err: mem.Allocator_Error
	out.inputs_text, err = strings.clone(inputs.text, p.arena)
	if err != nil do return fail_memory(p)
	return true
}

@(private)
parse_package_volumes :: proc(p: ^Parser, m: ^Manifest, object: ^Json_Value) -> bool {
	path :: "volumes"
	object_value(p, path, object) or_return
	if len(object.members) > MAX_PACKAGE_VOLUMES do return fail(p, path, "has more than %d entries", MAX_PACKAGE_VOLUMES)
	m.volumes = make_list(p, Package_Volume, len(object.members)) or_return
	for &member, i in object.members {
		at := path_key(p, path, member.key)
		volume_name(p, at, member.key) or_return
		object_value(p, at, &member.value) or_return
		only_fields(p, at, &member.value, "shared") or_return
		m.volumes[i] = {member.key, bool_field(p, at, &member.value, "shared") or_return}
	}
	return true
}

@(private)
volume_name :: proc(p: ^Parser, path, name: string) -> bool {
	if problem := path_problem(name); problem != "" do return fail(p, path, "volume name %s", problem)
	if !name_valid(name) do return fail(p, path, "has an invalid name: %s", NAME_RULE)
	return true
}

@(private)
find_volume :: proc(m: ^Manifest, name: string) -> ^Package_Volume {
	for &volume in m.volumes do if volume.name == name do return &volume
	return nil
}
