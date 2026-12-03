package main

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

WD_Fetch :: struct {
	next, fetched_at, attempts: i64,
	failed, verified: bool,
	origin: [32]byte,
	common: string,
	observed: map[string]string, // origin tracking branch suffix -> witnessed OID
	users: int,
}

wd_fetch_tick :: proc(f: ^WD_Fetch, g: WD_Git, path: string, now, utc_ms, interval: i64, output: ^string = nil) -> bool {
	if now<f.next do return false
	f.next=now+interval
	f.attempts+=1
	args: []string = {"fetch","--no-recurse-submodules","--no-auto-gc","origin"}
	if g.fetch_porcelain do args={"fetch","--porcelain","--verbose","--no-recurse-submodules","--no-auto-gc","origin"}
	out, status := wd_git_call(g,path,args,30*time.Second)
	f.failed=status!=0
	if !f.failed do f.fetched_at=utc_ms
	if output!=nil do output^=out
	return true
}

wd_fetch_clear_evidence :: proc(f: ^WD_Fetch) {
	for branch, oid in f.observed { delete(branch); delete(oid) }
	delete(f.observed)
	f.observed=nil
}

// Use per-invocation local ref receipts when Git supports them. Older Git
// records fetched source branches in this worktree's FETCH_HEAD. Its claims
// can attest the ordinary same-name origin tracking ref, and only when the
// scanned ref still matches the fetched OID.
wd_fetch_evidence :: proc(f: ^WD_Fetch, g: WD_Git, path: string, origin: WD_Origin, output: string) {
	wd_fetch_clear_evidence(f)
	receipts := output
	if !g.fetch_porcelain {
		head, status := wd_git_call(g,path,{"rev-parse","--git-path","FETCH_HEAD"})
		if status!=0 do return
		fetch_head := strings.trim_space(head)
		if !filepath.is_abs(fetch_head) {
			joined, err := filepath.join({path,fetch_head},context.temp_allocator)
			if err!=nil do return
			fetch_head=joined
		}
		file, err := os.open(fetch_head)
		if err!=nil do return
		defer os.close(file)
		buffer := make([]byte,BRIDGE_PROCESS_OUTPUT_LIMIT+1,context.temp_allocator)
		n := 0
		for n<len(buffer) {
			read, failure := os.read(file,buffer[n:])
			n+=read
			if failure!=nil && failure!=.EOF do return
			if read==0 || failure==.EOF do break
		}
		if n>=len(buffer) do return
		receipts=string(buffer[:n])
	}
	for line in strings.split_lines_iterator(&receipts) {
		row := line
		branch, oid: string
		if g.fetch_porcelain {
			if len(row)<3 || row[1]!=' ' do continue
			flag := row[0]
			if flag!='*' && flag!='=' && flag!='+' && flag!=' ' do continue
			row=row[2:]
			_ = wd_split(&row," ") // previous OID
			oid=wd_split(&row," ")
			branch=strings.trim_prefix(row,"refs/remotes/origin/")
			if branch==row do continue
		} else {
			oid=wd_split(&row,"\t")
			_ = wd_split(&row,"\t")
			const_prefix :: "branch '"
			if !strings.has_prefix(row,const_prefix) do continue
			row=row[len(const_prefix):]
			split := strings.index(row,"' of ")
			if split<=0 || !wd_fetch_same_endpoint(origin.effective,row[split+5:]) do continue
			branch=row[:split]
		}
		if branch=="" || strings.contains_any(branch," \t\r\n") || !wd_sha(oid) do continue
		if f.observed==nil do f.observed=make(map[string]string)
		if old, present := f.observed[branch]; present {
			// Ambiguous duplicate receipts cannot attest a destination.
			if old!=oid { delete(old); f.observed[branch]="" }
			continue
		}
		f.observed[strings.clone(branch)]=strings.clone(oid)
	}
}

wd_fetch_same_endpoint :: proc(before, receipt: string) -> bool {
	if before=="" || receipt=="" do return false
	if a:=wd_normalize_remote(before); a!="" do return a==wd_normalize_remote(receipt)
	// Git may omit file:// and the trailing .git when printing FETCH_HEAD.
	clean :: proc(value: string) -> string {
		return strings.trim_suffix(strings.trim_right(strings.trim_prefix(value,"file://"),"/"),".git")
	}
	return clean(before)==clean(receipt)
}
