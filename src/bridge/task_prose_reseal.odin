package main

import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "odin_test:contracts"
import httpc "odin_test:lib/httpc"
import taskseal "odin_test:lib/taskseal"
import vault "odin_test:lib/vault"

Bridge_Task_Prose_Counts :: struct {
	scanned, eligible, changed, conflicts: int,
}

bridge_reseal_task_prose :: proc(args: []string) -> bool {
	if option_value(args, "--config", "") == "" {
		fmt.eprintln("reseal-task-prose requires --config for the enrolled bridge")
		return false
	}
	if has_flag(args, "--dry-run") && has_flag(args, "--apply") {
		fmt.eprintln("use --dry-run or --apply, not both")
		return false
	}
	cfg := bridge_config_from_args(args)
	if !keystore_bridge_id_is_enrolled(cfg.daemon_id) || cfg.bridge_token == "" || !bridge_keystore_set_hub(cfg.daemon_url) {
		fmt.eprintln("the config must name an enrolled bridge and usable Hub")
		return false
	}
	bridge_config = cfg
	kr, unlocked := bridge_read_vault_keyring()
	defer vault.keyring_wipe(&kr)
	if !unlocked {
		fmt.eprintln("unlock this bridge vault before re-sealing")
		return false
	}
	apply := has_flag(args, "--apply")
	counts: Bridge_Task_Prose_Counts
	success := bridge_reseal_task_prose_kind(cfg, &kr, "brief", .Brief, apply, &counts) &&
		bridge_reseal_task_prose_kind(cfg, &kr, "handoff", .Handoff, apply, &counts) &&
		bridge_reseal_task_prose_kind(cfg, &kr, "proposal", .Proposal, apply, &counts) &&
		bridge_reseal_task_prose_kind(cfg, &kr, "task-event", .Task_Event, apply, &counts)
	fmt.printfln("dry_run=%v scanned=%d eligible=%d changed=%d conflicts=%d", !apply, counts.scanned, counts.eligible, counts.changed, counts.conflicts)
	return success && counts.conflicts == 0
}

bridge_reseal_task_prose_kind :: proc(cfg: Bridge_Config, kr: ^vault.Vault_Keyring, path_kind: string, kind: taskseal.Kind, apply: bool, counts: ^Bridge_Task_Prose_Counts, send := bridge_hub_http_send_alloc) -> bool {
	path := [?]string{"api","v1","bridge","task-prose",path_kind}
	headers := [?]httpc.Header{httpc.bearer(cfg.bridge_token)}
	url := bridge_hub_url(cfg.daemon_url)
	after: i64
	for {
		// Release each page's plaintext and transport buffers before requesting more.
		scratch: virtual.Arena
		if virtual.arena_init_growing(&scratch) != nil do return false
		saved_allocator := context.temp_allocator
		defer {
			context.temp_allocator = saved_allocator
			virtual.arena_destroy(&scratch)
		}
		context.temp_allocator = virtual.arena_allocator(&scratch)
		response, err := send({method=.GET, url=url, path=path[:], headers=headers[:], query={{"after",fmt.tprintf("%d",after)}}}, context.temp_allocator)
		defer httpc.response_destroy(&response)
		page: struct {data: struct {owner: string, rows: []contracts.Task_Prose_Row, next: i64}}
		if err != .None || response.status != 200 || json.unmarshal_string(httpc.text(response), &page, .JSON, context.temp_allocator) != nil {
			fmt.eprintln("could not read task prose page")
			return false
		}
		if page.data.owner != vault.keyring_user_id(kr) {
			fmt.eprintln("the unlocked vault does not match the bridge credential owner")
			return false
		}
		if len(page.data.rows) == 0 do return true
		if page.data.next <= after do return false
		for row in page.data.rows {
			counts.scanned += 1
			obj, parsed := taskseal.object(row.fields)
			if !parsed do return false
			n, sealed := taskseal.transform(&obj, kind, kr)
			if !sealed {
				fmt.eprintln("unsupported legacy task prose field shape")
				return false
			}
			if n == 0 do continue
			counts.eligible += 1
			if !apply do continue
			fields, encoded := json.marshal(obj, allocator=context.temp_allocator)
			if encoded != nil do return false
			patch := contracts.Task_Prose_Patch{row.row,row.version,string(fields)}
			reply, write_err := send({method=.POST, url=url, path=path[:], headers=headers[:], body=httpc.json_body(patch)}, context.temp_allocator)
			defer httpc.response_destroy(&reply)
			result: struct {data: struct {changed: bool}}
			if write_err != .None || reply.status != 200 || json.unmarshal_string(httpc.text(reply), &result, .JSON, context.temp_allocator) != nil {
				fmt.eprintln("could not write re-sealed task prose")
				return false
			}
			if result.data.changed { counts.changed += 1 } else { counts.conflicts += 1 }
		}
		after = page.data.next
	}
}
