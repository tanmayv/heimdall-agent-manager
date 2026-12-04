package main

import "core:os"
import "core:testing"
import contracts "odin_test:contracts"

@(test)
test_embedding_model_cache_rejects_corruption :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "ham-embedding-", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(dir)
	path := bridge_app_join(dir, "/model.gguf")
	spec := contracts.Bridge_Embedding_Model{
		bytes = 3, sha256 = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
	}
	testing.expect(t, !bridge_embedding_verify(path, spec), "no cache entry falls back")
	testing.expect(t, os.write_entire_file(path, []byte{97, 98, 99}) == nil)
	testing.expect(t, bridge_embedding_verify(path, spec), "accept an exact match")
	testing.expect(t, os.write_entire_file(path, []byte{97, 98, 100}) == nil)
	testing.expect(t, !bridge_embedding_verify(path, spec), "reject a byte change at the same size")
	testing.expect(t, os.write_entire_file(path, []byte{97, 98}) == nil)
	testing.expect(t, !bridge_embedding_verify(path, spec), "reject a partial transfer")
	testing.expect(t, os.write_entire_file(path, []byte{97, 98, 99, 0}) == nil)
	testing.expect(t, !bridge_embedding_verify(path, spec), "reject an appended payload")
}

@(test)
test_embedding_disabled_or_missing_backend_is_lexical :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "ham-embedding-fallback-", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(dir)
	cfg := bridge_embedding_config(dir)
	testing.expect_value(t, bridge_embedding_status(dir, cfg), "disabled")
	selected, spec, ok := contracts.bridge_embedding_selection({tier = "small"})
	testing.expect(t, ok)
	testing.expect_value(t, bridge_embedding_status(dir, selected), "unsupported")
	rt: Bridge_Embedding_Runtime
	testing.expect_value(t, bridge_embedding_prepare(&rt, dir, spec), "")
	testing.expect(t, !os.exists(bridge_app_join(dir, "/", spec.sha256, ".gguf")))
}

@(test)
test_embedding_rejects_embedded_or_malformed_vault_armor :: proc(t: ^testing.T) {
	for text in ([]string{"vault:v1:test", "ordinary text with a vault:v2:invalid suffix", ""}) {
		buf := [4]f32{1, 2, 3, 4}
		digest, ok := bridge_embed_plaintext(text, buf[:])
		testing.expect(t, !ok && digest == "" && buf == [4]f32{}, "no stale result escapes fallback")
	}
}

@(test)
test_embedding_worker_input_and_output_use_pipes :: proc(t: ^testing.T) {
	when ODIN_OS == .Linux {
		dir, err := os.mkdir_temp("", "ham-embedding-pipe-", context.temp_allocator)
		if !testing.expect(t, err == nil) do return
		defer os.remove_all(dir)
		path := bridge_app_join(dir, "/worker")
		// Permit only the public arguments. Print one native float32 (1.0) in
		// each supported byte order to make sure all bytes cross the pipe.
		worker := `#!/bin/sh
[ "$#" = 2 ] && [ "$1" = public.gguf ] && [ "$2" = 2 ] || exit 1
IFS= read -r text
[ "$text" = "synthetic prompt" ] || exit 1
printf '\000\000\200\077\077\200\000\000'
`
		testing.expect(t, os.write_entire_file(path, worker, {.Read_User, .Write_User, .Execute_User}) == nil)
		buf: [2]f32
		ok, _ := bridge_embedding_run(path, "public.gguf", "synthetic prompt\n", buf[:])
		testing.expect(t, ok && (buf[0] == 1 || buf[1] == 1))
	}
}
