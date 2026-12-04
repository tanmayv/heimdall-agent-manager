package main

import "core:fmt"
import "core:strings"
import "core:testing"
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
		fmt.tprintf(`UPDATE task_chains SET status='completed',completed_at='2',completion_summary='%s' WHERE chain_id='chain_compact';`,outcome),
	}) {
		if !testing.expect(t,sqlite.exec(&conn,q),q[:min(len(q),80)]) do return
	}
	apply :: proc(t: ^testing.T, repo: ^iface.Taskchain_Repository, index: ^Task_Chain_Search_Index, kr: ^vault.Vault_Keyring) -> bool {
		page, err := iface.taskchain_recall_feed_page(repo,"owner",index.recall_revision,100)
		return testing.expect(t,err.code == .None,err.message) && testing.expect(t,recall_feed_apply_page(index,page,"owner",kr))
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
	sources, source_err := repo.recall_completion_pending(repo.ctx,"owner","bridge")
	if !testing.expect(t, source_err.code == .None && len(sources)==1,source_err.message) do return
	source := sources[0]
	source.project_id = "proj_compact"
	source.commits = {{"0123456789012345678901234567890123456789","",""}}
	built, ok := recall_completion_build(&index,"owner",source,{"src/checkpoint.odin"},&kr)
	if !testing.expect(t,ok) do return
	testing.expect_value(t,len(built.proposals),2)
	source.memories = {
		contracts.Recall_Completion_Memory{id="mem_pending",body=decision},
		contracts.Recall_Completion_Memory{id="mem_related",body=seal("Avoid cobalt global scratch directory",&kr),active=true},
	}
	filtered, filtered_ok := recall_completion_build(&index,"owner",source,nil,&kr)
	if !testing.expect(t,filtered_ok && len(filtered.proposals)==1) do return
	testing.expect_value(t,filtered.proposals[0].supersedes,"mem_related")
	for p in built.proposals {
		evidence, opened_evidence := bridge_decrypt_vault_token(p.evidence,&kr)
		defer recall_feed_destroy_plain(evidence)
		testing.expect(t,opened_evidence && strings.contains(evidence,"/tasks/task_compact/attempts/1/facets/handoff"))
	}
	plain, opened_digest := bridge_decrypt_vault_token(built.digest,&kr)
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
	digest, _ := repo.recall_completion_digest(repo.ctx,"owner",source.chain_id)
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
	absent, _ := repo.recall_completion_digest(repo.ctx,"owner",source.chain_id)
	testing.expect_value(t,absent,"")
	if !testing.expect(t,sqlite.exec(&conn,fmt.tprintf(`UPDATE task_chains SET status='completed',completed_at='3',completion_summary='%s' WHERE chain_id='chain_compact';`,outcome))) do return
	next, next_err := repo.recall_completion_pending(repo.ctx,"owner","bridge")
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
