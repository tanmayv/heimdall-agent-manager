package main

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import vault "odin_test:lib/vault"

@(test)
recall_completion_round_trip_compacts_and_restores :: proc(t: ^testing.T) {
	conn, opened, _ := sqlite.open(":memory:")
	if !testing.expect(t,opened) do return
	defer sqlite.close(&conn)
	migrated, migration_err := sqlite.run_migrations(&conn)
	if !testing.expect(t,migrated,migration_err.message) do return
	impl: sqlite.Taskchain_Repo_SQLite
	repo := sqlite.new_taskchain_repository(&impl,&conn)
	index, index_ok := task_chain_search_index_open()
	if !testing.expect(t,index_ok) do return
	defer task_chain_search_index_close(&index)
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	recovered := test_keyring_two_epochs(TEST_ENC_VAULT_KEY,TEST_VAULT_KEY_HEX)
	defer vault.keyring_wipe(&recovered)
	seal :: proc(text: string, kr: ^vault.Vault_Keyring) -> string {
		s, _ := vault.seal_string(text,kr,context.temp_allocator)
		return s
	}
	decision := seal("Use zirconium revision checkpoints", &kr)
	duplicate := seal(" use  ZIRCONIUM revision checkpoints ", &kr)
	dead := seal("Avoid cobalt shared scratch directory", &kr)
	comment := seal(strings.repeat("indium cold-only noise ",320,context.temp_allocator), &kr)
	outcome := seal("Quartz completion accepted", &kr)
	other_owner := seal("platinum another owner", &kr)
	for q in ([]string{
		`INSERT INTO task_chains(chain_id,owner_user_id,title,created_at,updated_at)
		VALUES('chain_compact','owner','Compact','1','1'),('chain_other','other','Other','1','1');`,
		`INSERT INTO tasks(task_id,chain_id,owner_user_id,title,state,created_at,updated_at)
		VALUES('task_compact','chain_compact','owner','Legacy title','done','1','1'),
		('task_other','chain_other','other','Legacy title','done','1','1');`,
		fmt.tprintf(`INSERT INTO task_attempt_facets(task_id,attempt_no,chain_id,owner_user_id,kind,body_json,writer,written_at)
		VALUES('task_compact',1,'chain_compact','owner','handoff','{{"decisions":["%s","%s"],"dead_ends":["%s"]}}','agent','1'),
		('task_other',1,'chain_other','other','handoff','{{"decisions":["%s"]}}','agent','1');`,decision,duplicate,dead,other_owner),
		fmt.tprintf(`INSERT INTO task_comments(comment_id,task_id,chain_id,owner_user_id,body,created_at,updated_at)
		VALUES('comment_raw','task_compact','chain_compact','owner','%s','1','1');`,comment),
		`UPDATE task_chains SET work_project_id='proj_compact' WHERE chain_id='chain_compact';`,
		`INSERT INTO task_chain_directories(directory_id,chain_id,owner_user_id,path,bridge_id,vcs_kind,created_at,updated_at)
		VALUES('dir_compact','chain_compact','owner','/fixture/repo','bridge','git','1','1');`,
		`UPDATE tasks SET attempt_no=1 WHERE task_id='task_compact';`,
		`INSERT INTO task_attempt_facets(task_id,attempt_no,chain_id,owner_user_id,kind,body_json,writer,written_at)
		VALUES('task_compact',1,'chain_compact','owner','vcs','{"kind":"git","dirty":false,"files":[],"head":"0123456789012345678901234567890123456789","branch":"heimdall/task_compact","workdir":"/fixture/repo/.heimdall/worktrees/task_compact"}','bridge','1');`,
		fmt.tprintf(`UPDATE task_chains SET status='completed',completed_at='2',completion_summary='%s' WHERE chain_id='chain_compact';`,outcome),
	}) {
		if !testing.expect(t,sqlite.exec(&conn,q),q[:min(len(q),80)]) do return
	}
	apply :: proc(t: ^testing.T, repo: ^iface.Taskchain_Repository, index: ^Task_Chain_Search_Index, kr: ^vault.Vault_Keyring) -> bool {
		for {
			page, err := iface.taskchain_recall_feed_page(repo,"owner",index.recall_revision,100)
			if !testing.expect(t,err.code == .None,err.message) || !testing.expect(t,recall_feed_apply_page(index,page,"owner",kr)) do return false
			if !page.has_more do return true
		}
	}
	if !apply(t,&repo,&index,&kr) do return
	search :: proc(t: ^testing.T,index: ^Task_Chain_Search_Index, term: string, archived := false) -> int {
		hits, ok := task_chain_search_index_query_filtered(index,term,{owner="owner",include_archived=archived},20)
		testing.expect(t,ok)
		defer task_chain_search_hits_destroy(hits)
		return len(hits)
	}
	testing.expect_value(t,search(t,&index,"indium"),1)
	usage :: proc(index: ^Task_Chain_Search_Index) -> i64 {
		stmt: Task_Chain_Search_Stmt
		if sqlite3_prepare_v2(index.db,"SELECT COALESCE(sum(length(CAST(title||description AS BLOB))),0) FROM task_chain_search_docs;",-1,&stmt,nil) != TASK_CHAIN_SEARCH_SQLITE_OK do return -1
		defer sqlite3_finalize(stmt)
		if sqlite3_step(stmt) != TASK_CHAIN_SEARCH_SQLITE_ROW do return -1
		return sqlite3_column_int64(stmt,0)
	}
	hot := usage(&index)
	sources, source_err := repo.recall_completion_pending(repo.ctx,"owner","bridge",0)
	if !testing.expect(t, source_err.code == .None && len(sources)==1,source_err.message) do return
	source := sources[0]
	testing.expect_value(t,source.project_id,"proj_compact")
	if !testing.expect(t,len(source.commits)==1 && source.commits[0].directory=="/fixture/repo") do return
	fake_git :: proc(_: rawptr, args: []string, _: time.Duration, _: string) -> (string,int) {
		if len(args)>5 && args[2]=="/fixture/repo" && args[3]=="diff-tree" && args[len(args)-2]=="0123456789012345678901234567890123456789" {
			// Match production: bridge_app_exec returns temp-allocated output.
			return strings.clone("src/checkpoint.odin\x00", context.temp_allocator),0
		}
		return "",1
	}
	files := recall_completion_files(source.commits,{run=fake_git})
	built, ok := recall_completion_build(&index,"owner",source,files,&kr)
	if !testing.expect(t,ok) do return
	testing.expect_value(t,len(built.proposals),2)
	unrelated := seal("unrelated fixture memory",&kr)
	for i in 0..<64 {
		sealed_body := seal("different memory with old access unavailable",&recovered) if i==0 else unrelated
		if !testing.expect(t,sqlite.exec(&conn,fmt.tprintf(`INSERT INTO memories(memory_id,owner_user_id,project_ids,status,title,body,created_at,updated_at)
		  VALUES('mem_a%03d','owner','["proj_compact"]','pending','fixture','%s','1','1');`,i,sealed_body))) { return }
	}
	related := seal("Avoid cobalt global scratch directory",&kr)
	sealed_duplicate := seal("Use zirconium revision checkpoints",&recovered)
	if !testing.expect(t,sqlite.exec(&conn,fmt.tprintf(`INSERT INTO memories(memory_id,owner_user_id,project_ids,status,title,body,created_at,updated_at)
	  VALUES('mem_zduplicate','owner','["proj_compact"]','active','fixture','%s','1','1'),
	  ('mem_zrelated','owner','["proj_compact"]','active','fixture','%s','1','1');`,sealed_duplicate,related))) { return }
	refresh, revision_err := repo.recall_completion_pending(repo.ctx,"owner","bridge",0)
	if !testing.expect(t,revision_err.code==.None && len(refresh)==1) do return
	source = refresh[0]
	if !apply(t,&repo,&index,&kr) do return
	matches := make(map[string]Recall_Completion_Hint,context.temp_allocator)
	page1, err1 := repo.recall_completion_memories(repo.ctx,"owner",source.completion_id,source.memory_revision,"")
	if !testing.expect(t,err1.code==.None && page1.next_after!="" && len(page1.memories)==64,err1.message) do return
	page2, err2 := repo.recall_completion_memories(repo.ctx,"owner",source.completion_id,source.memory_revision,page1.next_after)
	if !testing.expect(t,err2.code==.None && page2.next_after=="" && len(page2.memories)==2,err2.message) do return
	for page in ([]contracts.Recall_Completion_Memory_Page{page1,page2}) {
		if !testing.expect(t,recall_completion_update_matches(&index,"owner",source.chain_id,page.memories,&kr,&matches,context.temp_allocator)) do return
	}
	deferred, deferred_ok := recall_completion_build(&index,"owner",source,files,&kr,matches)
	if !testing.expect(t,!deferred_ok && deferred.digest=="" && len(deferred.proposals)==0,
		"an unreadable candidate stays inconclusive across pages, even with a later readable hint") { return }
	retry_source, retry_source_err := repo.recall_completion_pending(repo.ctx,"owner","bridge",0)
	if !testing.expect(t,retry_source_err.code==.None && len(retry_source)==1 && retry_source[0].completion_id==source.completion_id) do return
	if !apply(t,&repo,&index,&recovered) do return
	clear(&matches)
	for page in ([]contracts.Recall_Completion_Memory_Page{page1,page2}) {
		if !testing.expect(t,recall_completion_update_matches(&index,"owner",source.chain_id,page.memories,&recovered,&matches,context.temp_allocator)) do return
	}
	filtered, filtered_ok := recall_completion_build(&index,"owner",retry_source[0],files,&recovered,matches)
	if !testing.expect(t,filtered_ok && len(filtered.proposals)==1) do return
	testing.expect_value(t,filtered.proposals[0].supersedes,"mem_zrelated")
	built = filtered
	if !testing.expect(t,sqlite.exec(&conn,`DELETE FROM memories WHERE owner_user_id='owner';`)) do return
	for p in built.proposals {
		evidence, opened_evidence := bridge_decrypt_vault_token(p.evidence,&recovered)
		defer recall_feed_destroy_plain(evidence)
		testing.expect(t,opened_evidence && strings.contains(evidence,"/tasks/task_compact/attempts/1/facets/handoff"))
	}
	plain, opened_digest := bridge_decrypt_vault_token(built.digest,&recovered)
	defer recall_feed_destroy_plain(plain)
	testing.expect(t,opened_digest)
	for term in ([]string{"Quartz completion","zirconium","cobalt","src/checkpoint.odin",source.commits[0].head}) {
		testing.expect(t,strings.contains(plain,term),term)
		testing.expect(t,!strings.contains(built.digest,term),term)
	}
	testing.expect(t,!strings.contains(plain,"platinum") && !strings.contains(plain,"indium"))
	_, _, _, wrong := repo.recall_completion_insert(repo.ctx,"other",built.completion_id,built.digest,-1)
	testing.expect(t,wrong.code == .Not_Found)
	inserted, _, _, save_err := repo.recall_completion_insert(repo.ctx,"owner",built.completion_id,built.digest,-1)
	if !testing.expect(t,inserted,save_err.message) do return
	again, _, _, retry_err := repo.recall_completion_insert(repo.ctx,"owner",built.completion_id,built.digest,-1)
	testing.expect(t,!again && retry_err.code == .None)
	if !apply(t,&repo,&index,&kr) do return
	testing.expect_value(t,search(t,&index,"indium"),0)
	testing.expect(t,search(t,&index,"zirconium") > 0)
	digest, _, _ := repo.recall_completion_digest(repo.ctx,"owner",source.chain_id)
	testing.expect_value(t,digest,built.digest)
	testing.expect(t,task_chain_search_index_upsert(&index,{chain_id=source.chain_id, owner_user_id="owner",status="completed",description=plain,source_revision=1}))
	warm := usage(&index)
	fmt.printf("recall completion indexed prose bytes: hot=%d warm=%d reduction=%d\n", hot, warm, hot-warm)
	testing.expectf(t,warm > 0 && warm * 2 < hot, "indexed UTF-8 bytes hot=%d, warm=%d", hot,warm)
	if !testing.expect(t,sqlite.exec(&conn,`UPDATE task_chains SET status='archived' WHERE chain_id='chain_compact';`)) do return
	testing.expect(t,task_chain_search_index_upsert(&index,{chain_id=source.chain_id, owner_user_id="owner",status="archived",description=plain,source_revision=2}))
	if !apply(t,&repo,&index,&kr) do return
	testing.expect_value(t,search(t,&index,"zirconium"),0)
	testing.expect(t,search(t,&index,"zirconium",true) > 0)
	testing.expect_value(t,search(t,&index,"indium",true),0)
	if !testing.expect(t,sqlite.exec(&conn,`UPDATE task_chains SET status='active',completed_at='' WHERE chain_id='chain_compact';`)) do return
	testing.expect(t,task_chain_search_index_upsert(&index,{chain_id=source.chain_id,owner_user_id="owner",status="active",source_revision=3}))
	if !apply(t,&repo,&index,&kr) do return
	testing.expect_value(t,search(t,&index,"indium"),1)
	absent, _, _ := repo.recall_completion_digest(repo.ctx,"owner",source.chain_id)
	testing.expect_value(t,absent,"")
	if !testing.expect(t,sqlite.exec(&conn,fmt.tprintf(`UPDATE task_chains SET status='completed',completed_at='3',completion_summary='%s' WHERE chain_id='chain_compact';`,outcome))) do return
	next, next_err := repo.recall_completion_pending(repo.ctx,"owner","bridge",0)
	testing.expect(t,next_err.code==.None && len(next)==1 && next[0].completion_id!=source.completion_id)
}

@(test)
recall_completion_archives_are_opt_in_via_rpc :: proc(t: ^testing.T) {
	index, ok := task_chain_search_index_open()
	if !testing.expect(t,ok) do return
	state := Task_Chain_Search_State{index=index, ready=true}
	defer task_chain_search_index_close(&state.index)
	state.index.recall_ready = true
	testing.expect(t,task_chain_search_index_upsert(&state.index,{chain_id="chain_archive",owner_user_id="owner",status="archived",title="garnet digest",source_revision=1}))
	ordinary, _ := bridge_agent_recall_rpc_via("1",`{"query":"garnet"}`,"owner",&state)
	explicit, _ := bridge_agent_recall_rpc_via("2",`{"query":"garnet","include_archived":true}`,"owner",&state)
	defer delete(ordinary)
	defer delete(explicit)
	testing.expect(t,!strings.contains(ordinary,"chain_archive"))
	testing.expect(t,strings.contains(explicit,"chain_archive"))
}

// A missed chain feed cannot turn an already-archived child into a hot hit.
// The same fixture proves the scanner can pass an unreadable full page and
// come back while preserving sealed outcome evidence from before archive.
@(test)
recall_completion_offline_archive_and_unavailable_epoch_do_not_starve :: proc(t: ^testing.T) {
	conn, opened, _ := sqlite.open(":memory:")
	if !testing.expect(t,opened) do return
	defer sqlite.close(&conn)
	migrated, migration_err := sqlite.run_migrations(&conn)
	if !testing.expect(t,migrated,migration_err.message) do return
	impl: sqlite.Taskchain_Repo_SQLite
	repo := sqlite.new_taskchain_repository(&impl,&conn)
	index, index_ok := task_chain_search_index_open()
	if !testing.expect(t,index_ok) do return
	defer task_chain_search_index_close(&index)
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	unknown := test_vault_seal("another epoch",TEST_ENC_VAULT_KEY,2,context.temp_allocator)
	for i in 0..<contracts.Recall_Completion_Batch {
		if !testing.expect(t,sqlite.exec(&conn,fmt.tprintf(`INSERT INTO task_chains(chain_id,owner_user_id,title,created_at,updated_at)
		  VALUES('chain_wait_%d','owner','chain','1','1');
		  UPDATE task_chains SET status='completed',completed_at='2',completion_summary='%s' WHERE chain_id='chain_wait_%d';`,i,unknown,i))) { return }
	}
	recovered := test_keyring_two_epochs(TEST_ENC_VAULT_KEY,TEST_VAULT_KEY_HEX)
	defer vault.keyring_wipe(&recovered)
	summary, _ := vault.seal_string("sealed legacy outcome only in handoff",&recovered,context.temp_allocator)
	decision, _ := vault.seal_string("vanadium archival decision",&kr,context.temp_allocator)
	for q in ([]string{
		`INSERT INTO task_chains(chain_id,owner_user_id,title,created_at,updated_at) VALUES('chain_cold','owner','cold','1','1');`,
		`INSERT INTO tasks(task_id,chain_id,owner_user_id,title,state,created_at,updated_at) VALUES('task_cold','chain_cold','owner','task','done','1','1');`,
		fmt.tprintf(`INSERT INTO task_attempt_facets(task_id,attempt_no,chain_id,owner_user_id,kind,body_json,writer,written_at)
		  VALUES('task_cold',1,'chain_cold','owner','handoff','{{"summary":"%s","decisions":["%s"]}}','agent','1');`,summary,decision),
		`UPDATE task_chains SET status='completed',completed_at='2',completion_summary='old unsealed acceptance' WHERE chain_id='chain_cold';
		  UPDATE task_chains SET status='archived' WHERE chain_id='chain_cold';`,
	}) {
		if !testing.expect(t,sqlite.exec(&conn,q),q) do return
	}
	// No chain document is installed, modeling failure of that initial feed.
	page, feed_err := iface.taskchain_recall_feed_page(&repo,"owner",0,100)
	if !testing.expect(t,feed_err.code==.None && recall_feed_apply_page(&index,page,"owner",&kr),feed_err.message) do return
	cold0, ok0 := task_chain_search_index_query_filtered(&index,"vanadium",{owner="owner"},20)
	defer task_chain_search_hits_destroy(cold0)
	cold1, ok1 := task_chain_search_index_query_filtered(&index,"vanadium",{owner="owner",include_archived=true},20)
	defer task_chain_search_hits_destroy(cold1)
	testing.expect(t,ok0 && ok1 && len(cold0)==0 && len(cold1)==1)
	testing.expect(t,task_chain_search_index_upsert(&index,{chain_id="chain_cold",owner_user_id="owner",status="active",source_revision=1}))
	stale, stale_ok := task_chain_search_index_query_filtered(&index,"vanadium",{owner="owner"},20)
	defer task_chain_search_hits_destroy(stale)
	testing.expect(t,stale_ok && len(stale)==0)
	first, e1 := repo.recall_completion_pending(repo.ctx,"owner","bridge",0)
	if !testing.expect(t,e1.code==.None && len(first)==contracts.Recall_Completion_Batch,e1.message) do return
	for source in first {
		_, readable := recall_completion_build(&index,"owner",source,nil,&kr)
		testing.expect(t,!readable)
	}
	next, e2 := repo.recall_completion_pending(repo.ctx,"owner","bridge",recall_completion_next_cursor(first))
	if !testing.expect(t,e2.code==.None && len(next)==1,e2.message) do return
	source := next[0]
	testing.expect(t,source.chain_id=="chain_cold" && source.outcome=="" && len(source.outcome_fallbacks)==1)
	deferred, deferred_ok := recall_completion_build(&index,"owner",source,nil,&kr)
	if !testing.expect(t,!deferred_ok && deferred.digest=="","the only fallback is not yet readable") do return
	recovering, recover_err := repo.recall_completion_pending(repo.ctx,"owner","bridge",recall_completion_next_cursor(first))
	if !testing.expect(t,recover_err.code==.None && len(recovering)==1 && recovering[0].completion_id==source.completion_id) do return
	built, built_ok := recall_completion_build(&index,"owner",recovering[0],nil,&recovered)
	if !testing.expect(t,built_ok) do return
	opened_digest, digest_ok := bridge_decrypt_vault_token(built.digest,&recovered)
	defer recall_feed_destroy_plain(opened_digest)
	testing.expect(t,digest_ok && strings.contains(opened_digest,"sealed legacy outcome only in handoff"))
	testing.expect(t,!strings.contains(opened_digest,"old unsealed acceptance"))
	inserted, _, _, stored := repo.recall_completion_insert(repo.ctx,"owner",built.completion_id,built.digest,source.memory_revision)
	if !testing.expect(t,inserted && stored.code==.None,stored.message) do return
	still_pending, _ := repo.recall_completion_pending(repo.ctx,"owner","bridge",recall_completion_next_cursor(first))
	testing.expect_value(t,len(still_pending),0)
	retry, e3 := repo.recall_completion_pending(repo.ctx,"owner","bridge",recall_completion_next_cursor(next))
	testing.expect(t,e3.code==.None && len(retry)==len(first) && retry[0].completion_id==first[0].completion_id)
}

// A compacted task keeps a metadata-only parent. Its exact ID still resolves
// (archived only on request), but its stripped text never matches.
@(test)
recall_compacted_task_resolves_by_exact_id_only :: proc(t: ^testing.T) {
	index, ok := task_chain_search_index_open()
	if !testing.expect(t,ok) do return
	state := Task_Chain_Search_State{index=index, ready=true}
	defer task_chain_search_index_close(&state.index)
	state.index.recall_ready = true
	for chain in ([]string{"completed","archived"}) {
		id := fmt.tprintf("chain_%s",chain)
		testing.expect(t,task_chain_search_index_upsert(&state.index,{chain_id=id,owner_user_id="owner",status=chain,title="basalt digest",source_revision=1}))
		testing.expect(t,task_chain_search_index_upsert(&state.index,{kind="task",id=fmt.tprintf("task_%s",chain),task_id=fmt.tprintf("task_%s",chain),
			chain_id=id,owner_user_id="owner",status="done",chain_status=chain,source_revision=2}))
	}
	recall :: proc(state: ^Task_Chain_Search_State, params: string) -> string {
		reply, _ := bridge_agent_recall_rpc_via("1",params,"owner",state)
		defer delete(reply)
		return strings.clone(reply,context.temp_allocator)
	}
	completed := recall(&state,`{"query":"task_completed"}`)
	testing.expect(t,strings.contains(completed,`"kind":"task","id":"task_completed"`),completed)
	testing.expect(t,strings.contains(completed,`"chain_id":"chain_completed"`),completed)
	archived := recall(&state,`{"query":"task_archived"}`)
	testing.expect(t,!strings.contains(archived,`"id":"task_archived"`),archived)
	archived_opt_in := recall(&state,`{"query":"task_archived","include_archived":true}`)
	testing.expect(t,strings.contains(archived_opt_in,`"id":"task_archived"`),archived_opt_in)
	// Text and prefix queries must not surface the metadata-only parents.
	for query in ([]string{`{"query":"basalt","include_archived":true}`,`{"query":"task_","include_archived":true}`}) {
		reply := recall(&state,query)
		testing.expect(t,!strings.contains(reply,`"kind":"task"`),reply)
	}
}
