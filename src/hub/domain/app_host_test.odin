package domain

import "core:testing"

@(test)
test_app_host_match :: proc(t: ^testing.T) {
	hosts := App_Hosts{suffix = "-app.example.com"}
	Case :: struct {host, label: string, is_app: bool}
	for c in ([]Case{
		{"abcd2345-app.example.com", "abcd2345", true}, {"ABCD2345-app.Example.com:443", "abcd2345", true},
		// App hosts no app can have: answered 404, never by the Hub.
		{"abcd2345-app.example.com:8443", "", true}, {"abcd2345-app.example.com.", "", true}, {"-app.example.com", "", true}, {"www-app.example.com", "", true},
		{"auth-app.example.com", "", true}, {"heimdall-app.example.com", "", true}, {"abcd2345x-app.example.com", "", true}, {"abcd234-app.example.com", "", true},
		{"x.abcd2345-app.example.com", "", true}, {"abcd234%-app.example.com", "", true}, {"abcd234l-app.example.com", "", true},
		// Other hosts.
		{"hub.example.com", "", false}, {"app.example.com", "", false}, {"example.com", "", false}, {"abcd2345-app.example.com.evil.org", "", false},
		{"abcd2345-app.example.org", "", false}, {"abcd2345.example.com", "", false}, {"[::1]:8081", "", false}, {"127.0.0.1:8081", "", false}, {"", "", false},
	}) {
		label, is_app := app_host_match(hosts, c.host)
		testing.expectf(t, label == c.label && is_app == c.is_app, "%s: %q %v", c.host, label, is_app)
	}
	_, off := app_host_match({}, "abcd2345-app.example.com")
	testing.expect(t, !off)
	with_port, _ := app_host_match({"-app.localhost", "8443"}, "abcd2345-app.localhost:8443")
	without, is_app := app_host_match({"-app.localhost", "8443"}, "abcd2345-app.localhost")
	testing.expect(t, with_port == "abcd2345" && without == "" && is_app)

	testing.expect(t, app_origin_is_app(hosts, "https://abcd2345-app.example.com") && app_origin_is_app(hosts, "http://x-app.example.com:80"))
	testing.expect(t, !app_origin_is_app(hosts, "https://hub.example.com") && !app_origin_is_app(hosts, "null") && !app_origin_is_app(hosts, ""))
	testing.expect_value(t, app_origin(hosts, "abcd2345"), "https://abcd2345-app.example.com")
	testing.expect_value(t, app_origin({"-app.localhost", "8443"}, "abcd2345"), "https://abcd2345-app.localhost:8443")
	testing.expect_value(t, app_url_host("https://U@Hub.Example.com:8443/x?y", context.temp_allocator), "hub.example.com")
}
