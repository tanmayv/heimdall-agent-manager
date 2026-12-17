package app

import "core:os"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"

@(test)
test_preview_origin_validation :: proc(t: ^testing.T) {
	valid, ok, message := normalize_preview_origin("https://preview.example/", "https://hub.example")
	testing.expect(t, ok)
	testing.expect_value(t, valid, "https://preview.example")
	testing.expect_value(t, message, "")
	delete(valid)
	valid, ok, message = normalize_preview_origin("https://preview.example:8443", "https://hub.example")
	testing.expect(t, ok)
	testing.expect_value(t, valid, "https://preview.example:8443")
	delete(valid)
	valid, ok, message = normalize_preview_origin("https://[2001:db8::1]:8443", "https://hub.example")
	testing.expect(t, ok)
	testing.expect_value(t, valid, "https://[2001:db8::1]:8443")
	delete(valid)

	_, ok, message = normalize_preview_origin("http://preview.example", "https://hub.example")
	testing.expect(t, !ok)
	testing.expect(t, strings.contains(message, "--preview-origin"))
	_, ok, _ = normalize_preview_origin("https://preview.example/path", "https://hub.example")
	testing.expect(t, !ok)
	_, ok, _ = normalize_preview_origin("https://hub.example/", "https://hub.example")
	testing.expect(t, !ok)
	invalid_origins := []string{
		"https://",
		"https:///",
		"https://preview.example?x=1",
		"https://preview.example#x",
		"https://user@preview.example",
		"https://preview.example:",
		"https://preview.example:70000",
		"https://[not-an-ip]",
		"https://[2001:db8::1",
		"https://bad_host.example",
		"https://-preview.example",
		"https://preview-.example",
		"https://999.999.999.999",
	}
	for invalid in invalid_origins {
		_, case_ok, case_message := normalize_preview_origin(invalid, "https://hub.example")
		testing.expect(t, !case_ok)
		testing.expect(t, strings.contains(case_message, "--preview-origin"))
	}
}

@(test)
test_pairing_hub_origins_canonicalized_and_validated :: proc(t: ^testing.T) {
	list, ok, _ := parse_pairing_hub_origins(" https://Hub.Mundus.in/ , http://127.0.0.1:8081,https://hub.mundus.in:443,", context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, len(list), 2) // the duplicate is dropped
	if len(list) == 2 {
		testing.expect_value(t, list[0], "https://hub.mundus.in:443")
		testing.expect_value(t, list[1], "http://127.0.0.1:8081")
	}
	ipv6, ok6, _ := parse_pairing_hub_origins("https://[2001:db8::1]", context.temp_allocator)
	testing.expect(t, ok6 && len(ipv6) == 1 && ipv6[0] == "https://[2001:db8::1]:443")
	empty, ok_empty, _ := parse_pairing_hub_origins("", context.temp_allocator)
	testing.expect(t, ok_empty && len(empty) == 0)
	for bad in ([]string{"hub.mundus.in", "ftp://hub.mundus.in", "https://hub.mundus.in/api", "https://hub.mundus.in:0", "https://hub.mundus.in:70000", "https://user@hub.mundus.in", "https://hub.mundus.in?x=1", "https://ok.example,https://bad example"}) {
		_, bad_ok, message := parse_pairing_hub_origins(bad, context.temp_allocator)
		testing.expect(t, !bad_ok, bad)
		testing.expect(t, strings.contains(message, "--pairing-hub-origins"), message)
	}
}

@(test)
test_recovery_tasks_default_on_and_can_be_turned_off :: proc(t: ^testing.T) {
	config := default_config()
	defer delete(config.forwarded_for_trusted_cidrs)
	testing.expect(t, config.recovery_tasks, "system problems go to the coordinator by default")
	off, ok := parse_bool_setting("false")
	testing.expect(t, ok && !off, "--recovery-tasks false turns it off")
}

@(test)
test_preview_legacy_path_defaults_closed_and_notice :: proc(t: ^testing.T) {
	config := default_config()
	defer delete(config.forwarded_for_trusted_cidrs)
	testing.expect(t, !config.preview_legacy_path, "a dedicated preview origin must close the same-origin route by default")
	testing.expect(t, strings.contains(preview_legacy_path_notice("", false), "previews are disabled"))
	testing.expect(t, strings.has_prefix(preview_legacy_path_notice("", true), "WARNING:"))
	testing.expect(t, strings.has_prefix(preview_legacy_path_notice("https://preview.example", true), "WARNING:"))
	testing.expect(t, strings.contains(preview_legacy_path_notice("https://preview.example", false), "closed"))
}

@(test)
test_whatsapp_config_state :: proc(t: ^testing.T) {
	valid := Hub_Config {
		whatsapp_access_token        = "fixture-token",
		whatsapp_app_secret          = "fixture-secret",
		whatsapp_verify_token        = "0123456789abcdef",
		whatsapp_phone_number_id     = "123",
		whatsapp_business_account_id = "456",
	}
	configured, problem := app_whatsapp_config_state({})
	testing.expect(t, !configured)
	testing.expect_value(t, problem, "")
	configured, problem = app_whatsapp_config_state(valid)
	testing.expect(t, configured)
	testing.expect_value(t, problem, "")
	for i in 0 ..< 5 {
		config := valid
		expected := ""
		switch i {
		case 0:
			config.whatsapp_access_token = ""; expected = "HEIMDALL_WHATSAPP_ACCESS_TOKEN"
		case 1:
			config.whatsapp_app_secret = ""; expected = "HEIMDALL_WHATSAPP_APP_SECRET"
		case 2:
			config.whatsapp_verify_token = ""; expected = "HEIMDALL_WHATSAPP_VERIFY_TOKEN"
		case 3:
			config.whatsapp_phone_number_id = ""; expected = "HEIMDALL_WHATSAPP_PHONE_NUMBER_ID"
		case 4:
			config.whatsapp_business_account_id = ""; expected = "HEIMDALL_WHATSAPP_BUSINESS_ACCOUNT_ID"
		}
		configured, problem = app_whatsapp_config_state(config)
		testing.expect(t, !configured)
		testing.expect_value(
			t,
			problem,
			strings.concatenate({"bots: whatsapp disabled: missing ", expected}, context.temp_allocator),
		)
		delete(problem)
	}
	config := Hub_Config {
		whatsapp_access_token = "fixture-token",
	}
	configured, problem = app_whatsapp_config_state(config)
	testing.expect(t, !configured)
	testing.expect_value(
		t,
		problem,
		"bots: whatsapp disabled: missing HEIMDALL_WHATSAPP_APP_SECRET,HEIMDALL_WHATSAPP_VERIFY_TOKEN,HEIMDALL_WHATSAPP_PHONE_NUMBER_ID,HEIMDALL_WHATSAPP_BUSINESS_ACCOUNT_ID",
	)
	delete(problem)
	for bad in ([]string{"+123", "12a", "１２３", "123 "}) {
		config = valid; config.whatsapp_phone_number_id = bad
		configured, problem = app_whatsapp_config_state(config)
		testing.expect(t, !configured)
		testing.expect_value(
			t,
			problem,
			"bots: whatsapp disabled: phone number id and business account id must be digits",
		)
		config = valid; config.whatsapp_business_account_id = bad
		configured, problem = app_whatsapp_config_state(config)
		testing.expect(t, !configured)
		testing.expect_value(
			t,
			problem,
			"bots: whatsapp disabled: phone number id and business account id must be digits",
		)
	}
	config = valid; config.whatsapp_verify_token = "0123456789abcde"
	configured, problem = app_whatsapp_config_state(config)
	testing.expect(t, !configured)
	testing.expect_value(t, problem, "bots: whatsapp disabled: verify token must be at least 16 characters")
}

// REQ-CIS-1: hub-wide coordinator idle-stop defaults (X = 1 h, Y = 6 h) and
// the shared env/flag parser (nonnegative seconds; 0 disables).
@(test)
test_coordinator_idle_config_defaults_and_parse :: proc(t: ^testing.T) {
	config := default_config()
	defer delete(config.forwarded_for_trusted_cidrs)
	testing.expect_value(t, config.coordinator_idle_completed_seconds, 3600)
	testing.expect_value(t, config.coordinator_idle_seconds, 21600)
	for c in ([]struct{ raw: string, want: int, ok: bool }{{"0", 0, true}, {"3600", 3600, true}, {" 60 ", 60, true}, {"-1", 0, false}, {"1h", 0, false}, {"", 0, false}}) {
		got, ok := parse_idle_seconds(c.raw)
		testing.expectf(t, ok == c.ok && got == c.want, "parse_idle_seconds(%q) = %d, %v", c.raw, got, ok)
	}
}

// App hosts trust no proxy by default, not even the loopback one that the rest of the hub trusts.
@(test)
test_app_hosts_trust_forwarded_for_only_when_set :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	config := default_config()
	testing.expect(t, len(config.forwarded_for_trusted_cidrs) == 1 && len(config.app_forwarded_for_trusted_cidrs) == 0)
	ok, _ := set_forwarded_for_trusted_cidrs(&config, "10.0.0.0/8")
	testing.expect(t, ok)
	testing.expect(t, config.forwarded_for_trusted_cidrs[0] == "10.0.0.0/8" && config.app_forwarded_for_trusted_cidrs[0] == "10.0.0.0/8")
}

// A comma-separated list replaces the loopback default for both the Hub and app
// hosts; whitespace is trimmed, empty entries skipped, and an empty list fails.
@(test)
test_forwarded_for_trusted_cidrs_comma_list :: proc(t: ^testing.T) {
	config := default_config()
	defer destroy_test_cidrs(&config)
	ok, message := set_forwarded_for_trusted_cidrs(&config, " 172.16.0.0/12, ,10.0.0.0/8 ,,", "HEIMDALL_FORWARDED_FOR_TRUSTED_CIDRS")
	testing.expectf(t, ok, "comma list rejected: %s", message)
	testing.expect_value(t, len(config.forwarded_for_trusted_cidrs), 2)
	testing.expect_value(t, config.forwarded_for_trusted_cidrs[0], "172.16.0.0/12")
	testing.expect_value(t, config.forwarded_for_trusted_cidrs[1], "10.0.0.0/8")
	testing.expect_value(t, len(config.app_forwarded_for_trusted_cidrs), 2)
	testing.expect_value(t, config.app_forwarded_for_trusted_cidrs[1], "10.0.0.0/8")
	// Setting again (env, then flag) frees the previous owned list and replaces it.
	ok, _ = set_forwarded_for_trusted_cidrs(&config, "192.168.0.0/16")
	testing.expect(t, ok)
	testing.expect(t, len(config.forwarded_for_trusted_cidrs) == 1 && config.forwarded_for_trusted_cidrs[0] == "192.168.0.0/16")
	testing.expect(t, len(config.app_forwarded_for_trusted_cidrs) == 1 && config.app_forwarded_for_trusted_cidrs[0] == "192.168.0.0/16")
	// No entry at all fails and leaves the current list untouched.
	for empty in ([]string{",", " , ,", "   "}) {
		ok, message = set_forwarded_for_trusted_cidrs(&config, empty, "HEIMDALL_FORWARDED_FOR_TRUSTED_CIDRS")
		testing.expectf(t, !ok && strings.contains(message, "HEIMDALL_FORWARDED_FOR_TRUSTED_CIDRS"), "%q accepted", empty)
	}
	testing.expect_value(t, config.forwarded_for_trusted_cidrs[0], "192.168.0.0/16")
}

// destroy_test_cidrs frees what set_forwarded_for_trusted_cidrs / default_config allocated.
@(private = "file")
destroy_test_cidrs :: proc(config: ^Hub_Config) {
	if config.app_forwarded_for_trusted_cidrs != nil {
		for cidr in config.app_forwarded_for_trusted_cidrs do delete(cidr)
		delete(config.app_forwarded_for_trusted_cidrs)
	} else {
		delete(config.forwarded_for_trusted_cidrs)
	}
}

// No deployment-specific defaults; an unset public_app_origin is the UI origin.
@(test)
test_default_config_has_no_deployment_defaults :: proc(t: ^testing.T) {
	config := default_config()
	defer delete(config.forwarded_for_trusted_cidrs)
	testing.expect_value(t, config.public_app_origin, "")
	testing.expect_value(t, config.vapid_subject, "")
	testing.expect_value(t, config.bind_host, "127.0.0.1")
	testing.expect_value(t, len(config.app_forwarded_for_trusted_cidrs), 0)
	config.ui_origin = "https://hub.example.com"
	resolve_public_app_origin(&config)
	testing.expect_value(t, config.public_app_origin, "https://hub.example.com")
	config.public_app_origin = "https://pwa.example.com"
	config.ui_origin = "https://other.example.com"
	resolve_public_app_origin(&config)
	testing.expect_value(t, config.public_app_origin, "https://pwa.example.com")
	unset := Hub_Config{}
	resolve_public_app_origin(&unset)
	testing.expect_value(t, unset.public_app_origin, "")
}

@(private = "file")
test_core_env :: proc(name: string) -> string {
	switch name {
	case "HEIMDALL_LISTEN": return "10.1.2.3:9000"
	case "HEIMDALL_PORT": return "9001"
	case "HEIMDALL_DB": return "/data/hub.db"
	case "HEIMDALL_MIGRATIONS_DIR": return "/app/migrations"
	case "HEIMDALL_UI_ORIGIN": return "https://hub.example.com"
	case "HEIMDALL_PREVIEW_ORIGIN": return "https://preview.example.com"
	case "HEIMDALL_PREVIEW_LEGACY_PATH": return "TRUE"
	case "HEIMDALL_APP_ORIGIN": return "https://*-app.example.com"
	case "HEIMDALL_STATIC_UI_DIR": return "/srv/env-ui"
	case "HEIMDALL_FORWARDED_FOR_TRUSTED_CIDRS": return "172.16.0.0/12,10.0.0.0/8"
	}
	return ""
}

@(private = "file")
test_host_env :: proc(name: string) -> string {
	switch name {
	case "HEIMDALL_HOST": return "0.0.0.0"
	case "HEIMDALL_FORWARDED_FOR_TRUSTED_CIDR": return "10.0.0.0/8"
	}
	return ""
}

@(private = "file")
test_conflicting_cidr_env :: proc(name: string) -> string {
	switch name {
	case "HEIMDALL_FORWARDED_FOR_TRUSTED_CIDR": return "10.0.0.0/8"
	case "HEIMDALL_FORWARDED_FOR_TRUSTED_CIDRS": return "172.16.0.0/12"
	}
	return ""
}

@(private = "file")
test_bad_host_env :: proc(name: string) -> string {
	return "localhost" if name == "HEIMDALL_HOST" else ""
}

// Core settings resolve default -> env -> flag: main applies apply_core_env
// first, then each flag through apply_core_setting.
@(test)
test_core_settings_env_then_flag_precedence :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	config := default_config()
	ok, message := apply_core_env(&config, test_core_env)
	testing.expectf(t, ok, "env rejected: %s", message)
	testing.expect_value(t, config.bind_host, "10.1.2.3")
	testing.expect_value(t, config.port, 9001) // HEIMDALL_PORT refines HEIMDALL_LISTEN
	testing.expect_value(t, config.database_path, "/data/hub.db")
	testing.expect_value(t, config.migrations_dir, "/app/migrations")
	testing.expect_value(t, config.ui_origin, "https://hub.example.com")
	testing.expect_value(t, config.preview_origin, "https://preview.example.com")
	testing.expect(t, config.preview_legacy_path)
	testing.expect_value(t, config.app_origin, "https://*-app.example.com")
	testing.expect_value(t, config.static_ui_dir, "/srv/env-ui")
	testing.expect(t, len(config.forwarded_for_trusted_cidrs) == 2 && len(config.app_forwarded_for_trusted_cidrs) == 2)

	Flag :: struct {flag, value: string}
	for f in ([]Flag{
		{"--host", "0.0.0.0"}, {"--port", "8081"}, {"--db", "/flag/hub.db"}, {"--migrations-dir", "/flag/migrations"},
		{"--ui-origin", "https://flag.example.com"}, {"--preview-origin", "https://flag-preview.example.com"},
		{"--preview-legacy-path", "false"}, {"--app-origin", "https://*.apps.example.com"}, {"--static-ui-dir", "/flag/ui"},
		{"--forwarded-for-trusted-cidr", "192.168.1.0/24"},
	}) {
		testing.expect(t, is_core_flag(f.flag))
		ok, message = apply_core_setting(&config, f.flag, f.value, f.flag)
		testing.expectf(t, ok, "%s %s rejected: %s", f.flag, f.value, message)
	}
	testing.expect_value(t, config.bind_host, "0.0.0.0")
	testing.expect_value(t, config.port, 8081)
	testing.expect_value(t, config.database_path, "/flag/hub.db")
	testing.expect_value(t, config.migrations_dir, "/flag/migrations")
	testing.expect_value(t, config.ui_origin, "https://flag.example.com")
	testing.expect_value(t, config.preview_origin, "https://flag-preview.example.com")
	testing.expect(t, !config.preview_legacy_path)
	testing.expect_value(t, config.app_origin, "https://*.apps.example.com")
	testing.expect_value(t, config.static_ui_dir, "/flag/ui")
	testing.expect(t, len(config.forwarded_for_trusted_cidrs) == 1 && config.forwarded_for_trusted_cidrs[0] == "192.168.1.0/24")
	testing.expect(t, len(config.app_forwarded_for_trusted_cidrs) == 1 && config.app_forwarded_for_trusted_cidrs[0] == "192.168.1.0/24")
	ok, _ = apply_core_setting(&config, "--listen", "127.0.0.1:18081", "--listen")
	testing.expect(t, ok && config.bind_host == "127.0.0.1" && config.port == 18081)

	// HEIMDALL_HOST and the singular CIDR variable; unset variables keep defaults.
	other := default_config()
	ok, message = apply_core_env(&other, test_host_env)
	testing.expectf(t, ok, "env rejected: %s", message)
	testing.expect_value(t, other.bind_host, "0.0.0.0")
	testing.expect_value(t, other.port, 8081)
	testing.expect_value(t, other.database_path, "./hub.db")
	testing.expect_value(t, other.static_ui_dir, "") // off unless set
	testing.expect(t, len(other.app_forwarded_for_trusted_cidrs) == 1 && other.app_forwarded_for_trusted_cidrs[0] == "10.0.0.0/8")

	conflict := default_config()
	ok, message = apply_core_env(&conflict, test_conflicting_cidr_env)
	testing.expect(t, !ok && strings.contains(message, "HEIMDALL_FORWARDED_FOR_TRUSTED_CIDRS"))
	bad := default_config()
	ok, message = apply_core_env(&bad, test_bad_host_env)
	testing.expect(t, !ok && strings.contains(message, "HEIMDALL_HOST") && strings.contains(message, "IPv4"))
	testing.expect_value(t, bad.bind_host, "127.0.0.1")
}

@(test)
test_validate_static_ui_dir :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	parent := strings.concatenate({os.get_env_alloc("HOME", context.temp_allocator), "/.cache/heimdall-tests"})
	_ = os.make_directory_all(parent)
	base, err := os.make_directory_temp(parent, "static-ui-config-*", context.temp_allocator)
	if err != nil do testing.fail_now(t, "could not create the fixture directory")
	defer os.remove_all(base)
	dist := strings.concatenate({base, "/dist"})
	empty := strings.concatenate({base, "/empty"})
	linked := strings.concatenate({base, "/linked"})
	testing.expect(t, os.make_directory(dist) == nil && os.make_directory(empty) == nil && os.make_directory(linked) == nil)
	testing.expect(t, os.write_entire_file(strings.concatenate({dist, "/index.html"}), "<!doctype html>") == nil)
	testing.expect(t, os.symlink(strings.concatenate({dist, "/index.html"}), strings.concatenate({linked, "/index.html"})) == nil)
	testing.expect(t, os.make_directory(strings.concatenate({empty, "/index.html"})) == nil) // a directory, not a file

	// Off by default: "" stays "" with no filesystem check.
	resolved, ok, message := validate_static_ui_dir("")
	testing.expect(t, ok && resolved == "" && message == "")
	// Valid: absolute and clean, trailing slash and ".." resolved.
	resolved, ok, message = validate_static_ui_dir(strings.concatenate({empty, "/../dist/"}))
	testing.expectf(t, ok && resolved == dist, "%s %v %s", resolved, ok, message)
	for bad in ([]string{strings.concatenate({base, "/missing"}), strings.concatenate({dist, "/index.html"}), empty, linked}) {
		resolved, ok, message = validate_static_ui_dir(bad)
		testing.expectf(t, !ok && resolved == "" && strings.contains(message, "HEIMDALL_STATIC_UI_DIR"), "%s accepted (%s)", bad, message)
	}
	_, _, message = validate_static_ui_dir(empty)
	testing.expect(t, strings.contains(message, "index.html"), message)
}

@(test)
test_core_settings_reject_invalid_values :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	config := default_config()
	Bad :: struct {flag, value: string}
	for b in ([]Bad{
		{"--host", "localhost"}, {"--host", ""}, {"--host", "::"}, {"--host", "999.1.1.1"}, {"--host", " 127.0.0.1"},
		{"--listen", "8081"}, {"--listen", ":8081"}, {"--listen", "localhost:8081"}, {"--listen", "127.0.0.1:"},
		{"--listen", "127.0.0.1:0"}, {"--listen", "0.0.0.0:65536"}, {"--port", "abc"}, {"--port", "0"}, {"--port", "70000"},
		{"--preview-legacy-path", "yes"}, {"--forwarded-for-trusted-cidr", ","},
	}) {
		ok, message := apply_core_setting(&config, b.flag, b.value, b.flag)
		testing.expectf(t, !ok && strings.contains(message, b.flag), "%s %q accepted (%s)", b.flag, b.value, message)
	}
	// Nothing invalid was stored.
	testing.expect_value(t, config.bind_host, "127.0.0.1")
	testing.expect_value(t, config.port, 8081)
	testing.expect(t, !is_core_flag("--nats-url") && !is_core_flag("--name"))
	for host in ([]string{"127.0.0.1", "0.0.0.0", "10.0.0.5"}) {
		ok, _ := validate_bind_host(host)
		testing.expectf(t, ok, "%s rejected", host)
	}
}

@(test)
test_app_origin_validation :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	base := Hub_Config{
		ui_origin = "https://hub.example.com", preview_origin = "https://hub-preview.example.com", public_app_origin = "https://hub.example.com",
		oidc_issuer = "https://auth.example.com/o/", oidc_authorize_url = "https://auth.example.com/authorize", pairing_hub_origins = "https://api.example.com, https://alt.example.com",
	}
	parse :: proc(base: Hub_Config, origin: string) -> (domain.App_Hosts, bool, string) {
		config := base
		config.app_origin = origin
		return parse_app_origin(config)
	}
	off, off_ok, _ := parse(base, "")
	testing.expect(t, off_ok && off.suffix == "" && strings.contains(app_origin_notice(off), "--app-origin is not set"))
	Case :: struct {origin, suffix, port: string}
	for c in ([]Case{
		{"https://*-app.example.com", "-app.example.com", ""}, {"https://*-App.Example.com/", "-app.example.com", ""},
		{"https://*-app.example.com:443", "-app.example.com", ""}, {"https://*-app.example.com:8443", "-app.example.com", "8443"},
		{"https://*.apps.example.com", ".apps.example.com", ""}, {"https://*-app.localhost", "-app.localhost", ""},
	}) {
		hosts, valid, message := parse(base, c.origin)
		testing.expectf(t, valid && hosts.suffix == c.suffix && hosts.port == c.port, "%s: %v %s", c.origin, hosts, message)
	}
	for bad in ([]string{
		"http://*-app.example.com", "https://app.example.com", "https://*", "https://*-app", "https://*app.example.com", "https://x-*.example.com",
		"https://*.*.example.com", "https://*-app.example.com/x", "https://*-app.example.com?x", "https://*-app.example.com:0", "https://*-app.example.com:",
		"https://*-app.example.com:99999", "https://*-app.example.com:+80", "https://*-app..com", "https://*-app.example.com.", "https://u@*-app.example.com", "https://*-app.exa mple.com",
	}) {
		_, valid, message := parse(base, bad)
		testing.expectf(t, !valid && strings.contains(message, "--app-origin"), bad)
	}
	// No pattern may cover the Hub, the preview host, the identity provider or a pairing host.
	for taken in ([]string{"https://*.example.com", "https://*-preview.example.com"}) {
		_, valid, message := parse(base, taken)
		testing.expectf(t, !valid && strings.contains(message, "covers"), taken)
	}
	only := [?]Hub_Config {
		{ui_origin = "https://hub.x.com", preview_origin = "https://p-app.example.com:8443"},
		{ui_origin = "https://hub.x.com", oidc_token_url = "https://abcdefgh-app.example.com/token"},
		{ui_origin = "https://hub.x.com", public_app_origin = "https://a.b-app.example.com"},
		{ui_origin = "https://hub.x.com", pairing_hub_origins = "https://x-app.example.com"},
		{}, // no UI origin
	}
	for config in only {
		_, valid, message := parse(config, "https://*-app.example.com")
		testing.expectf(t, !valid, "%v %s", config, message)
	}
}
