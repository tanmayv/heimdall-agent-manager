package main

import "core:fmt"
import "core:strings"
import "core:time"

WD_Fetch :: struct {
	next, fetched_at, attempts: i64,
	failed, verified: bool,
	origin: [32]byte,
	common, default_branch, default_sha: string,
	observed: map[string]string,
	checked: map[string]bool,
	members: map[^WD_Directory]bool,
}

WD_NAMESPACE_TTL_MS :: i64(7 * 24 * 60 * 60 * 1000)

wd_fetch_branch :: proc(branch: string) -> bool {
	// The inventory may contain invalid Git names. Never let one become a
	// wildcard, refspec separator or negative pattern in an observation.
	if branch=="" || strings.has_prefix(branch,"-") || strings.contains_any(branch," ~^:?*[\\") ||
		strings.has_prefix(branch,"/") || strings.has_suffix(branch,"/") { return false }
	for c in transmute([]byte)branch do if c<=32 || c==127 do return false
	return true
}

wd_destination_branch :: proc(destination: string) -> (branch: string, ok: bool) {
	switch {
	case strings.has_prefix(destination,"refs/heads/"):
		branch=destination[len("refs/heads/"):]
	case strings.has_prefix(destination,"refs/remotes/origin/"):
		branch=destination[len("refs/remotes/origin/"):]
	case strings.has_prefix(destination,"refs/remotes/"):
		return // Only the configured origin is observed.
	case strings.has_prefix(destination,"origin/"):
		branch=destination[len("origin/"):]
	case:
		branch=destination
	}
	return branch,wd_fetch_branch(branch)
}

wd_fetch_policy_matches :: proc(configured, ref: string) -> bool {
	pattern := configured
	if !strings.has_prefix(pattern,"refs/") && !strings.contains(pattern,"*") {
		pattern=fmt.tprintf("refs/heads/%s",pattern)
	}
	if i:=strings.index_byte(pattern,'*'); i>=0 {
		return len(ref)>=len(pattern)-1 && strings.has_prefix(ref,pattern[:i]) && strings.has_suffix(ref,pattern[i+1:])
	}
	return pattern==ref
}

wd_fetch_allowed :: proc(origin: WD_Origin, branch: string) -> bool {
	ref := fmt.tprintf("refs/heads/%s",branch)
	positive := len(origin.refspecs)==0
	for value in origin.refspecs {
		spec := value
		if strings.has_prefix(spec,"^") {
			if wd_fetch_policy_matches(spec[1:],ref) do return false
		} else {
			spec=strings.trim_prefix(spec,"+")
			if wd_fetch_policy_matches(wd_split(&spec,":"),ref) do positive=true
		}
	}
	return positive
}

wd_fetch_clear_evidence :: proc(f: ^WD_Fetch) {
	for branch, oid in f.observed { delete(branch); delete(oid) }
	delete(f.observed)
	f.observed=nil
	for branch in f.checked do delete(branch)
	delete(f.checked)
	f.checked=nil
}

wd_fetch_tick :: proc(f: ^WD_Fetch, g: WD_Git, cache: WD_Cache, path: string, now, utc_ms, interval: i64,
	origin: WD_Origin, requested: map[string]bool, want_default: bool) -> bool {
	if now<f.next do return false
	f.next=now+interval
	f.attempts+=1
	f.failed=true
	args := make([dynamic]string,context.temp_allocator)
	append(&args,"ls-remote","--symref","--","origin")
	if want_default do append(&args,"HEAD")
	for branch in requested {
		if wd_fetch_allowed(origin,branch) do append(&args,fmt.tprintf("refs/heads/%s",branch))
	}
	advertised := make(map[string]string,context.temp_allocator)
	default_branch, default_sha: string
	// Git fails an entire explicit fetch when any requested branch is
	// missing. Discover only the requested refs first so missing is data,
	// not a transport failure that would preserve old push evidence.
	if len(args)>4 {
		out, status := wd_git_call(g,path,args[:],30*time.Second)
		if status!=0 || len(out)>=BRIDGE_PROCESS_OUTPUT_LIMIT do return true
		for entry in strings.split_lines_iterator(&out) {
			ref := entry
			value := wd_split(&ref,"\t")
			if ref=="HEAD" && want_default {
				if strings.has_prefix(value,"ref: refs/heads/") do default_branch=value[len("ref: refs/heads/"):]
				else if wd_sha(value) do default_sha=value
			} else if strings.has_prefix(ref,"refs/heads/") && wd_sha(value) {
				branch := ref[len("refs/heads/"):]
				if branch in requested && wd_fetch_allowed(origin,branch) do advertised[branch]=value
			}
		}
	}
	if wd_fetch_branch(default_branch) && default_sha!="" && wd_fetch_allowed(origin,default_branch) {
		advertised[default_branch]=default_sha
	}
	if len(advertised)>0 {
		if !wd_fetch_prune_conflicts(g,path,origin.namespace,advertised) do return true
		clear(&args)
		// --refmap= disables implicit writes to the user's tracking refs.
		append(&args,"fetch","--atomic","--prune","--no-prune-tags","--no-tags","--no-write-fetch-head",
			"--no-recurse-submodules","--no-auto-gc","--refmap=","origin")
		for branch in advertised do append(&args,fmt.tprintf("+refs/heads/%s:%s%s",branch,origin.namespace,branch))
		if _, status := wd_git_call(g,path,args[:],30*time.Second); status!=0 do return true
	}
	wd_cache_namespace_touch(cache,f.common,origin.namespace,utc_ms)
	if !wd_fetch_snapshot(f,g,cache,path,origin.namespace,advertised,utc_ms) do return true
	f.checked=make(map[string]bool)
	for branch in requested do f.checked[strings.clone(branch)]=true
	if default_branch!="" && !(default_branch in f.checked) do f.checked[strings.clone(default_branch)]=true
	f.failed=false
	f.fetched_at=utc_ms
	wd_string_update(&f.default_branch,default_branch)
	wd_string_update(&f.default_sha,default_sha)
	return true
}

// Git cannot atomically replace a ref with a namespace containing that
// ref, or vice versa. Remove only obsolete blockers in our namespace before
// fetching. Leave unrelated refs intact so a failed fetch retains as much
// of its last verified snapshot as possible.
wd_fetch_prune_conflicts :: proc(g: WD_Git, path, namespace: string, advertised: map[string]string) -> bool {
	out, status := wd_git_call(g,path,{"for-each-ref","--format=%(refname)%00%(objectname)",namespace})
	if status!=0 || len(out)>=BRIDGE_PROCESS_OUTPUT_LIMIT do return false
	parents := make(map[string]bool,context.temp_allocator)
	for branch in advertised {
		for ch, i in transmute([]byte)branch do if ch=='/' do parents[branch[:i]]=true
	}
	deletions := strings.builder_make(context.temp_allocator)
	for entry in strings.split_lines_iterator(&out) {
		oid := entry
		ref := wd_split(&oid,"\x00")
		if !strings.has_prefix(ref,namespace) || !wd_sha(oid) do continue
		branch := ref[len(namespace):]
		if branch in advertised do continue
		conflict := branch in parents
		if !conflict {
			for ch, i in transmute([]byte)branch {
				if ch=='/' && branch[:i] in advertised {
					conflict=true
					break
				}
			}
		}
		if conflict do fmt.sbprintf(&deletions,"delete %s %s\n",ref,oid)
	}
	if input:=strings.to_string(deletions); input!="" {
		_, code := wd_git_call(g,path,{"update-ref","--stdin"},input=input)
		return code==0
	}
	return true
}

wd_fetch_snapshot :: proc(f: ^WD_Fetch, g: WD_Git, cache: WD_Cache, path, namespace: string, advertised: map[string]string, now: i64) -> bool {
	out, status := wd_git_call(g,path,{"for-each-ref","--format=%(refname)%00%(objectname)",WD_REF_ROOT})
	if status!=0 || len(out)>=BRIDGE_PROCESS_OUTPUT_LIMIT do return false
	expired := wd_cache_namespaces_expired(cache,f.common,namespace,now-WD_NAMESPACE_TTL_MS)
	current := make(map[string]string,context.temp_allocator)
	deletions := strings.builder_make(context.temp_allocator)
	for entry in strings.split_lines_iterator(&out) {
		oid := entry
		ref := wd_split(&oid,"\x00")
		if !wd_sha(oid) || !strings.has_prefix(ref,WD_REF_ROOT) do continue
		suffix := ref[len(WD_REF_ROOT):]
		slash := strings.index_byte(suffix,'/')
		if slash<=0 do continue
		scope := ref[:len(WD_REF_ROOT)+slash+1]
		if scope==namespace {
			if branch:=suffix[slash+1:]; branch in advertised {
				if advertised[branch]!=oid do return false
				current[branch]=oid
				continue
			}
		} else if !(scope in expired) {
			continue
		}
		// A concurrent change to one of our refs cannot be deleted silently.
		fmt.sbprintf(&deletions,"delete %s %s\n",ref,oid)
	}
	if len(current)!=len(advertised) do return false
	if input:=strings.to_string(deletions); input!="" {
		if _, code := wd_git_call(g,path,{"update-ref","--stdin"},input=input); code!=0 do return false
	}
	for scope in expired do wd_cache_namespace_forget(cache,f.common,scope)
	wd_fetch_clear_evidence(f)
	f.observed=make(map[string]string)
	for branch, oid in current do f.observed[strings.clone(branch)]=strings.clone(oid)
	return true
}
