package main

import "core:fmt"
import "core:encoding/hex"
import hash "core:crypto/hash"
import "core:os"
import "core:path/filepath"
import "core:strings"
import domain "odin_test:hub/domain"

WD_Ref :: struct { sha: string }
WD_Tree :: struct { path, branch, sha: string }
WD_Repo :: struct {
	path, destination, remote_sha, local_sha, remote_tree, local_tree, git_common: string,
	identity: domain.Work_Repo_Identity,
	cache_scope, remote_namespace: string,
	refs: map[string]WD_Ref,
	trees: map[string]WD_Tree,
	detached: []WD_Tree,
	submitted_graph_checked, submitted_graph_complete: bool,
}
WD_Diagnostic :: struct {
	ahead, behind, dirty: int,
	counts_known, dirty_known, degraded: bool,
	evidence: WD_Match,
	diffstat: Maybe(domain.Work_Detail_Diffstat),
	diffstat_retry: WD_Diffstat_Retry,
}

wd_normalize_remote :: proc(value: string) -> string {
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

wd_read_worktrees :: proc(g: WD_Git, path: string, repo: ^WD_Repo) -> bool {
	args: []string = {"worktree","list","--porcelain","-z"}
	delimiter := "\x00"
	if g.degraded {
		args={"worktree","list","--porcelain"}
		delimiter="\n"
	}
	out, code := wd_git_call(g,path,args)
	if code!=0 || len(out)>=BRIDGE_PROCESS_OUTPUT_LIMIT do return false
	trees := make([dynamic]WD_Tree,context.temp_allocator)
	tree: WD_Tree
	for len(out)>0 {
		line := wd_split(&out,delimiter)
		switch {
		case strings.has_prefix(line,"worktree "): tree.path=line[len("worktree "):]
		case strings.has_prefix(line,"branch "): tree.branch=line[len("branch "):]
		case strings.has_prefix(line,"HEAD "): tree.sha=line[len("HEAD "):]
		case line=="":
			if tree.path!="" {
				if tree.branch!="" do repo.trees[tree.branch]=tree
				else if wd_sha(tree.sha) do append(&trees,tree)
			}
			tree={}
		}
	}
	repo.detached=trees[:]
	return true
}

WD_Origin :: struct {
	url, namespace: string,
	source: [32]byte,
	refspecs: []string,
}

WD_REF_ROOT :: "refs/heimdall/remotes/"

wd_private_ref :: proc(namespace, branch: string) -> string {
	return fmt.tprintf("%s%s",namespace,branch)
}

wd_read_refs :: proc(g: WD_Git, path: string, repo: ^WD_Repo, observed: map[string]string) -> bool {
	args := make([dynamic]string,context.temp_allocator)
	append(&args,"for-each-ref","--format=%(refname)%00%(objectname)","refs/heads")
	if repo.remote_namespace!="" do append(&args,repo.remote_namespace)
	out, code := wd_git_call(g,path,args[:])
	if code!=0 || len(out)>=BRIDGE_PROCESS_OUTPUT_LIMIT do return false
	for entry in strings.split_lines_iterator(&out) {
		line := entry
		ref := wd_split(&line,"\x00")
		if !strings.has_prefix(ref,"refs/heads/") && observed!=nil && observed[strings.trim_prefix(ref,repo.remote_namespace)]!=line do continue
		if wd_sha(line) do repo.refs[ref]=WD_Ref{line}
	}
	return true
}

wd_read_origin :: proc(g: WD_Git, path: string) -> (origin: WD_Origin, ok: bool) {
	raw, status := wd_git_call(g,path,{"config","--null","--get-all","remote.origin.url"})
	if status==1 do return {},true // no configured origin
	if status!=0 do return {},false
	raw=wd_split(&raw,"\x00")
	effective, resolved := wd_git_call(g,path,{"remote","get-url","origin"})
	if resolved!=0 do return {},false
	origin.url=wd_normalize_remote(raw)
	if origin.url=="" do return origin,true
	policy, policy_status := wd_git_call(g,path,{"config","--null","--get-all","remote.origin.fetch"})
	if (policy_status!=0 && policy_status!=1) || len(policy)>=BRIDGE_PROCESS_OUTPUT_LIMIT do return {},false
	// Use the normalized public URL plus a fingerprint of the effective
	// binding and fetch policy. Policy changes must not inherit excluded refs,
	// and neither URLs with credentials nor local transport paths are stored.
	hash.hash_string_to_buffer(.SHA256,strings.concatenate({origin.url,"\x00",raw,"\x00",effective,"\x00",policy},context.temp_allocator),origin.source[:])
	remote_key: [32]byte
	hash.hash_string_to_buffer(.SHA256,origin.url,remote_key[:])
	suffix, _ := hex.encode(remote_key[:],context.temp_allocator)
	origin.namespace=fmt.tprintf("%s%s/",WD_REF_ROOT,string(suffix))
	specs := make([dynamic]string,context.temp_allocator)
	for policy!="" do append(&specs,wd_split(&policy,"\x00"))
	origin.refspecs=specs[:]
	return origin,true
}

wd_git_working_path :: proc(directory, kind: string) -> (string,string) {
	path := directory
	provider := kind
	if provider=="" || provider=="jj" {
		dot_jj, err := filepath.join({directory,".jj"},context.temp_allocator)
		if provider=="jj" || (err==nil && os.is_dir(dot_jj)) {
			provider="jj"
			// A non-colocated jj Git backend can still supply repo
			// identity. Never classify the jj workspace as a Git branch.
			backing, join_err := filepath.join({dot_jj,"repo","store","git"},context.temp_allocator)
			if join_err==nil && os.is_dir(backing) do path=backing
		}
	}
	return path,provider
}

wd_git_common_directory :: proc(g: WD_Git, path: string) -> (string,bool) {
	out, status := wd_git_call(g,path,{"rev-parse","--git-common-dir"})
	if status!=0 do return "",false
	common := strings.trim_space(out)
	if common=="" do return "",false
	if !filepath.is_abs(common) {
		joined, err := filepath.join({path,common},context.temp_allocator)
		if err!=nil do return "",false
		common=joined
	}
	return bridge_os_real_path(common)
}

wd_read_repo :: proc(g: WD_Git, directory, configured, kind: string, known: domain.Work_Repo_Identity,
	resolved_common := "", source: Maybe(WD_Origin) = nil, use_remote := false, default_branch := "", default_sha := "", observed: map[string]string = nil, allow_head_fallback := true) -> (WD_Repo, bool) {
	destination := configured
	path, provider := wd_git_working_path(directory,kind)
	repo := WD_Repo{
		path=path, destination=destination, identity=known,
		refs=make(map[string]WD_Ref,context.temp_allocator),trees=make(map[string]WD_Tree,context.temp_allocator),
	}
	if origin, has_source := source.?; has_source && use_remote do repo.remote_namespace=origin.namespace
	if !wd_read_refs(g,path,&repo,observed) || !wd_read_worktrees(g,path,&repo) do return repo,false
	if repo.identity.provider=="" {
		origin, loaded := source.?
		if !loaded do origin,loaded=wd_read_origin(g,path)
		if !loaded do return repo,false
		repo.identity.remote_url_norm=origin.url
		if repo.identity.remote_url_norm=="" {
			roots, root_status := wd_git_call(g,path,{"rev-list","--max-parents=0","HEAD"})
			if root_status!=0 do return repo,false
			for root in strings.split_lines_iterator(&roots) {
				if wd_sha(root) && (repo.identity.root_sha=="" || root<repo.identity.root_sha) do repo.identity.root_sha=root
			}
			if repo.identity.root_sha=="" do return repo,false
		}
		repo.identity.provider="jj" if provider=="jj" else "git"
	}
	if destination=="" {
		if repo.remote_namespace!="" && default_branch!="" && default_sha!="" &&
			repo.refs[wd_private_ref(repo.remote_namespace,default_branch)].sha==default_sha {
			destination=fmt.tprintf("origin/%s",default_branch)
		} else if allow_head_fallback {
			head, status := wd_git_call(g,path,{"symbolic-ref","-q","--short","HEAD"})
			if status==0 do destination=strings.trim_space(head)
		}
	}
	repo.destination=destination
	if branch, valid := wd_destination_branch(destination); valid {
		repo.local_sha=repo.refs[fmt.tprintf("refs/heads/%s",branch)].sha
		if repo.remote_namespace!="" do repo.remote_sha=repo.refs[wd_private_ref(repo.remote_namespace,branch)].sha
	}
	if !g.degraded && repo.identity.provider=="git" {
		args := make([dynamic]string,context.temp_allocator)
		append(&args,"rev-parse")
		for sha in ([]string{repo.remote_sha,repo.local_sha}) {
			if wd_sha(sha) do append(&args,strings.concatenate({sha,"^{tree}"},context.temp_allocator))
		}
		if len(args)>1 {
			trees, code := wd_git_call(g,path,args[:])
			if code==0 {
				if repo.remote_sha!="" do repo.remote_tree=wd_split(&trees,"\n")
				if repo.local_sha!="" do repo.local_tree=wd_split(&trees,"\n")
			}
		}
	}
	repo.git_common=resolved_common
	if repo.git_common=="" do repo.git_common,_=wd_git_common_directory(g,path)
	return repo,repo.destination!="" || !allow_head_fallback
}

// Keep the persisted slot beneath the directory's pruning prefix, but only
// reuse it for the same effective binding across engine restarts.
wd_cache_scope :: proc(directory: string, repo: ^WD_Repo, origin: WD_Origin) -> string {
	digest: [32]byte
	bind_source := origin.source
	identity := strings.concatenate({directory,"\x00",repo.git_common,"\x00",repo.destination,"\x00",
		repo.identity.provider,"\x00",repo.identity.root_sha,"\x00",string(bind_source[:])},context.temp_allocator)
	hash.hash_string_to_buffer(.SHA256,identity,digest[:])
	result, _ := hex.encode(digest[:],context.temp_allocator)
	return string(result)
}

wd_directory_slot :: proc(directory: string) -> string { return fmt.tprintf("%d:%s:",len(directory),directory) }

wd_ref_slot :: proc(directory, branch, role: string, scope := "") -> string {
	// Length prefix keeps unrelated names from sharing slots (including colons).
	return fmt.tprintf("%s%d:%s%s:%s",wd_directory_slot(directory),len(branch),branch,role,scope)
}

// Explicit local refs are never shadowed by an origin branch of the same
// name. Unqualified destinations retain the scanner's existing convention.
wd_submitted_remote :: proc(repo: ^WD_Repo) -> bool {
	if strings.has_prefix(repo.destination,"refs/heads/") do return false
	return repo.identity.remote_url_norm!="" || strings.has_prefix(repo.destination,"origin/") ||
		strings.has_prefix(repo.destination,"refs/remotes/")
}

wd_scan_submission :: proc(runner: WD_Git, cache: WD_Cache, repo: ^WD_Repo, item: domain.Work_Inventory_Item,
	explicit, remote_fresh: bool, row: ^domain.Work_Observation) {
	row.submitted_event_id, row.submitted_bucket = item.submitted_event_id, "unknown"
	g := runner
	if g.run_exact!=nil do g.run=g.run_exact
	head := item.submitted_head_sha
	if !explicit || !wd_sha(head) || repo.identity.provider!="git" do return
	dest := repo.local_sha
	if wd_submitted_remote(repo) {
		if !remote_fresh do return
		dest=repo.remote_sha
	}
	if !wd_sha(dest) do return
	if head!=dest {
		// A shallow boundary can make a reachable commit look absent.
		if !repo.submitted_graph_checked {
			shallow, status := wd_git_call(g,repo.path,{"rev-parse","--is-shallow-repository"})
			repo.submitted_graph_checked=true
			repo.submitted_graph_complete=status==0 && strings.trim_space(shallow)=="false"
		}
		if !repo.submitted_graph_complete do return
		slot := wd_ref_slot(item.directory_id,item.branch,"submitted",repo.cache_scope)
		pair, hit := wd_cache_get(cache,slot,head,dest,false)
		if !hit {
			_, rc := wd_git_call(g,repo.path,{"--no-replace-objects","merge-base","--is-ancestor",head,dest})
			if rc!=0 && rc!=1 do return
			pair.match=.ancestor if rc==0 else .none
			wd_cache_set(cache,slot,head,dest,false,pair)
		}
		row.submitted_bucket="landed" if pair.match==.ancestor else "not_landed"
	} else do row.submitted_bucket="landed"
	row.submitted_dest_sha=dest
}

wd_scan_ref :: proc(runner: WD_Git, cache: WD_Cache, repo: ^WD_Repo, item: domain.Work_Inventory_Item, rejected, stale: bool) -> (domain.Work_Observation, WD_Diagnostic) {
	g := runner
	calls := 0
	g.call_count=&calls
	row := domain.Work_Observation{task_id=item.task_id,branch=item.branch,base_sha=item.base_sha,bucket="unknown",stale_base_possible=stale}
	diag := WD_Diagnostic{degraded=g.degraded}
	ref := strings.concatenate({"refs/heads/",strings.trim_prefix(item.branch,"refs/heads/")},context.temp_allocator)
	tip := repo.refs[ref]
	row.head_sha=tip.sha
	dest, tree := repo.remote_sha, repo.remote_tree
	remote_expected := repo.identity.remote_url_norm!="" || strings.has_prefix(repo.destination,"origin/") || strings.has_prefix(repo.destination,"refs/remotes/")
	if dest=="" && !remote_expected { dest=repo.local_sha; tree=repo.local_tree }
	row.dest_sha=dest
	if repo.identity.provider!="git" || tip.sha=="" do return row,diag
	wt := repo.trees[ref]
	if bridge_wd_has_merge_conflict(wt.path,tip.sha,repo.local_sha) {
		diag.dirty,diag.dirty_known=wd_git_dirty(g,wt.path)
		row.dest_sha,row.bucket,row.cause=repo.local_sha,"needs_integration","conflict"
		return row,diag
	}
	if dest=="" do return row,diag
	primary, local, local_known, ok := wd_scan_pairs(g,cache,repo,item.directory_id,ref,tip.sha,dest,tree)
	if !ok do return row,diag
	diag.ahead,diag.behind,diag.counts_known,diag.evidence=primary.ahead,primary.behind,true,primary.match
	before_status := calls
	dirty, clean_known := wd_git_dirty(g,wt.path)
	status_calls := calls-before_status
	diag.dirty,diag.dirty_known=dirty,clean_known && wt.path!=""
	if clean_known {
		d := WD_Decision{remote=primary,local=local,local_known=local_known,has_remote=repo.remote_sha!="",dirty=dirty,push_rejected=rejected || bridge_work_delivery_push_rejected(wt.path,tip.sha),no_commits=tip.sha==item.base_sha}
		if !wd_git_contained(primary) && !(local_known && wd_git_contained(local)) {
			if wd_sha(item.base_sha) && item.base_sha!=dest && !d.no_commits {
				base_rc := wd_cache_ancestor(cache,wd_ref_slot(item.directory_id,ref,"base",repo.cache_scope),g,repo.path,item.base_sha,dest)
				d.base_stale=base_rc==1
				d.base_wrong=base_rc>1
			}
			if repo.remote_namespace!="" {
				origin := wd_private_ref(repo.remote_namespace,strings.trim_prefix(ref,"refs/heads/"))
				d.pushed=repo.refs[origin].sha==tip.sha
			}
			d.push_rejected=d.push_rejected && !d.pushed
		}
		wd_delivery_bucket(d,&row)
	}
	// Compatibility Git can already spend all four calls before stats.
	// Let the background scanner fill that slot on a warm pass instead
	// of taking a fifth call now or doing any work on an HTTP read.
	diag.diffstat,diag.diffstat_retry=wd_diffstat(g,cache,
		wd_ref_slot(item.directory_id,ref,"dest",repo.cache_scope),repo.path,tip.sha,dest,calls-status_calls<4)
	return row,diag
}

// Cold tracked-branch path: one count, one two-pair merge batch,
// one diffstat, and at most one base probe in wd_scan_ref. Legacy Git and
// Git 2.38 can use two merge checks, but only when the local tip differs.
// Local counts aren't displayed and don't require another rev-list invocation.
wd_scan_pairs :: proc(g: WD_Git, cache: WD_Cache, repo: ^WD_Repo, directory, ref, head, dest, tree: string) -> (primary, local: WD_Pair, local_known, ok: bool) {
	dest_slot := wd_ref_slot(directory,ref,"dest",repo.cache_scope)
	local_slot := wd_ref_slot(directory,ref,"local",repo.cache_scope)
	hit: bool
	primary,hit=wd_cache_get(cache,dest_slot,head,dest,g.degraded)
	if !hit {
		if head==dest {
			primary.match=.ancestor
		} else {
			counts, counted := wd_git_distances(g,repo.path,head,dest)
			if !counted do return
			primary=counts
			if primary.ahead==0 do primary.match=.ancestor
		}
	}
	need_remote := !hit && !wd_git_contained(primary)
	need_local := false
	if repo.remote_sha!="" && wd_sha(repo.local_sha) && repo.local_sha!=dest && !wd_git_contained(primary) {
		if repo.local_sha==head {
			local,local_known={match=.ancestor},true
		} else {
			local,local_known=wd_cache_get(cache,local_slot,head,repo.local_sha,g.degraded)
			need_local=!local_known
		}
	}
	if g.degraded {
		if need_remote {
			match, status := wd_git_cherry_match(g,repo.path,head,dest)
			if !status do return
			primary.match=match
		}
		if need_local && !wd_git_contained(primary) {
			local.match,local_known=wd_git_cherry_match(g,repo.path,head,repo.local_sha)
		}
	} else if g.single_merge {
		// Git 2.38 has --write-tree but not --stdin. The already-needed
		// left/right counts identify ancestry, leaving room for both
		// single merges and the optional registered-base check.
		if need_remote {
			match, status := wd_git_merge_single(g,repo.path,dest,head,tree)
			if !status do return
			primary.match=match
		}
		if need_local && !wd_git_contained(primary) {
			local.match,local_known=wd_git_merge_single(g,repo.path,repo.local_sha,head,repo.local_tree)
		}
	} else if need_remote || need_local {
		requests: [2]WD_Merge_Pair
		matches: [2]WD_Match
		n := 0
		if need_remote {
			requests[n]={dest,head,tree}
			n+=1
		}
		if need_local {
			requests[n]={repo.local_sha,head,repo.local_tree}
			n+=1
		}
		if !wd_git_merge_batch(g,repo.path,requests[:n],matches[:n]) do return
		if need_remote do primary.match=matches[0]
		if need_local { local.match=matches[n-1]; local_known=true }
	}
	if !hit do wd_cache_set(cache,dest_slot,head,dest,g.degraded,primary)
	if need_local && local_known do wd_cache_set(cache,local_slot,head,repo.local_sha,g.degraded,local)
	ok=true
	return
}

WD_Orphan :: struct {
	tree: WD_Tree,
	possible_task: string,
	diag: WD_Diagnostic,
}
wd_scan_orphans :: proc(g: WD_Git, cache: WD_Cache, dir: string, repo: ^WD_Repo, claimed: map[string]bool, keep: ^map[string]bool = nil) -> ([]WD_Orphan, bool) {
	result := make([dynamic]WD_Orphan,context.temp_allocator)
	dest, tree := repo.remote_sha,repo.remote_tree
	if dest=="" { dest=repo.local_sha; tree=repo.local_tree }
	if !wd_sha(dest) || repo.identity.provider!="git" do return nil,false
	complete := true
	check := proc(g: WD_Git, cache: WD_Cache, dir: string, repo: ^WD_Repo, dest, tree: string, wt: WD_Tree, into: ^[dynamic]WD_Orphan, keep: ^map[string]bool) -> bool {
		key := wt.branch if wt.branch!="" else wt.path
		slot := wd_ref_slot(dir,key,"orphan",repo.cache_scope)
		if keep!=nil do keep[slot]=true
		pair, ok := wd_cache_pair(cache,slot,g,repo.path,wt.sha,dest,tree)
		if !ok do return false
		if wd_git_contained(pair) || pair.ahead==0 do return true
		lab := strings.trim_prefix(wt.branch,"refs/heads/heimdall/")
		task := lab if lab!=wt.branch && strings.has_prefix(lab,"task_") else ""
		append(into,WD_Orphan{wt,task,{ahead=pair.ahead,behind=pair.behind,counts_known=true,degraded=g.degraded,evidence=pair.match}})
		return true
	}
	for ref, val in repo.refs {
		if !strings.has_prefix(ref,"refs/heads/") || ref in claimed do continue
		wt := repo.trees[ref]
		wt.branch,wt.sha=ref,val.sha
		if !check(g,cache,dir,repo,dest,tree,wt,&result,keep) do complete=false
	}
	for wt in repo.detached {
		if !check(g,cache,dir,repo,dest,tree,wt,&result,keep) do complete=false
	}
	return result[:],complete
}
