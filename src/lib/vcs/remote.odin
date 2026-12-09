package vcs

import "core:strings"

// normalize_remote_url turns a Git remote URL into the repo key shared by the
// hub and bridges: scheme://host/path, host lowercased, credentials, query,
// fragment, trailing slash and .git removed. scp-style user@host:path becomes
// ssh://host/path. Unsupported or local URLs return "". The result is
// allocated with the temp allocator.
normalize_remote_url :: proc(value: string) -> string {
	raw := strings.trim_space(value)
	if raw=="" || strings.contains_any(raw,"\r\n\t\\") do return ""
	scheme, host_path: string
	if i := strings.index(raw,"://"); i>=0 {
		scheme,host_path=strings.to_lower(raw[:i],context.temp_allocator),raw[i+3:]
		if scheme!="https" && scheme!="http" && scheme!="ssh" && scheme!="git" do return ""
	} else {
		colon := strings.index_byte(raw,':')
		if colon<2 || colon+1>=len(raw) || raw[colon+1]==':' || strings.contains(raw[:colon],"/") do return ""
		scheme="ssh"
		host_path=strings.concatenate({raw[:colon],"/",raw[colon+1:]},context.temp_allocator)
	}
	for ch in "?\x23" {
		if i:=strings.index_byte(host_path,byte(ch)); i>=0 do host_path=host_path[:i]
	}
	slash := strings.index_byte(host_path,'/')
	if slash<=0 do return ""
	host, path := host_path[:slash],host_path[slash:]
	if i:=strings.last_index_byte(host,'@'); i>=0 do host=host[i+1:]
	path=strings.trim_suffix(strings.trim_right(path,"/"),".git")
	if host=="" || len(path)<=1 || strings.contains_any(host,"@?# ") || strings.contains_any(path,"@?# ") do return ""
	return strings.concatenate({scheme,"://",strings.to_lower(host,context.temp_allocator),path},context.temp_allocator)
}
