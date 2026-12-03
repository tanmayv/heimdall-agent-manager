package main

import "core:strconv"
import "core:strings"
import domain "odin_test:hub/domain"

wd_diffstat_parse :: proc(output: string) -> Maybe(domain.Work_Detail_Diffstat) {
	stats: domain.Work_Detail_Diffstat
	remaining := output
	for len(remaining)>0 {
		end := strings.index_byte(remaining,0)
		if stats.files==domain.WORK_DETAILS_FILE_LIMIT {
			stats.truncated=true
			break
		}
		if end<0 do return nil
		record := remaining[:end]
		remaining=remaining[end+1:]
		first := strings.index_byte(record,'\t')
		if first<0 do return nil
		second := strings.index_byte(record[first+1:],'\t')
		if second<0 do return nil
		ins, del := record[:first],record[first+1:first+1+second]
		if ins!="-" || del!="-" {
			a, a_ok := strconv.parse_int(ins)
			d, d_ok := strconv.parse_int(del)
			if !a_ok || !d_ok || a<0 || d<0 || a>max(int)-stats.insertions || d>max(int)-stats.deletions do return nil
			stats.insertions+=a
			stats.deletions+=d
		}
		stats.files+=1
	}
	return stats
}

WD_Diffstat_Retry :: enum { none, budget, transient }

wd_diffstat :: proc(g: WD_Git, cache: WD_Cache, slot, path, head, dest: string, allow_git: bool) -> (Maybe(domain.Work_Detail_Diffstat), WD_Diffstat_Retry) {
	if head==dest do return domain.Work_Detail_Diffstat{},.none
	if stats, hit := wd_cache_diffstat_get(cache,slot,head,dest); hit do return stats,.none
	if !allow_git do return nil,.budget
	pair := strings.concatenate({dest,"...",head},context.temp_allocator)
	out, rc := wd_git_call(g,path,{"diff","--numstat","-z","--no-renames","--no-ext-diff","--no-textconv",pair,"--"})
	// Nonzero exits and incomplete output don't say anything about the
	// pair. Cache only verified stats and let the background scanner retry.
	if rc!=0 do return nil,.transient
	stats, known := wd_diffstat_parse(out).?
	if !known do return nil,.transient
	wd_cache_diffstat_set(cache,slot,head,dest,stats)
	return stats,.none
}
