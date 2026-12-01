package domain

import "core:strings"
import "core:testing"

@(test)
test_app_plaintext_identifiers :: proc(t: ^testing.T) {
	long := strings.repeat("a", APP_SLUG_MAX_BYTES, context.temp_allocator)
	too_long := strings.repeat("a", APP_SLUG_MAX_BYTES + 1, context.temp_allocator)
	for slug in ([]string{"a", "photo-search", "9", long}) do testing.expectf(t, app_slug_valid(slug), "%q", slug)
	for slug in ([]string{"", "-a", "a-", "A", "a_b", "a.b", "a b", "é", "a\x00", too_long, "vault:v2:0123456789abcdef:e1:AQID"}) {
		testing.expectf(t, !app_slug_valid(slug), "%q", slug)
	}
	for name in ([]string{"web", "API_2", "gpu-1"}) do testing.expectf(t, app_name_valid(name), "%q", name)
	for name in ([]string{"", "a/b", "..", "a b", too_long}) do testing.expectf(t, !app_name_valid(name), "%q", name)
	sha := strings.repeat("a", 40, context.temp_allocator)
	testing.expect(t, app_commit_valid(sha) && app_commit_valid(strings.repeat("0", 64, context.temp_allocator)))
	for bad in ([]string{"", "main", sha[:39], strings.repeat("A", 40, context.temp_allocator)}) do testing.expectf(t, !app_commit_valid(bad), "%q", bad)
}

@(test)
test_app_inputs :: proc(t: ^testing.T) {
	for good in ([]string{"{}", ` {"a":1,"b":[true,null],"c":"x"} `}) do testing.expectf(t, app_inputs_valid(good), "%q", good)
	for bad in ([]string{"", "[]", "null", "{", "{} {}", "{}x", "{}\x00{"}) do testing.expectf(t, !app_inputs_valid(bad), "%q", bad)
	big := strings.concatenate({`{"a":"`, strings.repeat("x", APP_INPUTS_MAX_BYTES, context.temp_allocator), `"}`}, context.temp_allocator)
	testing.expect(t, !app_inputs_valid(big))
}

@(test)
test_app_names_are_stable :: proc(t: ^testing.T) {
	for name, v in APP_RUN_STATUS_NAMES {
		parsed, ok := app_enum_parse(APP_RUN_STATUS_NAMES, name)
		testing.expect(t, ok && parsed == v)
	}
	for name, v in APP_VOLUME_STATE_NAMES {
		parsed, ok := app_enum_parse(APP_VOLUME_STATE_NAMES, name)
		testing.expect(t, ok && parsed == v)
	}
	_, ok := app_enum_parse(APP_ENV_NAMES, "staging")
	testing.expect(t, !ok)
	testing.expect_value(t, APP_ENV_NAMES[.Prod], "prod")
	testing.expect_value(t, APP_RUN_SOURCE_NAMES[.Published], "published")
}

@(test)
test_validate_app_caps_are_armor_aware :: proc(t: ^testing.T) {
	app := App{app_id = "app_1", owner_user_id = "u", project_id = "p", slug = "s", name = "n", manifest_path = "ninjy.json", release_ref = "main"}
	testing.expect_value(t, validate_app(app).code, Error_Code.None)
	app.name = strings.repeat("n", APP_NAME_MAX_BYTES + 1, context.temp_allocator)
	testing.expect_value(t, validate_app(app).code, Error_Code.Validation_Failed)
	app.name = app_test_armored(APP_NAME_MAX_BYTES)
	testing.expect(t, len(app.name) > APP_NAME_MAX_BYTES)
	testing.expect_value(t, validate_app(app).code, Error_Code.None)
	app.description = app_test_armored(APP_DESCRIPTION_MAX_BYTES)
	testing.expect_value(t, validate_app(app).code, Error_Code.None)
	app.description = strings.concatenate({app.description, "A"}, context.temp_allocator)
	testing.expect_value(t, validate_app(app).code, Error_Code.Validation_Failed)
	app.description, app.slug = "", "Not A Slug"
	testing.expect_value(t, validate_app(app).code, Error_Code.Validation_Failed)
}

// app_test_armored is the longest armored envelope of a plaintext of n bytes.
@(private = "file")
app_test_armored :: proc(n: int) -> string {
	header :: VAULT_ARMOR_PREFIX + "0123456789abcdef:e4294967295:"
	return strings.concatenate({header, strings.repeat("A", vault_armored_max_bytes(n) - len(header), context.temp_allocator)}, context.temp_allocator)
}
