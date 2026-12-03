#+private file
package sqlite

import "core:c"
import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import delivery "odin_test:hub/service/work_delivery"

when ODIN_OS==.Windows { foreign import wd_test_sqlite "system:sqlite3.lib" }
else { foreign import wd_test_sqlite "system:sqlite3" }

@(default_calling_convention="c")
foreign wd_test_sqlite {
	@(link_name="sqlite3_trace_v2")
	wd_trace :: proc(db: sqlite3, mask: c.uint, cb: proc "c"(c.uint,rawptr,rawptr,rawptr)->c.int, data: rawptr) -> c.int ---
	@(link_name="sqlite3_total_changes64")
	wd_changes :: proc(db: sqlite3) -> i64 ---
}

WD_Trace :: struct {
	count: int,
	aggregate: bool,
}
wd_test_trace :: proc "c"(mask: c.uint, data, p, sql: rawptr) -> c.int {
	if mask!=1 do return 0
	context=runtime.default_context()
	s := string(cstring(sql))
	if strings.has_prefix(s,"--") do return 0 // trigger trace, not a separate top-level statement
	info := (^WD_Trace)(data)
	info.count+=1
	info.aggregate=info.aggregate || strings.contains(s,"COUNT(") || strings.contains(s,"GROUP BY")
	return 0
}

WD_HEAD_A :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
WD_HEAD_B :: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
WD_HEAD_C :: "cccccccccccccccccccccccccccccccccccccccc"

WD_Fixture :: struct {
	conn: Conn,
	repos: iface.Repositories,
	factory_impl: SQLite_Unit_Of_Work_Factory,
	factory: iface.Unit_Of_Work_Factory,
	service: delivery.Service,
	bridge, agent: contracts.Auth_Context,
}

wd_fixture :: proc(t: ^testing.T, f: ^WD_Fixture) -> bool {
	opened: bool
	f.conn, opened, _ = open(":memory:")
	if !testing.expect(t, opened) do return false
	migrated, err := run_migrations(&f.conn)
	if !testing.expect(t,migrated,err.message) do return false
	f.repos.work_delivery=new_work_delivery_repository(&f.conn)
	f.factory=new_unit_of_work_factory(&f.factory_impl,&f.conn,&f.repos)
	f.service={uow_factory=&f.factory,reads=&f.repos.work_delivery}
	f.bridge={kind=.Bridge_Token,user_id="alice",bridge_id="bridge_a"}
	f.agent={kind=.Instance_Token,user_id="alice",bridge_id="bridge_a"}
	return testing.expect(t,exec(&f.conn,`
	  INSERT INTO bridges(bridge_id,owner_user_id,label,status,created_at,updated_at)
	  VALUES('bridge_a','alice','Riverwood','online','',''),('bridge_b','alice','Dawnstar','online','',''),('bridge_z','bob','Bob Desktop','online','','');
	  INSERT INTO task_chains(chain_id,owner_user_id,title,created_at,updated_at)
	  VALUES('chain_a','alice','A','',''),('chain_z','bob','Z','','');
	  INSERT INTO task_chain_directories(directory_id,chain_id,owner_user_id,path,bridge_id,created_at,updated_at)
	  VALUES('dir_a','chain_a','alice','/repo','bridge_a','',''),('dir_b','chain_a','alice','/repo','bridge_b','',''),
	        ('dir_z','chain_z','bob','/repo','bridge_z','','');
	  INSERT INTO tasks(task_id,chain_id,owner_user_id,title,created_at,updated_at)
	  VALUES('task_0000','chain_a','alice','First task','',''),('task_z','chain_z','bob','Private task','','');
	`))
}

wd_sample :: proc(rows: []domain.Work_Observation=nil) -> domain.Work_Report {
	return {version=1,kind="delta",directory_id="dir_a",destination_ref="origin/main",
		repo={remote_url_norm="https://example.org/work",provider="git"},rows=rows}
}

wd_work :: proc(id := "task_0000") -> domain.Work_Observation {
	return {task_id=id,branch="ticket/first",head_sha=WD_HEAD_A,bucket="unpushed"}
}

wd_apply_ok :: proc(t: ^testing.T,f: ^WD_Fixture,report: domain.Work_Report) {
	err := delivery.apply_report(&f.service,f.bridge,report)
	testing.expect(t,err.code==.None,err.message)
}
wd_scalar :: proc(f: ^WD_Fixture, sql: cstring) -> i64 {
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(f.conn.db,sql,-1,&stmt,nil)!=SQLITE_OK do return -1
	defer sqlite3_finalize(stmt)
	if sqlite3_step(stmt)!=SQLITE_ROW do return -1
	return sqlite3_column_int64(stmt,0)
}
wd_explain :: proc(t: ^testing.T,f: ^WD_Fixture,sql: cstring,expected: string,reject_temp := false) {
	p := strings.concatenate({"EXPLAIN QUERY PLAN ",string(sql)},context.temp_allocator)
	stmt,e := wd_prepare(&f.conn,strings.clone_to_cstring(p,context.temp_allocator),nil)
	if !testing.expect(t,e.code==.None,e.message) do return
	defer sqlite3_finalize(stmt)
	b := strings.builder_make(context.temp_allocator)
	for sqlite3_step(stmt)==SQLITE_ROW {
		strings.write_string(&b,column_text_unowned(stmt,3))
		strings.write_byte(&b,'\n')
	}
	plan := strings.to_string(b)
	testing.expectf(t,strings.contains(plan,expected),"expected %q in %s",expected,plan)
	for hot in ([]string{"SCAN task_work_refs","SCAN chain_work_rollup","SCAN tasks","SCAN t\n","SCAN w\n","SCAN r\n"}) {
		testing.expectf(t,!strings.contains(plan,hot),"hot table scan: %s",plan)
	}
	if reject_temp do testing.expectf(t,!strings.contains(plan,"TEMP B-TREE"),"temporary sort: %s",plan)
}

@(test)
test_wd_CX_H1_H2_rollup_and_task_state_use_one_pk_statement :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	wd_apply_ok(t,&f,wd_sample([]domain.Work_Observation{wd_work()}))
	wd_explain(t,&f,WD_CHAIN_ROLLUP,"SEARCH r USING PRIMARY KEY")
	wd_explain(t,&f,WD_TASK_STATE,"SEARCH s USING PRIMARY KEY")
	for sql in ([]cstring{WD_CHAIN_ROLLUP,WD_TASK_STATE}) {
		info: WD_Trace
		wd_trace(f.conn.db,1,wd_test_trace,&info)
		args := [?]WD_Arg{"alice","chain_a" if sql==WD_CHAIN_ROLLUP else "task_0000"}
		stmt,err := wd_prepare(&f.conn,sql,args[:])
		if testing.expect(t,err.code==.None) {
			testing.expect_value(t,sqlite3_step(stmt),SQLITE_ROW)
			sqlite3_finalize(stmt)
		}
		wd_trace(f.conn.db,0,nil,nil)
		testing.expect_value(t,info.count,1)
	}
}

@(test)
test_wd_CX_H3_H4_H5_indexed_lists_same_statement_count_at_two_scales :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	wd_apply_ok(t,&f,wd_sample([]domain.Work_Observation{wd_work()}))
	wd_explain(t,&f,WD_PENDING_CHAINS,"idx_chain_work_pending",true)
	wd_explain(t,&f,WD_PENDING_TASKS,"idx_task_work_state_pending",true)
	wd_explain(t,&f,WD_DELIVERY_ROWS,"idx_work_tasks_by_owner_chain")
	for scale in ([2]int{10,1000}) {
		seed := fmt.tprintf(`WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<%d)
		 INSERT OR IGNORE INTO task_chains(chain_id,owner_user_id,title,created_at,updated_at) SELECT printf('other_%%04d',i),'alice','Other','','' FROM n;
		 INSERT OR IGNORE INTO chain_work_rollup(chain_id,owner_user_id,pending_tasks,updated_at)
		 SELECT chain_id,'alice',1,100 FROM task_chains WHERE chain_id GLOB 'other_*';
		 WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<%d)
		 INSERT OR IGNORE INTO tasks(task_id,chain_id,owner_user_id,title,created_at,updated_at)
		 SELECT printf('task_%%04d',i),'chain_a','alice','Other task','','' FROM n;
		 INSERT OR IGNORE INTO task_work_state(task_id,owner_user_id,chain_id,bucket)
		 SELECT task_id,'alice','chain_a',4 FROM tasks WHERE chain_id='chain_a';`,scale-1,scale/2-1)
		if !testing.expect(t,exec(&f.conn,seed)) do return
		info: WD_Trace
		wd_trace(f.conn.db,1,wd_test_trace,&info)
		chains, cnext, cerr := wd_pending_chains(&f.conn,"alice",{limit=2})
		testing.expect_value(t,info.count,1)
		testing.expect_value(t,cerr.code,domain.Error_Code.None)
		testing.expect_value(t,len(chains),2)
		testing.expect(t,cnext.id!="")
		info={}
		tasks, tnext, terr := wd_pending_tasks(&f.conn,"alice","chain_a",{limit=2})
		testing.expect_value(t,info.count,1)
		testing.expect_value(t,terr.code,domain.Error_Code.None)
		testing.expect_value(t,len(tasks),2)
		testing.expect(t,tnext.id!="")
		info={}
		chain,dnext,derr := wd_chain_delivery(&f.conn,"alice","chain_a",{limit=2})
		testing.expect_value(t,info.count,3)
		testing.expect_value(t,derr.code,domain.Error_Code.None)
		testing.expect_value(t,len(chain.items),2)
		testing.expect(t,dnext.id!="")
		wd_trace(f.conn.db,0,nil,nil)
	}
}

@(test)
test_wd_CX_H6_H7_H8_H12_batch_delta_recount_and_zero_replay_writes :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	wd_apply_ok(t,&f,wd_sample())
	testing.expect(t,exec(&f.conn,`
	  WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<99)
	  INSERT INTO tasks(task_id,chain_id,owner_user_id,title,created_at,updated_at)
	  SELECT printf('task_%04d',i),'chain_a','alice','Another task','','' FROM n;
	`))
	counts: [2]int
	for size,i in ([2]int{1,100}) {
		rows := make([]domain.Work_Observation,size,context.temp_allocator)
		for j in 0..<size do rows[j]=wd_work(fmt.tprintf("task_%04d",j))
		if i==1 do rows[0].head_sha=WD_HEAD_B
		info: WD_Trace
		wd_trace(f.conn.db,1,wd_test_trace,&info)
		wd_apply_ok(t,&f,wd_sample(rows))
		wd_trace(f.conn.db,0,nil,nil)
		testing.expect(t,!info.aggregate)
		counts[i]=info.count
	}
	testing.expect_value(t,counts[0],counts[1])
	testing.expect_value(t,wd_scalar(&f,"SELECT pending_tasks FROM chain_work_rollup WHERE chain_id='chain_a'"),i64(100))
	with_changed_head := wd_work()
	with_changed_head.head_sha=WD_HEAD_C
	before := wd_changes(f.conn.db)
	wd_apply_ok(t,&f,wd_sample([]domain.Work_Observation{with_changed_head}))
	testing.expect_value(t,wd_changes(f.conn.db)-before,i64(1))
	before=wd_changes(f.conn.db)
	for _ in 0..<50 do wd_apply_ok(t,&f,wd_sample([]domain.Work_Observation{with_changed_head}))
	testing.expect_value(t,wd_changes(f.conn.db)-before,i64(0))

	testing.expect(t,exec(&f.conn,"UPDATE chain_work_rollup SET pending_tasks=1 WHERE chain_id='chain_a'"))
	wd_explain(t,&f,WD_RECOUNT,"idx_task_work_state_chain")
	trace: WD_Trace
	wd_trace(f.conn.db,1,wd_test_trace,&trace)
	err := wd_recount(&f.conn,"alice","chain_a")
	wd_trace(f.conn.db,0,nil,nil)
	testing.expect_value(t,err.code,domain.Error_Code.None)
	testing.expect_value(t,trace.count,2)
	testing.expect_value(t,wd_scalar(&f,"SELECT pending_tasks FROM chain_work_rollup WHERE chain_id='chain_a'"),i64(100))
}

@(test)
test_wd_CX_H9_H10_origin_cas_and_integration_dedup :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	wd_apply_ok(t,&f,wd_sample())
	trace: WD_Trace
	wd_trace(f.conn.db,1,wd_test_trace,&trace)
	_, err := wd_exec(&f.conn,WD_ORIGIN,i64(1),"origin/main",WD_HEAD_B,i64(2000))
	wd_trace(f.conn.db,0,nil,nil)
	testing.expect_value(t,trace.count,1)
	testing.expect_value(t,err.code,domain.Error_Code.None)
	stale, _ := wd_exec(&f.conn,WD_ORIGIN,i64(1),"origin/main",WD_HEAD_A,i64(1000))
	testing.expect_value(t,stale,0)
	row := wd_work()
	row.bucket="needs_integration"
	row.cause="conflict"
	row.dest_sha=WD_HEAD_B
	report := wd_sample([]domain.Work_Observation{row})
	wd_apply_ok(t,&f,report)
	before := wd_changes(f.conn.db)
	wd_apply_ok(t,&f,report)
	testing.expect_value(t,wd_changes(f.conn.db)-before,i64(0))
	row.dest_sha=WD_HEAD_C
	wd_apply_ok(t,&f,wd_sample([]domain.Work_Observation{row}))
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM work_integration_events"),i64(2))
	testing.expect_value(t,wd_scalar(&f,"SELECT needs_integration FROM chain_work_rollup"),i64(1))
}

@(test)
test_wd_CX_H11_schema_bounds_and_existing_rows :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	testing.expect(t, migration_applied(&f.conn,"307_work_delivery.sql"))
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM task_chain_directories WHERE destination_ref=''"),i64(3))
	wd_apply_ok(t,&f,wd_sample([]domain.Work_Observation{wd_work()}))
	testing.expect(t,!exec(&f.conn,"UPDATE task_work_refs SET branch=printf('%0256d',1)"))
	testing.expect(t,!exec(&f.conn,"UPDATE task_work_refs SET head_sha=printf('%0256d',1)"))
	testing.expect(t,!exec(&f.conn,"UPDATE vcs_repos SET repo_key=printf('%02049d',1)"))
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM pragma_table_info('task_work_refs') WHERE name IN ('diff','files','ahead','behind','dirty_count')"),i64(0))
}

@(test)
test_wd_owner_scope_and_atomic_foreign_row_rejection :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	mixed := wd_sample([]domain.Work_Observation{wd_work(),wd_work("task_z")})
	err := delivery.apply_report(&f.service,f.bridge,mixed)
	testing.expect_value(t,err.code,domain.Error_Code.Not_Found)
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM vcs_repos"),i64(0))
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM task_work_refs"),i64(0))
	mixed.directory_id="dir_z"
	err=delivery.apply_report(&f.service,f.bridge,mixed)
	testing.expect_value(t,err.code,domain.Error_Code.Not_Found)
	mixed.directory_id="dir_b"
	err=delivery.apply_report(&f.service,f.bridge,mixed)
	testing.expect_value(t,err.code,domain.Error_Code.Not_Found)
	wd_apply_ok(t,&f,wd_sample([]domain.Work_Observation{wd_work()}))
	reg := domain.Work_Registration{directory_id="dir_a",branch="extra"}
	err=delivery.register(&f.service,f.agent,"task_z",reg)
	testing.expect_value(t,err.code,domain.Error_Code.Not_Found)
	err=delivery.register(&f.service,f.agent,"task_0000",reg)
	testing.expect_value(t,err.code,domain.Error_Code.None)
	_,_,err=wd_chain_delivery(&f.conn,"bob","chain_a",{limit=20})
	testing.expect_value(t,err.code,domain.Error_Code.Not_Found)
	_,_,err=wd_task_delivery(&f.conn,"bob","task_0000",{limit=20})
	testing.expect_value(t,err.code,domain.Error_Code.Not_Found)
	chains,_,_ := wd_pending_chains(&f.conn,"bob",{limit=20})
	tasks,_,_ := wd_pending_tasks(&f.conn,"bob","chain_a",{limit=20})
	testing.expect_value(t,len(chains),0)
	testing.expect_value(t,len(tasks),0)
}

@(test)
test_wd_offline_preserves_saved_observation_and_reconnect_recovers :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	report := wd_sample([]domain.Work_Observation{wd_work()})
	wd_apply_ok(t,&f,report)
	before := wd_scalar(&f,"SELECT reported_at FROM task_work_refs")
	testing.expect(t,exec(&f.conn,"UPDATE bridges SET status='offline' WHERE bridge_id='bridge_a'"))
	testing.expect_value(t,wd_scalar(&f,"SELECT unknown FROM chain_work_rollup"),i64(1))
	view,_,err := wd_task_delivery(&f.conn,"alice","task_0000",{limit=20})
	if !testing.expect(t,err.code==.None && len(view.task.refs)==1) do return
	testing.expect(t,view.task.refs[0].offline)
	testing.expect_value(t,view.task.refs[0].bucket,"unknown")
	testing.expect_value(t,view.task.refs[0].device,"Riverwood")
	testing.expect_value(t,view.task.refs[0].head_sha,WD_HEAD_A)
	testing.expect_value(t,wd_scalar(&f,"SELECT reported_at FROM task_work_refs"),before)
	report.kind="full_snapshot"
	wd_apply_ok(t,&f,report)
	testing.expect_value(t,wd_scalar(&f,"SELECT unknown FROM chain_work_rollup"),i64(0))
	testing.expect_value(t,wd_scalar(&f,"SELECT reported_at FROM task_work_refs"),before)
}
