package domain

import "core:net"
import "core:strings"

// Hosts of apps: https://<label><suffix>[:port], one label per app environment (docs/app-gateway.md).

// Labels are 8 letters and digits without look-alikes (0/o, 1/l/i). No other host name can be one, so
// names such as www, auth or api never are.
APP_URL_LABEL_ALPHABET :: "abcdefghjkmnpqrstuvwxyz23456789"
APP_URL_LABEL_LENGTH :: 8

// App_Hosts is the validated --app-origin. An empty suffix means apps have no addresses.
App_Hosts :: struct {
	suffix: string, // "-app.example.com": lowercase, after the label
	port:   string, // "" is 443
}

app_url_label_valid :: proc(label: string) -> bool {
	if len(label) != APP_URL_LABEL_LENGTH do return false
	for c in transmute([]byte)label do if strings.index_byte(APP_URL_LABEL_ALPHABET, c) < 0 do return false
	return true
}

// app_host_match says whether a Host header names an app host at all, and the label when the host is
// exactly right. An app host without a label is answered 404; it is never any other part of the Hub.
// The label is in the temp allocator.
app_host_match :: proc(hosts: App_Hosts, host: string) -> (label: string, is_app_host: bool) {
	if hosts.suffix == "" do return
	name, port := strings.to_lower(strings.trim_space(host), context.temp_allocator), ""
	if colon := strings.last_index_byte(name, ':'); colon >= 0 do name, port = name[:colon], name[colon + 1:]
	// A trailing dot names the same host, so it is an app host, but not the one a browser shows.
	if !strings.has_suffix(strings.trim_right(name, "."), hosts.suffix) do return
	if port == "443" do port = ""
	if strings.has_suffix(name, hosts.suffix) && port == hosts.port do label = name[:len(name) - len(hosts.suffix)]
	if !app_url_label_valid(label) do label = ""
	return label, true
}

// app_origin_is_app says whether an Origin header is the origin of some app host.
app_origin_is_app :: proc(hosts: App_Hosts, origin: string) -> bool {
	scheme := strings.index(origin, "://")
	if scheme < 0 do return false
	_, is_app_host := app_host_match(hosts, origin[scheme + 3:])
	return is_app_host
}

// app_origin is the origin of one app host, without a trailing slash.
app_origin :: proc(hosts: App_Hosts, label: string, allocator := context.temp_allocator) -> string {
	if hosts.suffix == "" || label == "" do return ""
	return strings.concatenate({"https://", label, hosts.suffix, ":" if hosts.port != "" else "", hosts.port}, allocator)
}

// app_url_host is the lowercase host of a URL or origin, or "".
app_url_host :: proc(url: string, allocator := context.temp_allocator) -> string {
	_, _, rest := strings.partition(strings.to_lower(strings.trim_space(url), allocator), "://")
	if end := strings.index_any(rest, "/?#"); end >= 0 do rest = rest[:end]
	if at := strings.last_index_byte(rest, '@'); at >= 0 do rest = rest[at + 1:]
	if host, _, ok := net.split_port(rest); ok do return host
	return rest
}
