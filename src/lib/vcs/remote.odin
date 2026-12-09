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
		// host:path is relative to the login directory; host:/path is absolute.
		// Either way exactly one slash separates host and path.
		sep := "" if raw[colon+1]=='/' else "/"
		host_path=strings.concatenate({raw[:colon],sep,raw[colon+1:]},context.temp_allocator)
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

// normalize_repo_url is the identity of a repo record (delivery records): a
// network remote as normalize_remote_url gives it, or a repo on this
// machine's disk as file:///absolute/path, for local and test setups.
//
// .git is dropped only where a forge treats "x" and "x.git" as one repo (a
// network path relative to the login, or http). A filesystem path keeps it:
// file:// paths and absolute scp paths (host:/srv/x.git), where "x" and
// "x.git" are different folders. Unsupported values return "". The result is
// allocated with the temp allocator.
normalize_repo_url :: proc(value: string) -> string {
	raw := strings.trim_space(value)
	if raw=="" || strings.contains_any(raw,"\r\n\t\\") do return ""
	if strings.has_prefix(raw,"/") do return repo_file_url(raw)
	lower := strings.to_lower(raw,context.temp_allocator)
	if strings.has_prefix(lower,"file://") {
		rest := raw[len("file://"):]
		if strings.has_prefix(strings.to_lower(rest,context.temp_allocator),"localhost/") do rest = rest[len("localhost"):]
		return repo_file_url(rest)
	}
	norm := normalize_remote_url(raw)
	if norm=="" do return ""
	// An absolute scp path keeps its .git (see above).
	if !strings.contains(raw,"://") {
		colon := strings.index_byte(raw,':')
		trimmed := strings.trim_right(raw,"/")
		if colon>0 && colon+1<len(raw) && raw[colon+1]=='/' && strings.has_suffix(trimmed,".git") {
			return strings.concatenate({norm,".git"},context.temp_allocator)
		}
	}
	return norm
}

// repo_file_url: file:///absolute/path with no "." or ".." segments, no
// trailing slash, and nothing that is not a plain path. "" when invalid.
@(private)
repo_file_url :: proc(path: string) -> string {
	if !strings.has_prefix(path,"/") || strings.contains_any(path,"?\x23\x00") do return ""
	parts := make([dynamic]string,context.temp_allocator)
	for part in strings.split(path,"/",context.temp_allocator) {
		if part=="" || part=="." do continue
		if part==".." do return ""
		append(&parts,part)
	}
	if len(parts)==0 do return ""
	return strings.concatenate({"file:///",strings.join(parts[:],"/",context.temp_allocator)},context.temp_allocator)
}
