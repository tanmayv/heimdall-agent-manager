package main

import "core:strings"
import "core:testing"
import app "odin_test:hub/app"

// Server mode refuses unknown flags and flags missing their value; the users
// subcommand keeps its own flags (--name, --email, --user, ...).
@(test)
test_parse_arg_list_rejects_unknown_flags_in_server_mode :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	config := app.default_config()
	ok, message := parse_arg_list(&config, {"ham-hub", "--forwarded-for-trusted-cdir", "10.0.0.0/8"}, true)
	testing.expect(t, !ok && strings.contains(message, "--forwarded-for-trusted-cdir"))
	ok, message = parse_arg_list(&config, {"ham-hub", "--port=8081"}, true)
	testing.expect(t, !ok && strings.contains(message, "--port=8081"))
	ok, message = parse_arg_list(&config, {"ham-hub", "--db"}, true)
	testing.expect(t, !ok && strings.contains(message, "--db requires a value"))
	ok, message = parse_arg_list(&config, {"ham-hub", "--oidc-issuer"}, true)
	testing.expect(t, !ok && strings.contains(message, "--oidc-issuer"))
	ok, message = parse_arg_list(&config, {"ham-hub", "--host", "localhost"}, true)
	testing.expect(t, !ok && strings.contains(message, "IPv4"))
	testing.expect_value(t, config.bind_host, "127.0.0.1")
}

@(test)
test_parse_arg_list_accepts_server_and_users_flags :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	config := app.default_config()
	ok, message := parse_arg_list(&config, {
		"ham-hub", "--nats-url", "nats://127.0.0.1:4222", "--legacy-event-notices", "true",
		"--listen", "0.0.0.0:9000", "--host", "10.0.0.2", "--db", "/data/hub.db",
		"--forwarded-for-trusted-cidr", "172.16.0.0/12, 10.0.0.0/8", "--preview-legacy-path", "false",
		"--mcp-oauth-spike", "--ui-origin", "https://hub.example.com",
	}, true)
	testing.expectf(t, ok, "server flags rejected: %s", message)
	testing.expect_value(t, config.bind_host, "10.0.0.2")
	testing.expect_value(t, config.port, 9000)
	testing.expect_value(t, config.database_path, "/data/hub.db")
	testing.expect_value(t, config.ui_origin, "https://hub.example.com")
	testing.expect(t, len(config.forwarded_for_trusted_cidrs) == 2 && len(config.app_forwarded_for_trusted_cidrs) == 2)

	users := app.default_config()
	ok, message = parse_arg_list(&users, {"ham-hub", "users", "create", "--name", "a", "--email", "a@example.com", "--db", "/data/hub.db"}, false)
	testing.expectf(t, ok, "users flags rejected: %s", message)
	testing.expect_value(t, users.database_path, "/data/hub.db")
	ok, _ = parse_arg_list(&users, {"ham-hub", "users", "link-oidc", "--user", "u_1", "--subject", "s"}, false)
	testing.expect(t, ok)
	// The same users flags are unknown to the server.
	ok, _ = parse_arg_list(&users, {"ham-hub", "--user", "u_1"}, true)
	testing.expect(t, !ok)
}
