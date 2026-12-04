package main

import "core:strings"
import "core:testing"
import "core:mem"
import httpc "odin_test:lib/httpc"
import vault "odin_test:lib/vault"

@(test)
test_bridge_task_prose_dry_run_never_posts_values :: proc(t: ^testing.T) {
	key: [32]byte
	key[0] = 23
	kr, ok := vault.keyring_from_single_key("wire-owner", {1,2,3,4,5,6,7,8}, 1, key[:])
	defer vault.keyring_wipe(&kr)
	if !testing.expect(t, ok) do return
	cfg := Bridge_Config{daemon_url="http://127.0.0.1", bridge_token="fake-bridge-token"}
	counts: Bridge_Task_Prose_Counts
	success := bridge_reseal_task_prose_kind(cfg, &kr, "brief", .Brief, false, &counts, bridge_task_prose_dry_run_stub)
	testing.expect(t, success, "any POST is refused by the fake transport")
	testing.expect_value(t, counts.scanned, 1)
	testing.expect_value(t, counts.eligible, 1)
	testing.expect_value(t, counts.changed, 0)
	testing.expect_value(t, counts.conflicts, 0)
}

bridge_task_prose_dry_run_stub :: proc(req: httpc.Request, allocator: mem.Allocator) -> (httpc.Response, httpc.Error) {
	if req.method != .GET do return {status=403}, .None
	body := `{"data":{"owner":"wire-owner","next":0,"rows":[]}}`
	if req.query[0].value == "0" {
		body = `{"data":{"owner":"wire-owner","next":1,"rows":[{"row":1,"version":"original","fields":"{\"goal\":\"legacy goal\"}"}]}}`
	}
	return {status=200, body=transmute([]byte)strings.clone(body, allocator), _allocator=allocator}, .None
}
