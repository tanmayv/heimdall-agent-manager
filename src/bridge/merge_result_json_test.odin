package main

import "core:encoding/json"
import "core:testing"
import jsonx "odin_test:lib/jsonx"

@(test)
test_merge_result_json_reports_a_gone_worktree :: proc(t: ^testing.T) {
	gone := bridge_taskv2_merge_result_json("cmd_1", Bridge_Taskv2_Merge_Result{detail = "commit gone", worktree_gone = true})
	defer delete(gone)
	_, perr := json.parse_string(gone, allocator = context.temp_allocator)
	testing.expect_value(t, perr, json.Error.None)
	testing.expect(t, jsonx.extract_bool(gone, "worktree_gone", false, true))
	testing.expect_value(t, jsonx.extract_string(gone, "detail", "", true, context.temp_allocator), "commit gone")
	plain := bridge_taskv2_merge_result_json("cmd_2", Bridge_Taskv2_Merge_Result{ok = true, mode = "merge", landed_via = "patch"})
	defer delete(plain)
	_, perr = json.parse_string(plain, allocator = context.temp_allocator)
	testing.expect_value(t, perr, json.Error.None)
	testing.expect(t, !jsonx.extract_bool(plain, "worktree_gone", false, true))
	testing.expect_value(t, jsonx.extract_string(plain, "landed_via", "", true, context.temp_allocator), "patch")
}
