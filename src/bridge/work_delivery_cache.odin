package main

import "core:c"
import "core:fmt"
import "core:strings"
import "core:strconv"
import domain "odin_test:hub/domain"

WD_Cache :: struct { db: Task_Chain_Search_SQLite }

// One current pair per tracked or orphan branch and destination role. Replacing
// a pair does not retain history; a removed branch releases its slots.
WD_CACHE_SCHEMA :: `
CREATE TABLE IF NOT EXISTS wd_pairs (
  slot TEXT PRIMARY KEY, head TEXT NOT NULL, dest TEXT NOT NULL,
  legacy INTEGER NOT NULL, evidence INTEGER NOT NULL, ahead INTEGER NOT NULL, behind INTEGER NOT NULL
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS wd_diffstats (
  slot TEXT PRIMARY KEY, head TEXT NOT NULL, dest TEXT NOT NULL, files INTEGER NOT NULL,
  insertions INTEGER NOT NULL, deletions INTEGER NOT NULL, truncated INTEGER NOT NULL
) WITHOUT ROWID;
CREATE TRIGGER IF NOT EXISTS wd_pairs_delete_diffstat AFTER DELETE ON wd_pairs
BEGIN DELETE FROM wd_diffstats WHERE slot=old.slot; END;
CREATE TABLE IF NOT EXISTS wd_remote_namespaces (
  clone TEXT NOT NULL, namespace TEXT NOT NULL, seen_ms INTEGER NOT NULL,
  PRIMARY KEY (clone, namespace)
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS wd_remote_namespace_age ON wd_remote_namespaces(clone, seen_ms);
`

wd_cache_open :: proc(path: string) -> WD_Cache {
	cache: WD_Cache
	name := strings.clone_to_cstring(path,context.temp_allocator)
	if sqlite3_open(name,&cache.db)!=TASK_CHAIN_SEARCH_SQLITE_OK ||
		sqlite3_exec(cache.db,WD_CACHE_SCHEMA,nil,nil,nil)!=TASK_CHAIN_SEARCH_SQLITE_OK {
		wd_cache_close(&cache)
	}
	return cache
}

wd_cache_close :: proc(cache: ^WD_Cache) {
	if cache.db!=nil do _=sqlite3_close(cache.db)
	cache.db=nil
}

wd_cache_stmt :: proc(cache: WD_Cache, sql: cstring) -> Task_Chain_Search_Stmt {
	if cache.db==nil do return nil
	stmt: Task_Chain_Search_Stmt
	if sqlite3_prepare_v2(cache.db,sql,-1,&stmt,nil)!=TASK_CHAIN_SEARCH_SQLITE_OK do return nil
	return stmt
}

wd_cache_get :: proc(cache: WD_Cache, slot, head, dest: string, degraded: bool) -> (WD_Pair, bool) {
	stmt := wd_cache_stmt(cache,`SELECT evidence,ahead,behind FROM wd_pairs
	WHERE slot=?1 AND head=?2 AND dest=?3 AND legacy=?4`)
	if stmt!=nil {
		defer sqlite3_finalize(stmt)
		if task_chain_search_bind_text(stmt,1,slot) && task_chain_search_bind_text(stmt,2,head) &&
			task_chain_search_bind_text(stmt,3,dest) && sqlite3_bind_int(stmt,4,c.int(degraded))==0 {
			if sqlite3_step(stmt)==TASK_CHAIN_SEARCH_SQLITE_ROW {
				e, ok1 := wd_cache_int(stmt,0)
				a, ok2 := wd_cache_int(stmt,1)
				b, ok3 := wd_cache_int(stmt,2)
				if ok1 && ok2 && ok3 && e>=0 && e<=int(WD_Match.conflict) && a>=0 && b>=0 {
					return {WD_Match(e),a,b},true
				}
			}
		}
	}
	return {},false
}

wd_cache_set :: proc(cache: WD_Cache, slot, head, dest: string, degraded: bool, pair: WD_Pair) {
	stmt := wd_cache_stmt(cache,`INSERT INTO wd_pairs(slot,head,dest,legacy,evidence,ahead,behind)
	VALUES(?,?,?,?,?,?,?) ON CONFLICT(slot) DO UPDATE SET
	head=excluded.head,dest=excluded.dest,legacy=excluded.legacy,evidence=excluded.evidence,ahead=excluded.ahead,behind=excluded.behind`)
	if stmt!=nil {
		defer sqlite3_finalize(stmt)
		if task_chain_search_bind_text(stmt,1,slot) && task_chain_search_bind_text(stmt,2,head) &&
			task_chain_search_bind_text(stmt,3,dest) && sqlite3_bind_int(stmt,4,c.int(degraded))==0 &&
			sqlite3_bind_int(stmt,5,c.int(pair.match))==0 &&
			sqlite3_bind_int(stmt,6,c.int(pair.ahead))==0 && sqlite3_bind_int(stmt,7,c.int(pair.behind))==0 {
			_=sqlite3_step(stmt)
		}
	}
}

wd_cache_pair :: proc(cache: WD_Cache, slot: string, g: WD_Git, path, head, dest, dest_tree: string) -> (WD_Pair, bool) {
	if pair, hit := wd_cache_get(cache,slot,head,dest,g.degraded); hit do return pair,true
	pair, ok := wd_git_pair(g,path,head,dest,dest_tree)
	if ok do wd_cache_set(cache,slot,head,dest,g.degraded,pair)
	return pair,ok
}

wd_cache_ancestor :: proc(cache: WD_Cache, slot: string, g: WD_Git, path, head, dest: string) -> int {
	if head==dest do return 0
	if pair, hit := wd_cache_get(cache,slot,head,dest,false); hit do return 0 if pair.match==.ancestor else 1
	_, code := wd_git_call(g,path,{"merge-base","--is-ancestor",head,dest})
	if code==0 || code==1 do wd_cache_set(cache,slot,head,dest,false,{match=.ancestor if code==0 else .none})
	return code
}

wd_cache_int :: proc(stmt: Task_Chain_Search_Stmt, column: c.int) -> (int, bool) {
	v := sqlite3_column_int64(stmt,column)
	return int(v),v>=0 && v<=i64(max(int))
}

// Read only the directory's slot range, then remove inactive keys. Keep
// negative orphan results too, so unchanged landed refs never repeat Git work.
wd_cache_prune :: proc(cache: WD_Cache, directory: string, keep: map[string]bool) {
	prefix := wd_directory_slot(directory)
	high := strings.concatenate({prefix[:len(prefix)-1],";"},context.temp_allocator)
	stmt := wd_cache_stmt(cache,"SELECT slot FROM wd_pairs WHERE slot>=? AND slot<?")
	if stmt==nil do return
	expired := make([dynamic]string,context.temp_allocator)
	if task_chain_search_bind_text(stmt,1,prefix) && task_chain_search_bind_text(stmt,2,high) {
		for sqlite3_step(stmt)==TASK_CHAIN_SEARCH_SQLITE_ROW {
			slot := string(sqlite3_column_text(stmt,0))
			if !(slot in keep) do append(&expired,strings.clone(slot,context.temp_allocator))
		}
	}
	sqlite3_finalize(stmt)
	if len(expired)==0 do return
	del := wd_cache_stmt(cache,"DELETE FROM wd_pairs WHERE slot=?")
	if del==nil do return
	defer sqlite3_finalize(del)
	for slot, i in expired {
		if i>0 do _=sqlite3_reset(del)
		if task_chain_search_bind_text(del,1,slot) do _=sqlite3_step(del)
	}
}

wd_cache_prune_disconnected :: proc(cache: WD_Cache, dirs: map[string]^WD_Directory) {
	stmt := wd_cache_stmt(cache,"SELECT slot FROM wd_pairs")
	if stmt==nil do return
	expired := make(map[string]bool,context.temp_allocator)
	for sqlite3_step(stmt)==TASK_CHAIN_SEARCH_SQLITE_ROW {
		slot := string(sqlite3_column_text(stmt,0))
		n := strings.index_byte(slot,':')
		if n<=0 do continue
		size, ok := strconv.parse_int(slot[:n])
		if !ok || size<0 || size>=len(slot)-n-1 do continue
		id := slot[n+1:n+1+size]
		if !(id in dirs) && !(id in expired) do expired[strings.clone(id,context.temp_allocator)]=true
	}
	sqlite3_finalize(stmt)
	for id in expired do wd_cache_prune(cache,id,nil)
}

wd_cache_namespace_touch :: proc(cache: WD_Cache, common, namespace: string, now: i64) {
	stmt := wd_cache_stmt(cache,`INSERT INTO wd_remote_namespaces(clone,namespace,seen_ms) VALUES(?,?,?)
	ON CONFLICT(clone,namespace) DO UPDATE SET seen_ms=MAX(seen_ms,excluded.seen_ms)`)
	if stmt==nil do return
	defer sqlite3_finalize(stmt)
	if task_chain_search_bind_text(stmt,1,common) && task_chain_search_bind_text(stmt,2,namespace) &&
		task_chain_search_bind_text(stmt,3,fmt.tprintf("%d",now)) { _=sqlite3_step(stmt) }
}

wd_cache_namespaces_expired :: proc(cache: WD_Cache, common, current: string, cutoff: i64) -> map[string]bool {
	scopes := make(map[string]bool,context.temp_allocator)
	stmt := wd_cache_stmt(cache,`SELECT namespace FROM wd_remote_namespaces WHERE clone=? AND seen_ms<=? AND namespace!=?`)
	if stmt==nil do return scopes
	defer sqlite3_finalize(stmt)
	if task_chain_search_bind_text(stmt,1,common) && task_chain_search_bind_text(stmt,2,fmt.tprintf("%d",cutoff)) &&
		task_chain_search_bind_text(stmt,3,current) {
		for sqlite3_step(stmt)==TASK_CHAIN_SEARCH_SQLITE_ROW {
			scope := string(sqlite3_column_text(stmt,0))
			scopes[strings.clone(scope,context.temp_allocator)]=true
		}
	}
	return scopes
}

wd_cache_namespace_forget :: proc(cache: WD_Cache, common, namespace: string) {
	stmt := wd_cache_stmt(cache,`DELETE FROM wd_remote_namespaces WHERE clone=? AND namespace=?`)
	if stmt==nil do return
	defer sqlite3_finalize(stmt)
	if task_chain_search_bind_text(stmt,1,common) && task_chain_search_bind_text(stmt,2,namespace) do _=sqlite3_step(stmt)
}

wd_cache_diffstat_get :: proc(cache: WD_Cache, slot, head, dest: string) -> (Maybe(domain.Work_Detail_Diffstat), bool) {
	stmt := wd_cache_stmt(cache,`SELECT files,insertions,deletions,truncated FROM wd_diffstats
	WHERE slot=?1 AND head=?2 AND dest=?3`)
	if stmt==nil do return nil,false
	defer sqlite3_finalize(stmt)
	if !task_chain_search_bind_text(stmt,1,slot) || !task_chain_search_bind_text(stmt,2,head) ||
		!task_chain_search_bind_text(stmt,3,dest) || sqlite3_step(stmt)!=TASK_CHAIN_SEARCH_SQLITE_ROW { return nil,false }
	files, known := wd_cache_int(stmt,0)
	if !known do return nil,true
	ins, a_ok := wd_cache_int(stmt,1)
	del, d_ok := wd_cache_int(stmt,2)
	if !a_ok || !d_ok || files>domain.WORK_DETAILS_FILE_LIMIT do return nil,false
	return domain.Work_Detail_Diffstat{files,ins,del,sqlite3_column_int64(stmt,3)!=0},true
}

wd_cache_diffstat_set :: proc(cache: WD_Cache, slot, head, dest: string, stats: Maybe(domain.Work_Detail_Diffstat)) {
	// Only retain stats for live pair slots so pruning remains O(tracked refs).
	stmt := wd_cache_stmt(cache,`INSERT OR REPLACE INTO wd_diffstats
	SELECT ?1,?2,?3,?4,?5,?6,?7 WHERE EXISTS (SELECT 1 FROM wd_pairs WHERE slot=?1)`)
	if stmt==nil do return
	defer sqlite3_finalize(stmt)
	if !task_chain_search_bind_text(stmt,1,slot) || !task_chain_search_bind_text(stmt,2,head) ||
		!task_chain_search_bind_text(stmt,3,dest) { return }
	files, ins, del: i64
	truncated: bool
	if val, valid := stats.?; valid {
		files,ins,del,truncated=i64(val.files),i64(val.insertions),i64(val.deletions),val.truncated
	} else do files=-1
	if sqlite3_bind_int64(stmt,4,files)==0 && sqlite3_bind_int64(stmt,5,ins)==0 &&
		sqlite3_bind_int64(stmt,6,del)==0 && sqlite3_bind_int(stmt,7,c.int(truncated))==0 { _=sqlite3_step(stmt) }
}
