#+private file
package taskchain

import "core:fmt"
import "core:slice"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import vault "odin_test:lib/vault"

ARCHIVE_TEST_START :: "2026-03-01T10:00:00Z"
ARCHIVE_TEST_OWNER :: "archive_owner"
ARCHIVE_TEST_AUTH :: contracts.Auth_Context{kind=.Session,user_id=ARCHIVE_TEST_OWNER}

Archive_Test :: struct {
	conn: sqlite.Conn,
	impl: sqlite.Taskchain_Repo_SQLite,
	repos: iface.Repositories,
	uow_impl: sqlite.SQLite_Unit_Of_Work_Factory,
	uow: iface.Unit_Of_Work_Factory,
	clock: platform.Clock,
	now: string,
	service: Taskchain_Service,
}

archive_test_open :: proc(t: ^testing.T, f: ^Archive_Test) -> bool {
	opened: bool
	f.conn,opened,_ = sqlite.open(":memory:")
	if !testing.expect(t,opened) do return false
	migrated, err := sqlite.run_migrations(&f.conn)
	if !testing.expect(t,migrated,err.message) {
		sqlite.close(&f.conn)
		return false
	}
	f.repos.taskchains = sqlite.new_taskchain_repository(&f.impl,&f.conn)
	f.uow = sqlite.new_unit_of_work_factory(&f.uow_impl,&f.conn,&f.repos)
	f.now = ARCHIVE_TEST_START
	f.clock = {ctx=&f.now,now=proc(ctx: rawptr) -> string { return (^string)(ctx)^ }}
	f.service = {repo=&f.repos.taskchains,uow_factory=&f.uow,clock=&f.clock,archive_idle_days=contracts.Chain_Archive_Default_Idle_Days}
	return true
}

archive_test_sql :: proc(t: ^testing.T, f: ^Archive_Test, q: string) -> bool {
	return testing.expect(t,sqlite.exec(&f.conn,q),q)
}

archive_test_chain :: proc(t: ^testing.T, f: ^Archive_Test, id: string, state := "done", completed := true) -> bool {
	for q in ([]string{
		fmt.tprintf(`INSERT INTO task_chains(chain_id,owner_user_id,title,kind,publish_state,created_at,updated_at)
		  VALUES('%s','%s','archive fixture','mixed_work','published','%s','%s');`,id,ARCHIVE_TEST_OWNER,ARCHIVE_TEST_START,ARCHIVE_TEST_START),
		fmt.tprintf(`INSERT INTO tasks(task_id,chain_id,owner_user_id,title,state,kind,publish_state,created_at,updated_at)
		  VALUES('task_%s','%s','%s','historical work','%s','task','published','%s','%s');`,id,id,ARCHIVE_TEST_OWNER,state,ARCHIVE_TEST_START,ARCHIVE_TEST_START),
	}) {
		if !archive_test_sql(t,f,q) do return false
	}
	// This deliberately allows historical completions that today's completion
	// verb would refuse. The archive gate must independently catch them.
	return !completed || archive_test_sql(t,f,fmt.tprintf(`UPDATE task_chains SET status='completed',completed_at='%s',completion_summary='imported outcome' WHERE chain_id='%s';`,ARCHIVE_TEST_START,id))
}

archive_test_digest :: proc(t: ^testing.T, f: ^Archive_Test, id: string, ack := false) -> (i64, string) {
	key: [32]byte
	key[0] = 23
	keys, _ := vault.keyring_from_single_key(ARCHIVE_TEST_OWNER,{8,7,6,5,4,3,2,1},1,key[:])
	defer vault.keyring_wipe(&keys)
	sealed, ok := vault.seal_string("source digest retained after archive", &keys, context.temp_allocator)
	if !testing.expect(t,ok) do return 0,""
	repo := f.service.repo
	pending, err := repo.recall_completion_pending(repo.ctx,ARCHIVE_TEST_OWNER,"bridge_fixture",0)
	if !testing.expect(t,err.code==.None,err.message) do return 0,""
	for row in pending {
		if row.chain_id != id do continue
		saved, _, _, serr := repo.recall_completion_insert(repo.ctx,ARCHIVE_TEST_OWNER,row.completion_id,sealed)
		if !testing.expect(t,saved,serr.message) do return 0,""
		if ack do testing.expect_value(t,repo.recall_completion_index_receipt(repo.ctx,ARCHIVE_TEST_OWNER,{row.completion_id}).code,domain.Error_Code.None)
		return row.completion_id,sealed
	}
	testing.expect(t,false,"expected pending completion")
	return 0,""
}

archive_test_expect :: proc(t: ^testing.T, f: ^Archive_Test, id, reason: string) {
	result, err := chain_archive_check(&f.service,ARCHIVE_TEST_AUTH,id)
	testing.expect_value(t,err.code,domain.Error_Code.None)
	testing.expect_value(t,result.ready,reason=="")
	if reason != "" do testing.expect(t,slice.contains(result.missing,reason),fmt.tprintf("%v missing %s",result.missing,reason))
}

@(test)
test_archive_readiness_reports_each_blocker_and_sweep_fails_closed :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Archive_Test
	if !archive_test_open(t,&f) do return
	defer sqlite.close(&f.conn)
	if !archive_test_chain(t,&f,"chain_open",completed=false) ||
	   !archive_test_chain(t,&f,"chain_no_digest") ||
	   !archive_test_chain(t,&f,"chain_unindexed") ||
	   !archive_test_chain(t,&f,"chain_tasks","cancelled") ||
	   !archive_test_chain(t,&f,"chain_merge") ||
	   !archive_test_chain(t,&f,"chain_lease") ||
	   !archive_test_chain(t,&f,"chain_proposal") ||
	   !archive_test_chain(t,&f,"chain_ready") { return }
	for id in ([]string{"chain_unindexed","chain_tasks","chain_merge","chain_lease","chain_proposal","chain_ready"}) {
		completion, _ := archive_test_digest(t,&f,id,ack=id!="chain_unindexed")
		if completion == 0 do return
		if id == "chain_proposal" {
			if !archive_test_sql(t,&f,`INSERT INTO memories(memory_id,owner_user_id,status,body,expires_at,created_at,updated_at)
			 VALUES('mem_distilled','archive_owner','pending','fixture','2026-03-02T10:00:00Z','2026-03-01T10:00:00Z','2026-03-01T10:00:00Z');`) { return }
			// Historical proposal link from before completions stopped proposing memories.
			if !archive_test_sql(t,&f,fmt.tprintf(`INSERT INTO recall_chain_digest_proposals VALUES (%d,'mem_distilled');`,completion)) { return }
		}
		if id == "chain_unindexed" {
			testing.expect_value(t,f.service.repo.recall_completion_index_receipt(f.service.repo.ctx,"foreign",{completion}).code,domain.Error_Code.None)
		}
	}
	if !archive_test_sql(t,&f,`INSERT INTO task_events(task_id,chain_id,owner_user_id,ts_ms,kind) VALUES
	  ('task_chain_merge','chain_merge','archive_owner',0,'merge_conflict');`) ||
	   !archive_test_sql(t,&f,`INSERT INTO task_leases(lease_id,task_id,chain_id,owner_user_id,attempt_no,holder_instance_id,kind,granted_at,expires_at,hard_deadline_at,delivery,phase)
	  VALUES('lease_archive','task_chain_lease','chain_lease','archive_owner',1,'fixture_holder','review','','','','wake','waiting');`) ||
	   !archive_test_sql(t,&f,`INSERT INTO memories(memory_id,owner_user_id,status,body,proposed_in_chain_id,created_at,updated_at)
	  VALUES('mem_unrelated','archive_owner','pending','fixture','chain_ready','2026-03-01T10:00:00Z','2026-03-01T10:00:00Z');`) { return }
	f.now = "2026-03-20T10:00:00Z"
	archive_test_expect(t,&f,"chain_open","chain_not_completed")
	archive_test_expect(t,&f,"chain_tasks","tasks_not_done_or_excluded")
	archive_test_expect(t,&f,"chain_merge","merges_unresolved")
	archive_test_expect(t,&f,"chain_lease","leases_remaining")
	archive_test_expect(t,&f,"chain_no_digest","sealed_digest_missing")
	archive_test_expect(t,&f,"chain_unindexed","digest_not_indexed")
	archive_test_expect(t,&f,"chain_proposal","memory_proposals_undecided")
	archive_test_expect(t,&f,"chain_ready","")
	_, archived, err := chain_archive_sweep(&f.service,"")
	if !testing.expect(t,err.code==.None && len(archived)==1,err.message) do return
	testing.expect_value(t,archived[0].id,domain.Task_Chain_ID("chain_ready"))
	report, report_err := chain_archive_report(&f.service,ARCHIVE_TEST_AUTH,"")
	if !testing.expect(t,report_err.code==.None && len(report.chains)==7,report_err.message) do return
	for row in report.chains {
		if row.chain_id=="chain_ready" {
			testing.expect_value(t,row.status,"archived")
			testing.expect_value(t,row.auto_archived_at,f.now)
		} else {
			testing.expect_value(t,row.status,"completed")
			testing.expect(t,len(row.missing)>0)
		}
	}

	if !archive_test_sql(t,&f,`INSERT INTO work_scope_decisions(chain_id,owner_user_id,item_kind,item_id,action,reason,actor_kind,actor_id,created_at)
	   VALUES('chain_tasks','archive_owner','task','task_chain_tasks','exclude','No longer needed','user','archive_owner','2026-03-01T10:00:00Z');`) ||
	   !archive_test_sql(t,&f,`UPDATE memories SET status='rejected' WHERE memory_id='mem_distilled';`) ||
	   !archive_test_sql(t,&f,`INSERT INTO task_events(task_id,chain_id,owner_user_id,ts_ms,kind) VALUES
	   ('task_chain_merge','chain_merge','archive_owner',1,'merged');`) { return }
	_, settled, settled_err := chain_archive_sweep(&f.service,"")
	testing.expect(t,settled_err.code==.None && len(settled)==3,settled_err.message)
	for row in settled do testing.expect(t,row.id=="chain_merge" || row.id=="chain_proposal" || row.id=="chain_tasks")
}

@(test)
test_archive_idle_boundary_config_and_unarchive_preserve_work :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Archive_Test
	if !archive_test_open(t,&f) do return
	defer sqlite.close(&f.conn)
	if !archive_test_chain(t,&f,"chain_idle") do return
	id, sealed := archive_test_digest(t,&f,"chain_idle",ack=true)
	if id == 0 do return
	if !archive_test_sql(t,&f,`INSERT INTO task_comments(comment_id,chain_id,task_id,owner_user_id,body,created_at,updated_at)
	 VALUES('comment_fixture','chain_idle','task_chain_idle','archive_owner','historical comment','2026-03-03T10:00:00Z','2026-03-03T10:00:00Z');`) { return }
	f.now = "2026-03-17T09:59:59Z"
	view, err := chain_archive_check(&f.service,ARCHIVE_TEST_AUTH,"chain_idle")
	testing.expect(t,err.code==.None && view.ready && !view.idle,err.message)
	testing.expect_value(t,view.last_activity_at,"2026-03-03T10:00:00Z")
	_, before, _ := chain_archive_sweep(&f.service,"")
	testing.expect_value(t,len(before),0)
	f.now = "2026-03-17T10:00:00Z"
	f.service.archive_idle_days=15
	_, extra_day, _ := chain_archive_sweep(&f.service,"")
	testing.expect_value(t,len(extra_day),0)
	f.service.archive_idle_days=0
	_, disabled, _ := chain_archive_sweep(&f.service,"")
	testing.expect_value(t,len(disabled),0)
	f.service.archive_idle_days=14
	_, at_threshold, sweep_err := chain_archive_sweep(&f.service,"")
	if !testing.expect(t,sweep_err.code==.None && len(at_threshold)==1,sweep_err.message) do return
	first, checked := chain_archive_check(&f.service,ARCHIVE_TEST_AUTH,"chain_idle")
	testing.expect_value(t,checked.code,domain.Error_Code.None)
	testing.expect_value(t,first.auto_archived_at,f.now)
	repo := f.service.repo
	digest, current, _ := repo.recall_completion_digest(repo.ctx,ARCHIVE_TEST_OWNER,"chain_idle")
	testing.expect_value(t,current,id)
	testing.expect_value(t,digest,sealed)
	_, repeated, _ := chain_archive_sweep(&f.service,"")
	testing.expect_value(t,len(repeated),0)

	restored, ok, restore_err := change_chain_status(&f.service,ARCHIVE_TEST_AUTH,"chain_idle",.Active)
	if !testing.expect(t,ok,restore_err.message) do return
	testing.expect_value(t,restored.status,domain.Task_Chain_Status.Active)
	task, task_found, _ := iface.taskchain_get_task(repo,"task_chain_idle")
	testing.expect(t,task_found && task.state==.Done)
	comments, _ := iface.taskchain_list_comments_by_task(repo,"task_chain_idle",ARCHIVE_TEST_OWNER)
	testing.expect(t,len(comments)==1 && comments[0].body=="historical comment")
	_, restored_archives, _ := chain_archive_sweep(&f.service,"")
	testing.expect_value(t,len(restored_archives),0)

	if !archive_test_sql(t,&f,`UPDATE task_chains SET status='completed',completed_at='2026-03-17T11:00:00Z',completion_summary='second outcome' WHERE chain_id='chain_idle';`) do return
	archive_test_expect(t,&f,"chain_idle","sealed_digest_missing")
	second_id, _ := archive_test_digest(t,&f,"chain_idle")
	testing.expect(t,second_id!=0 && second_id!=id)
	testing.expect_value(t,repo.recall_completion_index_receipt(repo.ctx,ARCHIVE_TEST_OWNER,{id}).code,domain.Error_Code.None)
	archive_test_expect(t,&f,"chain_idle","digest_not_indexed")
}


@(test)
test_auto_archive_transition_rolls_back_without_durable_report_record :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Archive_Test
	if !archive_test_open(t,&f) do return
	defer sqlite.close(&f.conn)
	if !archive_test_chain(t,&f,"chain_atomic") do return
	id, _ := archive_test_digest(t,&f,"chain_atomic",ack=true)
	if id==0 do return
	f.now = "2026-03-20T10:00:00Z"
	if !archive_test_sql(t,&f,`CREATE TRIGGER archive_report_fail BEFORE UPDATE OF auto_archived_at ON recall_chain_digests
	    BEGIN SELECT RAISE(ABORT,'injected archive report failure'); END;`) { return }
	_, archived, err := chain_archive_sweep(&f.service,"")
	testing.expect(t,err.code!=.None && len(archived)==0,"do not publish an archive when its durable report row failed")
	first, read_err := chain_archive_check(&f.service,ARCHIVE_TEST_AUTH,"chain_atomic")
	testing.expect(t,read_err.code==.None && first.ready && first.status=="completed" && first.auto_archived_at=="")
	if !archive_test_sql(t,&f,`DROP TRIGGER archive_report_fail;`) do return
	_, retry, retry_err := chain_archive_sweep(&f.service,"")
	testing.expect(t,retry_err.code==.None && len(retry)==1,retry_err.message)
}


@(test)
test_auto_archive_fails_closed_on_sqlite_step_errors :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Archive_Test
	if !archive_test_open(t,&f) do return
	defer sqlite.close(&f.conn)
	f.now = "2026-03-20T10:00:00Z"
	repo := f.service.repo
	cases := [?]struct {
		id, state, reason, source, fault_field: string,
		seed: string,
	}{
		{"chain_fault_tasks","ready","tasks_not_done_or_excluded","tasks","title",""},
		{"chain_fault_lease","done","leases_remaining","task_leases","attempt_no",
		 `INSERT INTO task_leases(lease_id,task_id,chain_id,owner_user_id,attempt_no,holder_instance_id,kind,granted_at,expires_at,hard_deadline_at,delivery,phase)
		   VALUES('lease_fault','task_chain_fault_lease','chain_fault_lease','archive_owner',1,'fault_holder','review','','','','wake','waiting');`},
		{"chain_fault_dirs","done","merges_unresolved","task_chain_directories","path",
		 `INSERT INTO task_chain_directories(directory_id,chain_id,owner_user_id,path,vcs_kind,created_at,updated_at)
		   VALUES('dir_fault','chain_fault_dirs','archive_owner','/fixture/git','git','2026-03-01T10:00:00Z','2026-03-01T10:00:00Z');
		   INSERT INTO task_events(task_id,chain_id,owner_user_id,ts_ms,kind)
		   VALUES('task_chain_fault_dirs','chain_fault_dirs','archive_owner',0,'lease_granted'),
		         ('task_chain_fault_dirs','chain_fault_dirs','archive_owner',1772359200000,'submitted');`},
	}
	for c in cases {
		if !archive_test_chain(t,&f,c.id,c.state) do return
		id, _ := archive_test_digest(t,&f,c.id,ack=true)
		if id==0 || c.seed!="" && !archive_test_sql(t,&f,c.seed) do return
		archive_test_expect(t,&f,c.id,c.reason)

		// A TEMP view shadows the production SELECT's table on this private
		// connection only. The same statement prepares, then fails at step
		// when projecting a real blocker row. No persisted schema is changed
		// and the SQLite transaction is still able to commit writes.
		if !archive_test_sql(t,&f,fmt.tprintf(`CREATE TEMP VIEW %s AS
		  SELECT CASE WHEN chain_id='%s' THEN abs(-9223372036854775808) ELSE underlying.%s END AS %s,
		  underlying.* FROM main.%s underlying;`,c.source,c.id,c.fault_field,c.fault_field,c.source)) { return }
		_, read_err := chain_archive_check(&f.service,ARCHIVE_TEST_AUTH,c.id)
		testing.expectf(t,read_err.code==.Internal_Error,"expected %s to propagate a sqlite step error, got %v",c.source,read_err.code)
		_, archived, sweep_err := chain_archive_sweep(&f.service,"")
		testing.expectf(t,sweep_err.code==.Internal_Error && len(archived)==0,"%s fault must not become a successful archive",c.source)
		chain, found, chain_err := iface.taskchain_get_chain(repo,domain.Task_Chain_ID(c.id))
		testing.expect(t,found && chain_err.code==.None && chain.status==.Completed,c.id)
		facts, facts_err := repo.chain_archive_facts(repo.ctx,ARCHIVE_TEST_OWNER,c.id)
		testing.expect(t,facts_err.code==.None && facts.auto_archived_at=="",c.id)

		if !archive_test_sql(t,&f,fmt.tprintf("DROP VIEW temp.%s;",c.source)) do return
		archive_test_expect(t,&f,c.id,c.reason)
	}
}
