package http

import "core:strings"
import "core:testing"
import bridge_service "odin_test:hub/service/bridge"

// The bridge-scoped GET /bridges/{id}/fs/file relay sends the bridge's existing
// fs_read_file command WITHOUT a project root (so the bridge sandboxes the path to
// its fs_root) and forwards the byte-range page only when one was asked for.
@(test)
test_bridge_fs_command_json_read_file_page :: proc(t: ^testing.T) {
	plain := bridge_fs_command_json("fs_read_file", "cmd_1", "/home/u/repo/AGENTS.md")
	defer delete(plain)
	testing.expect_value(t, plain, `{"type":"fs_read_file","command_id":"cmd_1","path":"/home/u/repo/AGENTS.md"}`)
	testing.expect(t, !strings.contains(plain, `"root"`), "no project root: the bridge sandboxes to fs_root")

	paged := bridge_fs_command_json("fs_read_file", "cmd_2", "a \"b\".md", 8192, 4096)
	defer delete(paged)
	testing.expect_value(t, paged, `{"type":"fs_read_file","command_id":"cmd_2","path":"a \"b\".md","offset":8192,"limit":4096}`)

	// list/stat/mkdir keep their exact previous body.
	list := bridge_fs_command_json("fs_list_dir", "cmd_3", "")
	defer delete(list)
	testing.expect_value(t, list, `{"type":"fs_list_dir","command_id":"cmd_3","path":""}`)
}

// fs mutations relay the user's device seal verbatim; the bridge reads the paths
// from it (src/bridge/sealed_op.odin).
@(test)
test_fs_mutation_command_json_relays_sealed_op :: proc(t: ^testing.T) {
	// request_sealed_op allocates like every request-scoped read: temp here.
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	mkdir := bridge_fs_command_json("fs_make_dir", "cmd_4", "new", sealed_op = "vault:v2:seal")
	defer delete(mkdir)
	testing.expect_value(t, mkdir, `{"type":"fs_make_dir","command_id":"cmd_4","path":"new","sealed_op":"vault:v2:seal"}`)

	del := project_fs_command_json(Project_Fs_Command{command_type = "fs_delete", path = "a.txt", recursive = true, send_recursive = true, sealed_op = "vault:v2:del"}, "cmd_5", "/home/u/p")
	defer delete(del)
	testing.expect_value(t, del, `{"type":"fs_delete","command_id":"cmd_5","root":"/home/u/p","path":"a.txt","recursive":true,"sealed_op":"vault:v2:del"}`)

	req := Request{method = "DELETE", query = "path=a.txt&sealed_op=vault%3Av2%3Aq"}
	testing.expect_value(t, request_sealed_op(req), "vault:v2:q")
	req = Request{method = "POST", body = `{"path":"a","sealed_op":"vault:v2:b","nested":{"sealed_op":"x"}}`}
	testing.expect_value(t, request_sealed_op(req), "vault:v2:b")
}

@(test)
test_lsp_start_command_json_relays_sealed_op :: proc(t: ^testing.T) {
	body := bridge_service.lsp_start_command_json("cmd_1", "lsp_1", "go", "gopls", "", "/w", "usr_1", sealed_op = "vault:v2:lsp")
	defer delete(body)
	testing.expect(t, strings.has_suffix(body, `,"sealed_op":"vault:v2:lsp"}`), body)
}
