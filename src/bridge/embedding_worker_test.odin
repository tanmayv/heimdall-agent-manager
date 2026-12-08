#+build linux
package main

import "core:os"
import "core:sync"
import "core:testing"
import contracts "odin_test:contracts"

@(private="file")
FULL_VERSION :: "ham-embedding protocol=1 modes=single,--batch-v1,--serve-v1\n"

@(private="file")
put_worker :: proc(t: ^testing.T, dir, script: string) -> string {
	path := bridge_app_join(dir, "/", BRIDGE_EMBEDDING_WORKER_NAME)
	staged := bridge_app_join(dir, "/.staged-worker")
	// Replace by rename, as a bridge update does, so the file identity changes.
	testing.expect(t, os.write_entire_file_from_string(staged, script) == nil)
	testing.expect(t, os.chmod(staged, {.Read_User, .Write_User, .Execute_User}) == nil)
	testing.expect(t, os.rename(staged, path) == nil)
	return path
}

@(private="file")
temp_dir :: proc(t: ^testing.T, prefix: string) -> string {
	dir, err := os.mkdir_temp("", prefix, context.temp_allocator)
	testing.expect(t, err == nil)
	return dir
}

@(test)
embedding_version_handshake_parses_protocol_and_modes :: proc(t: ^testing.T) {
	protocol, modes, ok := bridge_embedding_parse_version(FULL_VERSION)
	testing.expect(t, ok && protocol == 1 && modes == {.Single, .Batch, .Serve})
	protocol, modes, ok = bridge_embedding_parse_version("ham-embedding protocol=1 modes=single,--future-v9 extra=1")
	testing.expect(t, ok && protocol == 1 && modes == {.Single}, "unknown modes and keys are ignored")
	_, _, ok = bridge_embedding_parse_version("ham-embedding modes=single")
	testing.expect(t, !ok, "protocol is required")
	_, _, ok = bridge_embedding_parse_version("other-tool protocol=1 modes=single")
	testing.expect(t, !ok, "another program is not a worker")
	_, _, ok = bridge_embedding_parse_version("ham-embedding protocol=x1 modes=single")
	testing.expect(t, !ok)
	_, _, ok = bridge_embedding_parse_version("")
	testing.expect(t, !ok)
}

@(private="file")
handshake_probes: int

@(private="file")
handshake_status: Bridge_Embedding_Version_Status

@(private="file")
handshake_reply: string

@(private="file")
counting_probe :: proc(path: string) -> (string, Bridge_Embedding_Version_Status) {
	sync.atomic_add(&handshake_probes, 1)
	return handshake_reply, handshake_status
}

@(test)
embedding_version_handshake_runs_once_per_binary :: proc(t: ^testing.T) {
	dir := temp_dir(t, "ham-embed-handshake-")
	defer os.remove_all(dir)
	path := put_worker(t, dir, "#!/bin/sh\nexit 0\n")
	cache: Bridge_Embedding_Worker_Cache
	defer bridge_embedding_worker_cache_destroy(&cache)
	handshake_reply, handshake_status = FULL_VERSION, .Answered

	info, known := bridge_embedding_worker_info(path, true, &cache, counting_probe)
	testing.expect(t, known && info.ok && info.modes == {.Single, .Batch, .Serve})
	_, known = bridge_embedding_worker_info(path, true, &cache, counting_probe)
	testing.expect(t, known)
	testing.expect_value(t, handshake_probes, 1)

	// An update replaces the binary: probe again, and a hint (probe=false)
	// must not treat the new file as known.
	put_worker(t, dir, "#!/bin/sh\nexit 0\n")
	_, known = bridge_embedding_worker_info(path, false, &cache, counting_probe)
	testing.expect(t, !known)
	testing.expect_value(t, handshake_probes, 1)
	handshake_reply = "ham-embedding protocol=1 modes=single\n"
	info, known = bridge_embedding_worker_info(path, true, &cache, counting_probe)
	testing.expect(t, known && info.ok && info.modes == {.Single})
	testing.expect_value(t, handshake_probes, 2)

	// A protocol this bridge does not speak is cached as unusable.
	put_worker(t, dir, "#!/bin/sh\nexit 0\n")
	handshake_reply = "ham-embedding protocol=2 modes=single,--batch-v1\n"
	info, known = bridge_embedding_worker_info(path, true, &cache, counting_probe)
	testing.expect(t, known && !info.ok)

	// A spawn that could not start says nothing about the binary: not cached.
	put_worker(t, dir, "#!/bin/sh\nexit 0\n")
	handshake_status = .Unavailable
	_, known = bridge_embedding_worker_info(path, true, &cache, counting_probe)
	testing.expect(t, !known)
	handshake_status, handshake_reply = .Answered, FULL_VERSION
	info, known = bridge_embedding_worker_info(path, true, &cache, counting_probe)
	testing.expect(t, known && info.ok)
	testing.expect_value(t, handshake_probes, 5)

	_, known = bridge_embedding_worker_info(bridge_app_join(dir, "/missing"), true, &cache, counting_probe)
	testing.expect(t, !known, "a missing file is never probed")
	testing.expect_value(t, handshake_probes, 5)
}

@(test)
embedding_worker_resolution_prefers_bundle_then_profile :: proc(t: ^testing.T) {
	bundle := temp_dir(t, "ham-embed-bundle-")
	defer os.remove_all(bundle)
	profile := temp_dir(t, "ham-embed-profile-")
	defer os.remove_all(profile)
	cache: Bridge_Embedding_Worker_Cache
	defer bridge_embedding_worker_cache_destroy(&cache)
	full := "#!/bin/sh\n" + FAKE_EMBEDDING_VERSION + "exit 1\n"

	choice := bridge_embedding_choose_worker(profile, bundle, workers = &cache)
	testing.expect(t, choice.path == "" && choice.source == .None)
	testing.expect_value(t, choice.reason, BRIDGE_EMBEDDING_NO_WORKER)

	profile_worker := put_worker(t, profile, full)
	choice = bridge_embedding_choose_worker(profile, bundle, workers = &cache)
	testing.expect(t, choice.source == .Profile && choice.path == profile_worker, "profile-built worker still works")

	bundle_worker := put_worker(t, bundle, full)
	choice = bridge_embedding_choose_worker(profile, bundle, workers = &cache)
	testing.expect(t, choice.source == .Bundle && choice.path == bundle_worker, "the bundled worker comes first")
	testing.expect_value(t, choice.info.version, "ham-embedding protocol=1 modes=single,--batch-v1,--serve-v1")

	// A bundled binary without the handshake, or without a required mode,
	// is skipped for the profile worker.
	put_worker(t, bundle, "#!/bin/sh\nexit 1\n")
	choice = bridge_embedding_choose_worker(profile, bundle, workers = &cache)
	testing.expect(t, choice.source == .Profile && choice.path == profile_worker)
	put_worker(t, bundle, "#!/bin/sh\n[ \"$1\" = --version ] && echo 'ham-embedding protocol=1 modes=single'\n")
	choice = bridge_embedding_choose_worker(profile, bundle, workers = &cache)
	testing.expect(t, choice.source == .Profile)
	choice = bridge_embedding_choose_worker(profile, bundle, required = {.Single}, workers = &cache)
	testing.expect(t, choice.source == .Bundle, "modes are matched to what the caller needs")

	// Only old workers: unusable, with a reason the UI can show.
	put_worker(t, profile, "#!/bin/sh\nexit 1\n")
	choice = bridge_embedding_choose_worker(profile, bundle, workers = &cache)
	testing.expect(t, choice.path == "")
	testing.expect_value(t, choice.reason, BRIDGE_EMBEDDING_OLD_WORKER)

	// A bridge running from its profile directory sees one candidate.
	_, _, count := bridge_embedding_worker_candidates(profile, profile)
	testing.expect_value(t, count, 1)
}

@(test)
embedding_worker_modes_gate_each_spawn :: proc(t: ^testing.T) {
	dir := temp_dir(t, "ham-embed-modes-")
	defer os.remove_all(dir)
	// Reports single only: one-shot runs, never --serve-v1 or --batch-v1.
	path := put_worker(t, dir, "#!/bin/sh\n[ \"$1\" = --version ] && { echo 'ham-embedding protocol=1 modes=single'; exit 0; }\n[ \"$5\" = '' ] || { echo used-mode > \"${0%/*}/mode-used\"; exit 1; }\nprintf '\\000\\000\\200\\077'\n")
	w: Bridge_Embedding_Query_Worker
	defer bridge_embedding_query_stop(&w)
	out: [1]f32
	inferred, _ := bridge_embedding_query_infer(&w, path, "weights", "ab", out[:], FAKE_MODEL)
	testing.expect(t, !inferred && !w.live, "no warm worker without --serve-v1")
	batch: Recall_Embedding_Batch
	testing.expect(t, recall_batch_push(&batch, 1, 1, "ab"))
	_, embedded := bridge_embedding_run_batch(path, "weights", FAKE_MODEL, &batch)
	testing.expect(t, !embedded, "no --batch-v1 without the mode")
	testing.expect(t, !os.exists(bridge_app_join(dir, "/mode-used")), "an unsupported mode is never sent")
	inferred, _ = bridge_embedding_run(path, "weights", "ab", out[:], FAKE_MODEL)
	testing.expect(t, inferred && out[0] == 1, "single mode still runs")
}

@(test)
embedding_query_worker_restarts_when_the_binary_or_version_changes :: proc(t: ^testing.T) {
	dir, backend, ok := fake_worker(t, FAKE_SERVE)
	if !ok do return
	defer os.remove_all(dir)
	w: Bridge_Embedding_Query_Worker
	defer bridge_embedding_query_stop(&w)
	gate: Bridge_Embedding_Vault_Gate
	out: [1]f32
	inferred, _ := bridge_embedding_query_infer(&w, backend, "weights", "ab", out[:], FAKE_MODEL)
	if !testing.expect(t, inferred && w.live) do return
	testing.expect(t, !bridge_embedding_query_binary_changed(&w))
	first := w.process.pid

	// A bridge update renames a new binary into place: the reaper stops the
	// old worker without waiting for a query.
	put_worker(t, dir, FAKE_SERVE)
	testing.expect(t, bridge_embedding_query_binary_changed(&w))
	bridge_embedding_query_reap(w.last_used, &w, &gate)
	testing.expect(t, !w.live, "the reaper stops a worker whose binary was replaced")
	inferred, _ = bridge_embedding_query_infer(&w, backend, "weights", "ab", out[:], FAKE_MODEL)
	testing.expect(t, inferred && w.live && w.process.pid != first, "the next query starts the new binary")
	second := w.process.pid

	// A replacement reporting a new version also replaces the worker on the
	// next query, even before the reaper runs.
	put_worker(t, dir, "#!/bin/sh\n[ \"$1\" = --version ] && { echo 'ham-embedding protocol=1 modes=single,--batch-v1,--serve-v1 build=2'; exit 0; }\nhead -c 4 >/dev/null; printf '\\001\\000\\000\\200\\077'\ncat >/dev/null\n")
	inferred, _ = bridge_embedding_query_infer(&w, backend, "weights", "ab", out[:], FAKE_MODEL)
	testing.expect(t, inferred && w.live && w.process.pid != second)
	testing.expect(t, w.backend == backend)

	// A hint never probes: an unanswered replacement stops the warm worker.
	put_worker(t, dir, FAKE_SERVE)
	inferred, _ = bridge_embedding_query_infer(&w, backend, "weights", "ab", out[:], FAKE_MODEL, warm_only = true)
	testing.expect(t, !inferred && !w.live)
}

@(test)
embedding_status_state_transitions :: proc(t: ^testing.T) {
	Case :: struct { facts: Bridge_Embedding_Status_Facts, want: string }
	cases := [?]Case{
		{{}, "off"},
		{{configured = true, unsupported = "no worker"}, "unsupported"},
		{{configured = true, unsupported = "no worker", downloading = true}, "unsupported"},
		{{configured = true}, "downloading"}, // queued for first use
		{{configured = true, downloading = true}, "downloading"},
		{{configured = true, downloading = true, last_error = BRIDGE_EMBEDDING_DOWNLOAD_FAILED}, "downloading"}, // retrying
		{{configured = true, last_error = BRIDGE_EMBEDDING_PIN_MISMATCH}, "error"},
		{{configured = true, weights_ready = true}, "building"},
		{{configured = true, weights_ready = true, last_error = BRIDGE_EMBEDDING_BATCH_FAILED}, "error"},
		{{configured = true, weights_ready = true, vectors_ready = true}, "ready"},
		{{configured = true, weights_ready = true, waiting = true}, "waiting"},
		{{configured = true, waiting = true}, "downloading"}, // the download never waits for idle
		{{configured = true, weights_ready = true, vectors_ready = true, waiting = true}, "ready"},
	}
	for c in cases do testing.expect_value(t, bridge_embedding_state(c.facts), c.want)

	// The download staging file reports bytes while a fetch runs.
	dir := temp_dir(t, "ham-embed-progress-")
	defer os.remove_all(dir)
	progress: Bridge_Embedding_Progress
	defer delete(progress.stage)
	stage := bridge_app_join(dir, "/model.gguf.download")
	bytes, downloading, last_error := bridge_embedding_download_progress(&progress)
	testing.expect(t, !downloading && bytes == 0 && last_error == "")
	bridge_embedding_download_begin(stage, &progress)
	testing.expect(t, os.write_entire_file_from_string(stage, "12345") == nil)
	bytes, downloading, _ = bridge_embedding_download_progress(&progress)
	testing.expect(t, downloading && bytes == 5)
	// REQ-SEM-5: httpc streams into "<stage>.part" until the body completes.
	testing.expect(t, os.write_entire_file_from_string(bridge_app_join(stage, ".part"), "1234567") == nil)
	bytes, _, _ = bridge_embedding_download_progress(&progress)
	testing.expect_value(t, bytes, i64(7))
	os.remove(bridge_app_join(stage, ".part"))
	bridge_embedding_note_error(BRIDGE_EMBEDDING_DOWNLOAD_FAILED, &progress)
	bridge_embedding_download_end(&progress)
	bytes, downloading, last_error = bridge_embedding_download_progress(&progress)
	testing.expect(t, !downloading && last_error == BRIDGE_EMBEDDING_DOWNLOAD_FAILED)
	bridge_embedding_clear_error(&progress)
	_, _, last_error = bridge_embedding_download_progress(&progress)
	testing.expect_value(t, last_error, "")
}

@(test)
embedding_status_reply_reports_off_and_unsupported_platforms :: proc(t: ^testing.T) {
	dir := temp_dir(t, "ham-embed-reply-")
	defer os.remove_all(dir)
	reply: contracts.Bridge_Embedding_Result
	bridge_embedding_fill_status(&reply, dir, {tier = "none"}, {})
	testing.expect(t, reply.state == "off" && reply.status == "disabled" && reply.last_error == "")

	cfg, model, _ := contracts.bridge_embedding_selection({tier = "small"})
	testing.expect_value(t, bridge_embedding_platform_unsupported(), "")
	reply = {}
	bridge_embedding_fill_status(&reply, dir, cfg, model)
	testing.expect(t, reply.state == "unsupported" && reply.worker == "")
	testing.expect_value(t, reply.last_error, BRIDGE_EMBEDDING_NO_WORKER)
	testing.expect_value(t, reply.download_total, model.bytes)

	keystore_android_test_force = true
	defer keystore_android_test_force = false
	reason := bridge_embedding_platform_unsupported()
	testing.expect(t, reason != "")
	testing.expect_value(t, bridge_embedding_backend_path(dir), "")
	reply = {}
	bridge_embedding_fill_status(&reply, dir, cfg, model)
	testing.expect(t, reply.state == "unsupported" && reply.last_error == reason)
}

// Explicit opt-in check against a real worker build and its public model
// directory: -define:HEIMDALL_EMBEDDING_WORKER_DIR=<dir with ham-embedding and
// <sha256>.gguf files>. The ordinary suite never runs a model.
EMBEDDING_WORKER_E2E_DIR :: #config(HEIMDALL_EMBEDDING_WORKER_DIR, "")
when EMBEDDING_WORKER_E2E_DIR != "" {
	@(test)
	embedding_real_worker_handshake_warm_query_and_batch :: proc(t: ^testing.T) {
		_, model, _ := contracts.bridge_embedding_selection({tier = "small"})
		bundle := temp_dir(t, "ham-embed-e2e-bundle-")
		defer os.remove_all(bundle)
		source, read_err := os.read_entire_file(bridge_app_join(EMBEDDING_WORKER_E2E_DIR, "/ham-embedding"), context.temp_allocator)
		if !testing.expect(t, read_err == nil) do return
		worker := bridge_app_join(bundle, "/ham-embedding")
		testing.expect(t, os.write_entire_file(worker, source, {.Read_User, .Write_User, .Execute_User}) == nil)
		// Bundle copy wins over the profile (the model directory) copy.
		choice := bridge_embedding_choose_worker(EMBEDDING_WORKER_E2E_DIR, bundle)
		testing.expect(t, choice.source == .Bundle && choice.info.modes == {.Single, .Batch, .Serve})
		weights := bridge_app_join(EMBEDDING_WORKER_E2E_DIR, "/", model.sha256, ".gguf")
		w: Bridge_Embedding_Query_Worker
		defer bridge_embedding_query_stop(&w)
		out := make([]f32, model.dims, context.temp_allocator)
		ok, _ := bridge_embedding_query_infer(&w, choice.path, weights, "semantic search on a bridge", out, model)
		testing.expect(t, ok && w.live && out[0] != 0, "warm query through the bundled worker")
		batch: Recall_Embedding_Batch
		testing.expect(t, recall_batch_push(&batch, 1, 1, "first document") && recall_batch_push(&batch, 2, 1, "second document"))
		result, embedded := bridge_embedding_run_batch(choice.path, weights, model, &batch)
		testing.expect(t, embedded && len(result) == 2 * (1 + model.dims * size_of(f32)) && result[0] == 1)
		// An update replaces the bundled binary: the reaper stops the worker.
		staged := bridge_app_join(bundle, "/staged")
		testing.expect(t, os.write_entire_file(staged, source, {.Read_User, .Write_User, .Execute_User}) == nil)
		testing.expect(t, os.rename(staged, worker) == nil)
		gate: Bridge_Embedding_Vault_Gate
		bridge_embedding_query_reap(w.last_used, &w, &gate)
		testing.expect(t, !w.live)
	}
}
