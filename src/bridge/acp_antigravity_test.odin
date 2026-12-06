package main

import contracts "odin_test:contracts"

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// The configOptions agy acp advertises (shape from third-party wire probes of
// agy 1.5.x; see ACP_ANTIGRAVITY_DESCRIPTOR): base model ids, a separate
// thinking level and the agent's own modes.
AGY_TEST_CONFIG :: `{"configOptions":[` +
    `{"id":"model","category":"model","type":"select","currentValue":"gemini-4-neon","options":[{"value":"gemini-4-neon","name":"Gemini 4 Neon"},{"value":"gpt-oss-120b-medium","name":"GPT-OSS 120B (Medium)"}]},` +
    `{"id":"thinking_level","category":"thought_level","type":"select","currentValue":"high","options":[{"value":"low"},{"value":"medium"},{"value":"high"},{"value":"xhigh"}]},` +
    `{"id":"mode","category":"mode","type":"select","currentValue":"default","options":[{"value":"default"},{"value":"accept-edits"},{"value":"auto"},{"value":"plan"}]}]}`

@(test)
acp_antigravity_detects_bare_version_and_launches_agy_acp :: proc(t: ^testing.T) {
    d := contracts.ACP_ANTIGRAVITY_DESCRIPTOR
    provider := bridge_provider_descriptor("antigravity")
    // Real `agy --version` output (agy 1.2.16 on a test bridge).
    version, parsed := contracts.provider_parse_cli_version(provider, "1.2.16\n")
    testing.expect(t, parsed && version == "1.2.16")
    testing.expect(t, !contracts.acp_descriptor_cli_version_accepted(d, version))
    testing.expect(t, contracts.acp_descriptor_cli_version_accepted(d, "1.5.0"))
    testing.expect(t, contracts.acp_descriptor_cli_version_accepted(d, "1.5.16"))
    for output in ([]string{"agy 1.5.0", "warning\n1.5.0", "1.5.0-beta", "v1.5.0"}) {
        _, accepted := contracts.provider_parse_cli_version(provider, output)
        testing.expectf(t, !accepted, "accepted %q", output)
    }
    for binary in ([]string{"/home/u/.local/bin/agy", "C:\\Users\\u\\AppData\\Local\\agy\\bin\\agy.exe"}) {
        argv, built := acp_provider_launch_argv(d, "/unused", binary)
        testing.expect(t, built && len(argv) == 2 && argv[0] == binary && argv[1] == "acp")
    }
    // Inventory stays the CLI-wide `agy models` list shared with PTY.
    _, acp := bridge_models_acp_descriptor("antigravity")
    testing.expect(t, !acp)
    testing.expect_value(t, bridge_models_source("antigravity"), "agy_models")
    testing.expect_value(t, len(acp_descriptor_child_env(nil, d, "/opt/agy")), 0)
}

// Profile fields reach the ACP child env the same way they reach PTY.
@(test)
acp_antigravity_profile_credentials_reach_the_acp_child_env :: proc(t: ^testing.T) {
    pp := Provider_Profile{profile_id = "agy_key", provider = "antigravity",
        config = {api_key = "k", gcp_project = "proj", gcp_location = "loc", auth_method = "gemini-api-key"}}
    env := acp_descriptor_child_env(profile_apply_env_plan(nil, profile_env_plan(&pp)), contracts.ACP_ANTIGRAVITY_DESCRIPTOR, "/opt/agy")
    for want in ([]string{"GEMINI_API_KEY=k", "GOOGLE_CLOUD_PROJECT=proj", "GOOGLE_CLOUD_LOCATION=loc"}) {
        found := false
        for entry in env do if entry == want do found = true
        testing.expectf(t, found, "missing %s", want)
    }
}

@(test)
acp_antigravity_model_level_selection :: proc(t: ^testing.T) {
    d := contracts.ACP_ANTIGRAVITY_DESCRIPTOR
    for value in ([]string{"gemini-4-neon", "gemini-4-neon-xhigh", "gpt-oss-120b-medium"}) {
        id, ok := acp_config_model_selection(AGY_TEST_CONFIG, d, value); defer delete(id)
        testing.expectf(t, ok && id == "model", "%s not selectable", value)
    }
    for value in ([]string{"gemini-9-ultra-high", "-high", "gemini-4-neon-", "neon"}) {
        id, ok := acp_config_model_selection(AGY_TEST_CONFIG, d, value); delete(id)
        testing.expectf(t, !ok, "%s selectable", value)
    }
    // Once set, both halves must be current.
    id, ok := acp_config_model_selection(AGY_TEST_CONFIG, d, "gemini-4-neon-high", selected = true); delete(id)
    testing.expect(t, ok)
    id, ok = acp_config_model_selection(AGY_TEST_CONFIG, d, "gemini-4-neon-low", selected = true); delete(id)
    testing.expect(t, !ok)
    // Without the opt-in a suffixed id is just an unknown model.
    plain := d; plain.model_level_category = ""
    id, ok = acp_config_model_selection(AGY_TEST_CONFIG, plain, "gemini-4-neon-high"); delete(id)
    testing.expect(t, !ok)
}

@(test)
acp_antigravity_env_auth_method_requires_listing_and_advertisement :: proc(t: ^testing.T) {
    d := contracts.ACP_ANTIGRAVITY_DESCRIPTOR
    root, err := json.parse_string(`{"authMethods":[{"id":"oauth-personal"},{"id":"gemini-api-key"}]}`, allocator = context.temp_allocator)
    testing.expect(t, err == nil)
    init := root.(json.Object)
    testing.expect_value(t, acp_env_auth_method(d, "gemini-api-key", init), "gemini-api-key")
    // Browser OAuth is never requested: cached agy credentials apply.
    testing.expect_value(t, acp_env_auth_method(d, "oauth-personal", init), "")
    testing.expect_value(t, acp_env_auth_method(d, "agent-platform", init), "") // not advertised
    testing.expect_value(t, acp_env_auth_method(d, "", init), "")
    testing.expect_value(t, acp_env_auth_method(contracts.ACP_OPENCODE_DESCRIPTOR, "gemini-api-key", init), "")
}

// initialize -> authenticate (profile gemini-api-key) -> session/new ->
// set_config_option with the suffixed catalog id -> ready with the bootstrap
// embedded. An OAuth profile skips authenticate; an agent that reports a
// different level fails closed.
@(test)
acp_antigravity_runtime_authenticates_and_selects_suffixed_model :: proc(t: ^testing.T) {
    st := p1c_test_setup(t); defer p1c_test_teardown(st)
    previous_records := bridge_local_token_records
    bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record, allocator = runtime.heap_allocator())
    defer { delete(bridge_local_token_records); bridge_local_token_records = previous_records }
    Case :: struct { auth, reported_level: string }
    for c, i in ([]Case{{"gemini-api-key", "high"}, {"oauth-personal", "high"}, {"", "low"}}) {
        pp := Provider_Profile{provider = "antigravity", profile_id = "antigravity", enabled = true, updated_at = 42, config = {auth_method = c.auth}}
        testing.expect(t, profile_store_write_locked({pp}))
        cwd := profile_join(st.dir, fmt.tprintf("agy-run-%d", i))
        bridge_make_directory_all(cwd)
        _ = os.write_entire_file(profile_join(cwd, "AGENTS.md"), "unique agy bootstrap marker")
        instance := fmt.tprintf("inst_agy_acp_%d", i)
        f: T4_Runtime_Test; t4_runtime_open(&f, instance, cwd, "antigravity")
        acp_runtime_replace(&f.r.model, "gemini-4-neon-high")
        acp_runtime_replace(&f.r.binding.bootstrap_filename, "AGENTS.md")
        testing.expect(t, t4_runtime_call(&f, "begin"))
        t4_runtime_reply(t, &f, 0, `{"protocolVersion":1,"agentInfo":{"name":"Antigravity ACP Server","version":"1.5.12"},"agentCapabilities":{"loadSession":true,"promptCapabilities":{"image":true,"embeddedContext":true}},"authMethods":[{"id":"oauth-personal"},{"id":"oauth-business"},{"id":"gemini-api-key"},{"id":"agent-platform"}]}`, 1)
        next := 1
        if c.auth == "gemini-api-key" {
            if acp_test_wait(t, &f.f, .Writes, 2) {
                sync.mutex_lock(&f.f.mu)
                testing.expect(t, strings.contains(f.f.writes[1].bytes, `"method":"authenticate"`) && strings.contains(f.f.writes[1].bytes, `"methodId":"gemini-api-key"`))
                sync.mutex_unlock(&f.f.mu)
            }
            t4_runtime_reply(t, &f, 1, `{}`, 2)
            next = 2
        }
        if acp_test_wait(t, &f.f, .Writes, next+1) {
            sync.mutex_lock(&f.f.mu)
            testing.expect(t, strings.contains(f.f.writes[next].bytes, `"session/new"`))
            for write in f.f.writes do testing.expect(t, c.auth == "gemini-api-key" || !strings.contains(write.bytes, "authenticate"))
            sync.mutex_unlock(&f.f.mu)
        }
        t4_runtime_reply(t, &f, next, strings.concatenate({`{"sessionId":"agy-session",`, AGY_TEST_CONFIG[1:]}, context.temp_allocator), u64(next+1))
        if acp_test_wait(t, &f.f, .Writes, next+2) {
            sync.mutex_lock(&f.f.mu)
            set := f.f.writes[next+1].bytes
            testing.expect(t, strings.contains(set, `"session/set_config_option"`) && strings.contains(set, `"configId":"model"`) && strings.contains(set, `"value":"gemini-4-neon-high"`))
            sync.mutex_unlock(&f.f.mu)
        }
        reported, _ := strings.replace(AGY_TEST_CONFIG, `"currentValue":"high"`, strings.concatenate({`"currentValue":"`, c.reported_level, `"`}, context.temp_allocator), 1, context.temp_allocator)
        t4_runtime_reply(t, &f, next+1, reported, u64(next+2))
        if c.reported_level == "high" {
            if acp_test_wait(t, &f.f, .Writes, next+3) {
                sync.mutex_lock(&f.f.mu)
                prompt := f.f.writes[next+2].bytes
                testing.expect(t, strings.contains(prompt, `"session/prompt"`) && strings.contains(prompt, `"type":"resource"`) && strings.contains(prompt, "unique agy bootstrap marker"))
                sync.mutex_unlock(&f.f.mu)
            }
            testing.expect(t, f.r.d.ready && f.r.d.error == "")
        } else {
            testing.expect_value(t, f.r.d.error, "acp_model_unavailable")
        }
        f.r.d.stopped = true; acp_runtime_destroy(f.r); acp_test_delete(&f.f); bridge_runtime_set_status(instance, "stopped", "idle")
    }
}
