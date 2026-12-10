package main

import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"
import domain "odin_test:hub/domain"

WD_Git_Run :: #type proc(user: rawptr, argv: []string, timeout: time.Duration, input: string) -> (string, int)
WD_Git :: struct {
	run, run_exact: WD_Git_Run,
	// Optional: like run, with stderr joined to the output, for commands whose
	// error text is shown to people (push, fetch, clone). See wd_git_call_errors.
	run_errors: WD_Git_Run,
	user: rawptr,
	degraded, single_merge: bool,
	call_count: ^int,
}

wd_git_process :: proc(_: rawptr, argv: []string, timeout: time.Duration, input: string) -> (string, int) {
	return wd_git_process_run(argv,timeout,input)
}

wd_git_exact_process :: proc(_: rawptr, argv: []string, timeout: time.Duration, input: string) -> (string, int) {
	// Ignore deprecated grafts as well as replacement refs. A partial
	// clone's missing objects must not cause an implicit network fetch.
	return wd_git_process_run(argv,timeout,input,exact=true)
}

// wd_git_process_errors runs Git with stderr joined to stdout, so a failed
// push or fetch says why. The process starter discards stderr; a fixed shell
// line re-joins it and Git's argv stays positional.
wd_git_process_errors :: proc(_: rawptr, argv: []string, timeout: time.Duration, input: string) -> (string, int) {
	return wd_git_process_run(argv,timeout,input,join_stderr=true)
}

wd_git_process_run :: proc(argv: []string, timeout: time.Duration, input: string, exact := false, join_stderr := false) -> (string, int) {
	git := bridge_runtime_find_on_path("git")
	defer delete(git)
	if git=="" do return "",-1
	args := make([dynamic]string,context.temp_allocator)
	if join_stderr do append(&args,"/bin/sh","-c",`exec 2>&1; exec "$@"`,"sh")
	append(&args,git)
	for setting in ([]string{
		"core.hooksPath=/dev/null", "core.fsmonitor=false", "protocol.ext.allow=never",
		"gc.auto=0", "maintenance.auto=false", "submodule.recurse=false", "fetch.recurseSubmodules=false",
	}) {
		append(&args,"-c",setting)
	}
	append(&args,..argv[1:])
	cwd, err := os.get_working_directory(context.temp_allocator)
	if err!=nil do return "",-1
	in_file, input_dir, ok := wd_git_input(input)
	if !ok do return "",-1
	defer wd_git_input_close(in_file,input_dir)
	env := make([dynamic]string,context.temp_allocator)
	append(&env,"LC_ALL=C","GIT_TERMINAL_PROMPT=0","GIT_OPTIONAL_LOCKS=0")
	if exact do append(&env,"GIT_GRAFT_FILE=/dev/null","GIT_NO_REPLACE_OBJECTS=1","GIT_NO_LAZY_FETCH=1")
	result := bridge_app_exec(args[:],{
		cwd=cwd,stdin=in_file,
		env=bridge_app_env(env[:]),
		timeout=timeout,output_limit=BRIDGE_PROCESS_OUTPUT_LIMIT,
	})
	return result.output,result.exit_code if result.end==.Exited else -1
}

// Merge-tree batches fit in PIPE_BUF. A larger ref transaction uses an
// exclusive temporary directory instead of blocking a pre-spawn pipe write.
wd_git_input :: proc(input: string) -> (^os.File, string, bool) {
	if input=="" do return nil,"",true
	if len(input)>512 {
		parent, temp_err := os.temp_directory(context.temp_allocator)
		if temp_err!=nil do return nil,"",false
		dir, dir_err := os.make_directory_temp(parent,"ham-wd-input-*",context.temp_allocator)
		if dir_err!=nil do return nil,"",false
		name, join_err := filepath.join({dir,"stdin"},context.temp_allocator)
		if join_err==nil && os.write_entire_file_from_string(name,input)==nil {
			file, open_err := os.open(name)
			if open_err==nil do return file,dir,true
		}
		_=os.remove_all(dir)
		return nil,"",false
	}
	reader, writer, err := os.pipe()
	if err!=nil do return nil,"",false
	n, wrote := os.write(writer,transmute([]byte)input)
	_ = os.close(writer)
	if wrote!=nil || n!=len(input) {
		_ = os.close(reader)
		return nil,"",false
	}
	return reader,"",true
}

wd_git_input_close :: proc(file: ^os.File, dir: string) {
	if file!=nil do os.close(file)
	if dir!="" do _=os.remove_all(dir)
}

wd_git_call :: proc(g: WD_Git, path: string, args: []string, timeout := 15*time.Second, input := "") -> (string, int) {
	argv := make([dynamic]string,0,len(args)+3,context.temp_allocator)
	append(&argv,"git","-C",path)
	append(&argv,..args)
	if g.call_count!=nil do g.call_count^+=1
	return g.run(g.user,argv[:],timeout,input)
}

// wd_git_call_errors is wd_git_call with Git's error text in the output when
// the runner supports it (g.run_errors); otherwise the same as wd_git_call.
wd_git_call_errors :: proc(g: WD_Git, path: string, args: []string, timeout := 15*time.Second, input := "") -> (string, int) {
	if g.run_errors==nil do return wd_git_call(g,path,args,timeout,input)
	gg := g
	gg.run = g.run_errors
	return wd_git_call(gg,path,args,timeout,input)
}

wd_split :: proc(input: ^string, delimiter: string) -> string {
	value, _ := strings.split_iterator(input,delimiter)
	return value
}

wd_git_at_least :: proc(version: string, major_min, minor_min: int) -> bool {
	iter := strings.trim_prefix(strings.trim_space(version),"git version ")
	major, ok1 := strconv.parse_int(wd_split(&iter,"."))
	minor, ok2 := strconv.parse_int(wd_split(&iter,"."))
	return ok1 && ok2 && (major>major_min || (major==major_min && minor>=minor_min))
}

wd_git_supports_merge_tree :: proc(version: string) -> bool { return wd_git_at_least(version,2,38) }

wd_git_merge_single :: proc(g: WD_Git, path, dest, head, tree: string) -> (WD_Match, bool) {
	if !wd_sha(tree) do return .none,false
	out, status := wd_git_call(g,path,{"merge-tree","--write-tree","--no-messages",dest,head})
	first := wd_split(&out,"\n")
	if !wd_sha(first) || (status!=0 && status!=1) do return .none,false
	if status==1 do return .conflict,true
	return .tree if first==tree else .none,true
}

wd_sha :: proc(sha: string) -> bool {
	if len(sha)!=40 && len(sha)!=64 do return false
	for b in transmute([]byte)sha {
		if !(b>='0' && b<='9') && !(b>='a' && b<='f') do return false
	}
	return true
}

WD_Match :: enum { none, ancestor, tree, patch, conflict }
WD_Pair :: struct {
	match: WD_Match,
	ahead, behind: int,
}

wd_git_pair :: proc(g: WD_Git, path, head, dest, tree: string) -> (WD_Pair, bool) {
	dest_tree := tree
	if !wd_sha(head) || !wd_sha(dest) do return {},false
	if head==dest do return {match=.ancestor},true
	_, ancestor := wd_git_call(g,path,{"merge-base","--is-ancestor",head,dest})
	if ancestor!=0 && ancestor!=1 do return {},false
	pair, counted := wd_git_distances(g,path,head,dest)
	if !counted do return {},false
	if ancestor==0 {
		pair.match=.ancestor
		return pair,true
	}
	if g.degraded {
		match, status := wd_git_cherry_match(g,path,head,dest)
		pair.match=match
		return pair,status
	}
	if dest_tree=="" {
		out, status := wd_git_call(g,path,{"rev-parse",strings.concatenate({dest,"^{tree}"},context.temp_allocator)})
		dest_tree=strings.trim_space(out)
		if status!=0 do return {},false
	}
	match, merged := wd_git_merge_single(g,path,dest,head,dest_tree)
	pair.match=match
	return pair,merged
}

wd_git_contained :: proc(pair: WD_Pair) -> bool {
	return pair.match==.ancestor || pair.match==.tree || pair.match==.patch
}

// Dirty count uses NUL separators, not lines. Renames have one extra pathname
// record. A truncated or malformed result is unknown, never a partial count.
wd_git_dirty :: proc(g: WD_Git, path: string) -> (int, bool) {
	if path=="" do return 0,true
	args: []string = {"-c","core.untrackedCache=true","status","--porcelain=v2","-z","--untracked-files=all"}
	when ODIN_OS == .Darwin || ODIN_OS == .Windows {
		if !g.degraded {
			args={"-c","core.fsmonitor=true","-c","core.untrackedCache=true","status","--porcelain=v2","-z","--untracked-files=all"}
		}
	}
	out, code := wd_git_call(g,path,args)
	if code!=0 || (len(out)>0 && out[len(out)-1]!=0) do return 0,false
	count := 0
	for len(out)>0 {
		record := wd_split(&out,"\x00")
		if len(record)<2 || record[1]!=' ' do return 0,false
		switch record[0] {
		case '1','u','?': count+=1
		case '2':
			if len(out)==0 || wd_split(&out,"\x00")=="" do return 0,false
			count+=1
		case: return 0,false
		}
	}
	return count,true
}

WD_Decision :: struct {
	remote, local: WD_Pair,
	local_known, has_remote: bool,
	push_rejected, pushed, base_stale, base_wrong, no_commits: bool,
	dirty: int,
}

wd_delivery_bucket :: proc(d: WD_Decision, row: ^domain.Work_Observation) {
	row.cause=""
	row.landed_local=false
	contained := wd_git_contained(d.remote)
	local_only := !contained && d.has_remote && d.local_known && wd_git_contained(d.local)
	if !contained && !local_only && !d.no_commits {
		switch {
		case d.remote.match==.conflict: row.cause="conflict"
		case d.push_rejected: row.cause="push_rejected"
		case d.base_wrong: row.cause="wrong_base"
		case d.base_stale: row.cause="stale_base"
		case d.remote.ahead>0 && d.remote.behind>0: row.cause="diverged"
		}
	}
	switch {
	case row.cause!="": row.bucket="needs_integration"
	case d.dirty>0: row.bucket="uncommitted"
	case d.no_commits: row.bucket="no_work"
	case contained: row.bucket="landed"
	case local_only: row.bucket="not_landed"; row.landed_local=true
	case d.has_remote && d.pushed: row.bucket="not_landed"
	case: row.bucket="unpushed"
	}
}

WD_Merge_Pair :: struct { dest, head, tree: string }

// The stdin protocol gives each merge its own status and a NUL-terminated
// name-only block. Never interpret the process exit status as a pair status.
wd_git_merge_batch :: proc(g: WD_Git, path: string, requests: []WD_Merge_Pair, matches: []WD_Match) -> bool {
	input := strings.builder_make(context.temp_allocator)
	for pair in requests {
		if !wd_sha(pair.dest) || !wd_sha(pair.head) || !wd_sha(pair.tree) do return false
		strings.write_string(&input,pair.dest)
		strings.write_byte(&input,' ')
		strings.write_string(&input,pair.head)
		strings.write_byte(&input,'\n')
	}
	out, exit := wd_git_call(g,path,{"merge-tree","--write-tree","--stdin","-z","--no-messages","--name-only"},input=strings.to_string(input))
	if exit!=0 do return false
	for pair, i in requests {
		status, status_ok := strings.split_iterator(&out,"\x00")
		tree, tree_ok := strings.split_iterator(&out,"\x00")
		if !status_ok || !tree_ok || (status!="0" && status!="1") || !wd_sha(tree) do return false
		terminated := false
		for item in strings.split_iterator(&out,"\x00") {
			if item=="" { terminated=true; break }
		}
		if !terminated do return false
		if status=="0" do matches[i]=.conflict
		else if tree==pair.tree do matches[i]=.tree
	}
	return out==""
}

wd_git_distances :: proc(g: WD_Git, path, head, dest: string) -> (WD_Pair, bool) {
	out, code := wd_git_call(g,path,{"rev-list","--left-right","--count",strings.concatenate({dest,"...",head},context.temp_allocator)})
	if code!=0 do return {},false
	fields := strings.fields(out,context.temp_allocator)
	if len(fields)!=2 do return {},false
	behind, b := strconv.parse_int(fields[0])
	ahead, a := strconv.parse_int(fields[1])
	if !a || !b || ahead<0 || behind<0 do return {},false
	return {ahead=ahead,behind=behind},true
}

wd_git_cherry_match :: proc(g: WD_Git, path, head, dest: string) -> (WD_Match, bool) {
	out, status := wd_git_call(g,path,{"cherry",dest,head})
	if status!=0 do return .none,false
	any := false
	for line in strings.split_lines_iterator(&out) {
		if line=="" do continue
		if !strings.has_prefix(line,"- ") do return .none,true
		any=true
	}
	return .patch if any else .ancestor,true
}
