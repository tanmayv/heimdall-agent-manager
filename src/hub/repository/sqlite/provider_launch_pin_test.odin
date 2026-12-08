package sqlite

import "core:encoding/json"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// Bridges refuse a catalog whose registered rows differ from the compiled
// binary and launch recipe (contracts.Provider_Launch_Recipe, including the
// auto-answered startup prompts), so a migration
// that edits one without the registry would freeze every bridge on its cached
// catalog. The fully migrated catalog must match the registry exactly.
@(test)
test_migrated_catalog_matches_compiled_launch_recipes :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	conn, opened, _ := open(":memory:")
	if !testing.expect(t, opened) do return
	defer close(&conn)
	migrated, err := run_migrations(&conn)
	if !testing.expect(t, migrated, err.message) do return
	impl: Provider_Repo_SQLite
	repo := new_provider_repository(&impl, &conn)
	entries, list_err := iface.provider_catalog_list(&repo)
	if !testing.expect(t, list_err.code == .None) do return
	defer for entry in entries do domain.provider_catalog_entry_destroy(entry)
	seen := 0
	for entry in entries {
		d, registered := contracts.provider_descriptor(entry.provider)
		if !testing.expectf(t, registered, "%s: catalog row without a compiled registry entry", entry.provider) do continue
		seen += 1
		Extension :: struct { detect_argv: []string `json:"detect_argv"` }
		ext: Extension
		if entry.extension_json != "" do testing.expect(t, json.unmarshal_string(entry.extension_json, &ext) == nil)
		received := contracts.Provider_Launch_Recipe{
			model_flag = entry.model_flag, prompt_delivery = entry.prompt_delivery, starter_prompt = entry.starter_prompt,
			bootstrap_file = entry.bootstrap_file, skill_dir = entry.skill_dir, extension_detect_argv = ext.detect_argv,
		}
		testing.expect(t, json.unmarshal_string(entry.base_args_json, &received.base_args) == nil)
		testing.expect(t, json.unmarshal_string(entry.yolo_args_json, &received.yolo_args) == nil)
		testing.expect(t, json.unmarshal_string(entry.ask_args_json, &received.ask_args) == nil)
		testing.expect(t, json.unmarshal_string(entry.prompt_args_json, &received.prompt_args) == nil)
		Startup :: struct { auto_enter_patterns: []string `json:"auto_enter_patterns"`, auto_enter_pre_keys: []string `json:"auto_enter_pre_keys"` }
		startup: Startup
		if entry.startup_detection_json != "" do testing.expect(t, json.unmarshal_string(entry.startup_detection_json, &startup) == nil)
		received.auto_enter_patterns, received.auto_enter_pre_keys = startup.auto_enter_patterns, startup.auto_enter_pre_keys
		testing.expectf(t, entry.binary == d.binary, "%s: catalog binary %q, registry %q", entry.provider, entry.binary, d.binary)
		testing.expectf(t, contracts.provider_launch_recipe_matches(d.launch, received), "%s: catalog launch recipe differs from the registry:\n%v\n%v", entry.provider, received, d.launch)
	}
	testing.expect_value(t, seen, len(contracts.provider_descriptors()))
}
