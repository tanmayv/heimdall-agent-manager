package main

import "core:fmt"
import "core:strconv"
import "core:strings"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"

CTL_MEMORY_BUDGET_ERROR :: "--memory-budget-bytes must be 0 (inherit) or an integer of at least 21"
CTL_HUB_TEMPLATES_USAGE :: "ham-ctl hub templates list\n" +
	"ham-ctl hub templates create --name <name> [--memory-budget-bytes <n>]\n" +
	"ham-ctl hub templates update --template-id <id> --memory-budget-bytes <n> (0 uses the Bridge default)"

ctl_memory_budget_flag :: proc(args: []string) -> (value: int, present, ok: bool) {
	raw := option_value(args, "--memory-budget-bytes", "")
	if raw == "" {
		for arg in args {
			if arg == "--memory-budget-bytes" || arg == "--memory-budget-bytes=" do return 0, true, false
		}
		return 0, false, true
	}
	value, ok = strconv.parse_int(raw)
	if !ok || !contracts.bootstrap_memory_budget_valid(value) do return 0, true, false
	return value, true, true
}

Ctl_Template_Create_Body :: struct {
	name, description, persona, instructions: string,
	memory_budget_bytes: int `json:"memory_budget_bytes,omitempty"`,
}

ctl_hub_templates :: proc(hub: Ctl_Hub, action: string, args: []string) {
	switch action {
	case "", "list":
		ctl_hub_request(hub, {method = .GET, path = ctl_api("templates")})
	case "create":
		name := strings.trim_space(option_value(args, "--name", ""))
		if name == "" { fmt.println(CTL_HUB_TEMPLATES_USAGE); return }
		budget, _, valid := ctl_memory_budget_flag(args)
		if !valid { fmt.println(CTL_MEMORY_BUDGET_ERROR); return }
		body := Ctl_Template_Create_Body{
			name = name, description = option_value(args, "--description", ""),
			persona = option_value(args, "--persona", ""), instructions = option_value(args, "--instructions", ""),
			memory_budget_bytes = budget,
		}
		ctl_hub_request(hub, {method = .POST, path = ctl_api("templates"), body = httpc.json_body(body)})
	case "update":
		id := option_value(args, "--template-id", "")
		budget, present, valid := ctl_memory_budget_flag(args)
		if !valid { fmt.println(CTL_MEMORY_BUDGET_ERROR); return }
		if id == "" || !present { fmt.println(CTL_HUB_TEMPLATES_USAGE); return }
		body := struct { memory_budget_bytes: int }{budget}
		ctl_hub_request(hub, {method = .PATCH, path = ctl_api("templates", id), body = httpc.json_body(body)})
	case:
		fmt.println(CTL_HUB_TEMPLATES_USAGE)
	}
}
