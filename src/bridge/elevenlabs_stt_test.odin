package main

import "base:runtime"
import "core:encoding/base64"
import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import c "odin_test:contracts"
import fake "odin_test:lib/speech/testengine"
import vault "odin_test:lib/vault"

@(test)
test_scribe_batch_paths_use_sealed_credentials_and_return_transcripts :: proc(t: ^testing.T) {
	sync.mutex_guard(&bridge_test_config_mutex)
	sync.mutex_guard(&keystore_test_mutex)
	// Live worker and attachment free data allocated on each other's threads.
	context.allocator = runtime.heap_allocator()
	parent, parent_err := os.temp_directory(context.temp_allocator)
	if !testing.expect(t, parent_err == nil) do return
	dir, dir_err := os.make_directory_temp(parent, "ham-scribe-*", context.temp_allocator)
	if !testing.expect(t, dir_err == nil) do return
	defer os.remove_all(dir)
	prev_dir := bridge_config.data_dir
	bridge_config.data_dir = dir
	defer bridge_config.data_dir = prev_dir
	bridge_id, _ := keystore_test_bridge_ids()
	previous_id := keystore_test_set_daemon_id(bridge_id)
	defer bridge_config.daemon_id = previous_id
	env := test_env_set("HEIMDALL_VAULT_KEYRING", test_keyring_env_value(TEST_VAULT_KEY_HEX))
	defer test_env_restore(&env)

	kr := test_keyring_from_hex(TEST_VAULT_KEY_HEX)
	defer vault.keyring_wipe(&kr)
	secret := c.Voice_Secret_Op{provider_id = "vp_scribe", version = "v1", bridge_id = bridge_id,
		boot_id = "fixture_boot", ts = 1796225100000, nonce = "scribe-batch-fixture-nonce-01",
		body = {api_key = "fixture-scribe-key"}}
	plain, json_err := json.marshal(secret, allocator = context.temp_allocator)
	if !testing.expect(t, json_err == nil) do return
	sealed_key, sealed_ok := vault.seal_command_string(string(plain), &kr, context.temp_allocator)
	if !testing.expect(t, sealed_ok) do return
	put_error := voice_secret_put(bridge_voice_secret_dir(),
		{provider_id = secret.provider_id, version = secret.version, sealed = sealed_key}, &kr, bridge_id, secret.boot_id, secret.ts)
	if !testing.expect_value(t, put_error, "") do return

	Path :: enum { Live_Final, Live_Preview, Test_STT, Telegram, Telegram_Error }
	for path in Path {
		engine: fake.Engine
		ok := path != .Telegram_Error
		body := `{"text":"नमस्ते","language_code":"hi"}` if ok else `{"detail":"provider-secret-detail"}`
		if !testing.expect(t, fake.start(&engine, body, status = 200 if ok else 401)) do return
		defer fake.destroy(&engine)
		cmd := c.Voice_Test_Command{op = "stt", provider_id = secret.provider_id, secret_version = secret.version,
			config = {kind = "stt", protocol = c.VOICE_STT_ELEVENLABS, model = "scribe_v2",
				base_path = "/v1", auth_style = "header", auth_name = "xi-api-key", connect_timeout_ms = 1000, request_timeout_ms = 3000,
				location = {kind = "bridge", bridge_id = bridge_id, scheme = "http", host = "127.0.0.1", port = engine.port}}}
		clip := fake.wav(2)
		hint := ""
		switch path {
		case .Live_Final, .Live_Preview:
			entry := Bridge_Voice_Attachment{id = "scribe_call", codec = "pcm16"}
			entry.stt_command = cmd
			defer {
				bridge_voice_file_destroy(&entry.snapshot_stt)
				bridge_voice_file_destroy(&entry.file_stt)
				delete(entry.language.locked)
				delete(entry.utterance)
				delete(entry.pcm_or_ogg)
				clear_voice_outbound(&entry)
				delete(entry.outbound)
			}
			hint = "hi"
			entry.language.pinned = "HI-IN"
			bridge_voice_stt_start(&entry, "scribe_utterance")
			resize(&entry.pcm_or_ogg, BRIDGE_VOICE_SNAPSHOT_STEP)
			voice_test_pcm(entry.pcm_or_ogg[:], 700)
			clip = bridge_voice_wav(entry.pcm_or_ogg[:])
			if path == .Live_Preview {
				bridge_voice_snapshot_poll(&entry)
				if !testing.expect(t, entry.snapshot_stt != nil) do return
				thread.join(entry.snapshot_stt.worker)
				testing.expect_value(t, entry.snapshot_stt.err, "")
				bridge_voice_snapshot_poll(&entry)
			} else {
				bridge_voice_stt_finish(&entry)
				if !testing.expect(t, entry.file_stt != nil) do return
				thread.join(entry.file_stt.worker)
				testing.expect_value(t, entry.file_stt.err, "")
				bridge_voice_stt_poll(&entry)
			}
			expected := "transcript.partial" if path == .Live_Preview else "transcript.final"
			emitted := false
			for queued in entry.outbound {
				frame: c.Voice_Live_Frame
				if !testing.expect(t, json.unmarshal_string(queued.wire, &frame, allocator = context.temp_allocator) == nil) do continue
				if control, has := frame.control.?; has && control.type == expected {
					emitted = control.text == "नमस्ते" && control.utterance_id == "scribe_utterance"
				}
			}
			testing.expectf(t, emitted, "%v should emit %s with the Scribe transcript, got %v", path, expected, entry.outbound)
		case .Test_STT:
			cmd.config.language = "hi"
			hint = "hi"
			cmd.audio_b64, _ = base64.encode(clip, allocator = context.temp_allocator)
			res := bridge_voice_run_provider_test(cmd, 0)
			testing.expect(t, res.ok && res.text == "नमस्ते" && res.language == "hi")
		case .Telegram, .Telegram_Error:
			artifact, artifact_ok := vault.seal(clip, &kr, context.temp_allocator)
			if !testing.expect(t, artifact_ok) do return
			note := c.Speech_Transcribe_Command{owner_user_id = TEST_VAULT_USER_ID, channel = "telegram",
				provider_id = cmd.provider_id, secret_version = cmd.secret_version, config = cmd.config,
				artifact_id = "art_fixture", artifact_sealed = artifact, language_hint = "auto"}
			note.config.language = "en"
			res := bridge_speech_transcribe(note, &kr, 0)
			if ok {
				text, opened := vault.open(res.transcript_sealed, &kr, context.temp_allocator)
				raw, meta_opened := vault.open(res.metadata_sealed, &kr, context.temp_allocator)
				meta: c.Voice_Note_Metadata
				testing.expect(t, res.ok && opened == .Ok && text == "नमस्ते")
				testing.expect(t, meta_opened == .Ok && json.unmarshal_string(raw, &meta, allocator = context.temp_allocator) == nil &&
					meta.language == "hi" && meta.channel == "telegram")
			} else {
				testing.expect(t, !res.ok && res.error == "transcription_failed" && res.transcript_sealed == "")
			}
		}
		fake.stop(&engine)
		testing.expect(t, strings.has_prefix(engine.request, "POST /v1/speech-to-text HTTP/1.1\r\n"))
		testing.expect(t, strings.contains(engine.request, "\r\nxi-api-key: fixture-scribe-key\r\n"))
		testing.expect(t, strings.contains(engine.request, "name=\"model_id\"\r\n\r\nscribe_v2\r\n"))
		testing.expect(t, strings.contains(engine.request, "Content-Type: multipart/form-data;") &&
			strings.contains(engine.request, "name=\"file\"; filename=\"clip.wav\"") && strings.contains(engine.request, string(clip)))
		testing.expect(t, !strings.contains(engine.request, `name="response_format"`))
		if hint == "" {
			testing.expect(t, !strings.contains(engine.request, `name="language_code"`))
		} else {
			testing.expect(t, strings.contains(engine.request, "name=\"language_code\"\r\n\r\nhi\r\n"))
		}
	}
}
