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
	info.aggregate=info.aggregate || (strings.contains(s,"COUNT(") || strings.contains(s,"count(")) || strings.contains(s,"GROUP BY")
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

wd_fixture :: proc(t: ^testing.T, f: ^WD_Fixture, stop_before := "") -> bool {
	opened: bool
	f.conn, opened, _ = open(":memory:")
	if !testing.expect(t, opened) do return false
	migrated, err := run_migrations(&f.conn,stop_before=stop_before)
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
	for hot in ([]string{"SCAN task_work_refs","SCAN chain_work_rollup","SCAN tasks","SCAN t\n","SCAN w\n","SCAN r\n","SCAN wd_inventory_keys","SCAN k\n"}) {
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
	testing.expect_value(t,counts[0],7)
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
	wd_explain(t,&f,WD_DIRECTORY,"SEARCH k USING",true)
	wd_explain(t,&f,WD_VALIDATE_SCOPE,"SEARCH k USING INDEX wd_inventory_live_ref",true)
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
	testing.expect(t, migration_applied(&f.conn,"308_work_delivery.sql"))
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

wd_seed_groups :: proc(t: ^testing.T, f: ^WD_Fixture, n: int) -> bool {
	seed := fmt.tprintf(`
		INSERT OR IGNORE INTO projects(project_id,owner_user_id,name,updated_at)
		VALUES('proj_a','alice','Alpha',''),('proj_b','alice','Beta',''),('proj_foreign','bob','Secret project','');
		WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<%d)
		INSERT OR IGNORE INTO task_chains(chain_id,owner_user_id,title,created_at,updated_at)
		SELECT printf('group_%%04d',i),'alice','Grouped','','2026-12-01T00:00:00Z' FROM n;
		WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<%d)
		INSERT OR IGNORE INTO chat_conversations(conversation_id,owner_user_id,chain_id,project_id,created_at,updated_at)
		SELECT printf('conv_%%04d',i),'alice',printf('group_%%04d',i),
		     CASE i%%2 WHEN 0 THEN 'proj_a' ELSE 'proj_b' END,'','' FROM n;
		INSERT OR IGNORE INTO chat_conversations(conversation_id,owner_user_id,chain_id,project_id,created_at,updated_at)
		VALUES('conv_foreign','bob','chain_z','proj_foreign','','');
	`,n,n)
	return testing.expect(t,exec(&f.conn,seed))
}

@(test)
test_wd_CX_H13_group_totals_and_initial_pages_have_G_plus_one_statements :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	query:=domain.Work_Group_Query{mode=.project,open=true}
	for size in ([?]int{10,1000}) {
		if !wd_seed_groups(t,&f,size) do return
		info: WD_Trace
		wd_trace(f.conn.db,1,wd_test_trace,&info)
		groups,err:=wd_groups(&f.conn,"alice",query,3)
		wd_trace(f.conn.db,0,nil,nil)
		if !testing.expect(t,err.code==.None,err.message) do return
		testing.expect_value(t,len(groups),3)
		testing.expect_value(t,info.count,4)
		for g in groups {
			switch g.group.group_key {
			case "project:":
				testing.expect_value(t,g.group.total,1)
				testing.expect_value(t,g.group.label,"Unassigned")
			case "project:proj_a","project:proj_b":
				testing.expect_value(t,g.group.total,size/2)
				testing.expect_value(t,len(g.group.items),3)
			case:
				testing.expect(t,false,"unexpected or cross-owner group")
			}
		}
	}
	sql,_:=wd_group_totals_query("alice",query)
	wd_explain(t,&f,strings.clone_to_cstring(sql,context.temp_allocator),"SEARCH t USING INDEX idx_work_chain_group_cover",true)
}

@(test)
test_wd_CX_H14_H14b_group_continuations_seek_once_per_project_and_merge :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	for size in ([?]int{12,1000}) {
		if !wd_seed_groups(t,&f,size) do return
		for multi in ([?]bool{false,true}) {
			q:=domain.Work_Group_Query{mode=.project,open=true}
			key:="project:proj_a"
			if multi {
				q.mode=.none
				q.projects=[]string{"proj_a","proj_b"}
				key="all"
			}
			page:=domain.Work_Page_Request{limit=3,total=size}
			first,err:=wd_group_page(&f.conn,"alice",key,q,page)
			if !testing.expect(t,err.code==.None,err.message) do return
			if !testing.expect(t,len(first.group.items)==3 && first.next.id!="") do return
			page.id=first.next.id
			page.at=first.next.at
			info: WD_Trace
			wd_trace(f.conn.db,1,wd_test_trace,&info)
			next,next_err:=wd_group_page(&f.conn,"alice",key,q,page)
			wd_trace(f.conn.db,0,nil,nil)
			if !testing.expect(t,next_err.code==.None,next_err.message) do return
			testing.expect_value(t,info.count,1)
			testing.expect_value(t,len(next.group.items),3)
			before:=first.next.id
			for item in next.group.items {
				testing.expect(t,item.chain_id<before)
				before=item.chain_id
			}
			sql,_:=wd_group_page_query("alice",key,q,page)
			wd_explain(t,&f,strings.clone_to_cstring(sql,context.temp_allocator),"SEARCH t USING INDEX idx_work_chain_group_project",true)
		}
	}
	for test in ([?]struct{q:domain.Work_Group_Query,key,index:string}{
		{{mode=.pending},"no_pending","idx_work_chain_group_pending"},
		{{mode=.active_agents},"active_agents","idx_work_chain_group_active"},
		{{mode=.none,open=true},"all","idx_work_chain_group_open"},
	}) {
		sql,_:=wd_group_page_query("alice",test.key,test.q,{limit=3})
		wd_explain(t,&f,strings.clone_to_cstring(sql,context.temp_allocator),test.index,true)
	}
}

@(test)
test_wd_groups_follow_project_links_and_lifecycle_without_turn_writes :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	if !testing.expect(t,exec(&f.conn,`
		INSERT INTO agent_instances(agent_instance_id,owner_user_id,agent_id,bridge_id,runtime_status,created_at,updated_at)
		VALUES('agent_a','alice','agent','bridge_a','starting','','');
		UPDATE task_chains SET coordinator_agent_instance_id='agent_a' WHERE chain_id='chain_a';
		INSERT INTO task_chain_members(chain_id,agent_instance_id,owner_user_id,created_at) VALUES('chain_a','agent_a','alice','');
		INSERT INTO chat_conversations(conversation_id,owner_user_id,agent_instance_id,project_id,created_at,updated_at)
		VALUES('coordinator_conv','alice','agent_a','proj_a','',''),('foreign_conv','bob','agent_a','proj_foreign','','');
	`)) { return }
	groups,err:=wd_groups(&f.conn,"alice",{mode=.project},5)
	if !testing.expect(t,err.code==.None && len(groups)==1,err.message) do return
	testing.expect_value(t,groups[0].group.group_key,"project:proj_a")
	testing.expect(t,exec(&f.conn,"UPDATE agent_instances SET runtime_status='running' WHERE agent_instance_id='agent_a'"))
	testing.expect_value(t,wd_scalar(&f,"SELECT work_live_agents FROM task_chains WHERE chain_id='chain_a'"),i64(1))
	testing.expect(t,exec(&f.conn,`
		CREATE TEMP TABLE wd_projection_writes(value INTEGER);
		CREATE TEMP TRIGGER wd_projection_probe AFTER UPDATE OF work_live_agents ON task_chains
		BEGIN INSERT INTO wd_projection_writes VALUES(1); END;
	`))
	testing.expect(t,exec(&f.conn,"UPDATE agent_instances SET runtime_status='running',activity_status='working' WHERE agent_instance_id='agent_a'"))
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM wd_projection_writes"),i64(0))
	testing.expect(t,exec(&f.conn,"UPDATE agent_instances SET runtime_status='stopped' WHERE agent_instance_id='agent_a'"))
	testing.expect_value(t,wd_scalar(&f,"SELECT work_live_agents FROM task_chains WHERE chain_id='chain_a'"),i64(0))
	testing.expect(t,exec(&f.conn,"UPDATE chat_conversations SET project_id='proj_b' WHERE conversation_id='coordinator_conv'"))
	groups,err=wd_groups(&f.conn,"alice",{mode=.project},5)
	if !testing.expect(t,err.code==.None && len(groups)==1,err.message) do return
	testing.expect_value(t,groups[0].group.group_key,"project:proj_b")
	testing.expect(t,exec(&f.conn,"UPDATE task_chains SET work_project_id='stale',work_live_agents=1,work_pending=1 WHERE chain_id='chain_a'"))
	snapshot:=wd_sample()
	snapshot.kind="full_snapshot"
	wd_apply_ok(t,&f,snapshot)
	groups,err=wd_groups(&f.conn,"alice",{mode=.project},5)
	if !testing.expect(t,err.code==.None && len(groups)==1,err.message) do return
	testing.expect_value(t,groups[0].group.group_key,"project:proj_b")
	testing.expect_value(t,wd_scalar(&f,"SELECT work_live_agents+work_pending FROM task_chains WHERE chain_id='chain_a'"),i64(0))
}

@(test)
test_wd_chain_lists_keep_task_keys_and_delivery_on_read_pool :: proc(t: ^testing.T) {
	f: Pool_Fixture
	defer pool_fixture_destroy(&f)
	f.path = tmpl_tmp_db_path("wd_chain_read_pool")
	opened: bool
	f.main, opened, _ = open(f.path)
	if !testing.expect(t, opened) do return
	migrated, migration_err := run_migrations(&f.main)
	if !testing.expect(t, migrated, migration_err.message) do return
	seeded := exec(&f.main, `
		PRAGMA journal_mode=WAL;
		INSERT INTO task_chains(chain_id,owner_user_id,title,created_at,updated_at)
		VALUES('wd_chain','owner','Work delivery','','');
		INSERT INTO tasks(task_id,task_key,chain_id,owner_user_id,title,publish_state,state,created_at,updated_at)
		VALUES('task_pending','I1','wd_chain','owner','Pending','published','ready','1',''),
		      ('task_untracked','I2','wd_chain','owner','Untracked','published','done','2','');
		INSERT INTO task_work_state(task_id,owner_user_id,chain_id,bucket)
		VALUES('task_pending','owner','wd_chain',4);
	`)
	if !testing.expect(t, seeded) do return
	if !testing.expect(t, sqlite_read_pool_open(&f.pool, &f.main, 1)) do return

	writer_trace: WD_Trace
	wd_trace(f.main.db, 1, wd_test_trace, &writer_trace)
	defer wd_trace(f.main.db, 0, nil, nil)
	// Request-scoped task rows and their strings live in the request arena.
	context.allocator = context.temp_allocator
	impl: Taskchain_Repo_SQLite
	repo := new_taskchain_repository(&impl, &f.main)
	rows, err := repo.list_tasks_by_chain(repo.ctx, "wd_chain", "owner")
	if !testing.expect(t, err.code == .None && len(rows) == 2, err.message) do return
	testing.expect_value(t, rows[0].task_key, "I1")
	testing.expect_value(t, rows[0].delivery_bucket, "unpushed")
	testing.expect_value(t, rows[1].task_key, "I2")
	testing.expect_value(t, rows[1].delivery_bucket, "")

	candidates, candidate_err := repo.list_placement_candidates_by_chain(repo.ctx, "wd_chain", "owner")
	if !testing.expect(t, candidate_err.code == .None && len(candidates) == 1, candidate_err.message) do return
	testing.expect_value(t, candidates[0].task_key, "I1")
	testing.expect_value(t, candidates[0].delivery_bucket, "")

	groups, group_err := wd_groups(&f.main, "owner", {mode = .project}, 5)
	if !testing.expect(t, group_err.code == .None && len(groups) == 1, group_err.message) do return
	items := groups[0].group.items
	if !testing.expect_value(t, len(items), 1) do return
	testing.expect_value(t, items[0].chain_id, "wd_chain")
	testing.expect_value(t, writer_trace.count, 0)
}

@(test)
test_wd_upgrade_backfills_chain_group_attributes_and_preserves_directories :: proc(t: ^testing.T) {
	f: WD_Fixture
	opened: bool
	f.conn,opened,_=open(":memory:")
	if !testing.expect(t,opened) do return
	defer close(&f.conn)
	migrated,err:=run_migrations(&f.conn,stop_before="308_work_delivery.sql")
	if !testing.expect(t,migrated,err.message) do return
	testing.expect(t, migration_applied(&f.conn, "307_extension_version_sync_0_5_118.sql"))
	testing.expect(t, !migration_applied(&f.conn, "308_work_delivery.sql"))
	ok:=exec(&f.conn,`
		INSERT INTO task_chains(chain_id,owner_user_id,title,created_at,updated_at)
		VALUES('old_chain','owner','Existing','','');
		INSERT INTO task_chain_directories(directory_id,chain_id,owner_user_id,path,created_at,updated_at)
		VALUES('old_dir','old_chain','owner','/kept','','');
		INSERT INTO agent_instances(agent_instance_id,owner_user_id,agent_id,bridge_id,runtime_status,created_at,updated_at)
		VALUES('old_member','owner','agent','bridge','running','','');
		INSERT INTO task_chain_members(chain_id,agent_instance_id,owner_user_id,created_at)
		VALUES('old_chain','old_member','owner','');
		INSERT INTO chat_conversations(conversation_id,owner_user_id,chain_id,project_id,created_at,updated_at)
		VALUES('old_conversation','owner','old_chain','old_project','','');
	`)
	if !testing.expect(t,ok) do return
	migrated,err=run_migrations(&f.conn)
	if !testing.expect(t,migrated,err.message) do return
	wd_migrations := [?]string{"308_work_delivery.sql", "309_work_delivery_inventory.sql", "310_work_delivery_lease.sql", "311_work_delivery_actions.sql"}
	for name in wd_migrations {
		testing.expectf(t, migration_applied(&f.conn, name), "migration %s was not applied", name)
	}
	testing.expect_value(t,wd_scalar(&f,"SELECT work_live_agents FROM task_chains WHERE chain_id='old_chain' AND work_project_id='old_project'"),i64(1))
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM task_chain_directories WHERE directory_id='old_dir' AND path='/kept' AND destination_ref=''"),i64(1))
	migrated,err=run_migrations(&f.conn)
	testing.expect(t,migrated,err.message)
	testing.expect_value(t,wd_scalar(&f,"SELECT work_live_agents FROM task_chains WHERE chain_id='old_chain'"),i64(1))
}

@(test)
test_wd_worst_bucket_across_clones_stops_tracking_only_when_all_land :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	clone_a:=wd_work()
	clone_b:=wd_work()
	clone_b.bucket="needs_integration"
	clone_b.cause="diverged"
	clone_b.dest_sha=WD_HEAD_B
	report_a:=wd_sample([]domain.Work_Observation{clone_a})
	report_b:=wd_sample([]domain.Work_Observation{clone_b})
	report_b.directory_id="dir_b"
	bridge_b:=f.bridge
	bridge_b.bridge_id="bridge_b"
	wd_apply_ok(t,&f,report_a)
	err:=delivery.apply_report(&f.service,bridge_b,report_b)
	if !testing.expect(t,err.code==.None,err.message) do return
	view,_,read_err:=wd_task_delivery(&f.conn,"alice","task_0000",{limit=5})
	if !testing.expect(t,read_err.code==.None && len(view.task.refs)==2,read_err.message) do return
	testing.expect_value(t,view.task.bucket,"needs_integration")
	testing.expect(t,view.task.refs[0].clone_id!=view.task.refs[1].clone_id)
	testing.expect_value(t,wd_scalar(&f,"SELECT pending_tasks FROM chain_work_rollup WHERE chain_id='chain_a'"),i64(1))
	report_a.rows[0].bucket="landed"
	before:=wd_changes(f.conn.db)
	wd_apply_ok(t,&f,report_a)
	testing.expect_value(t,wd_changes(f.conn.db)-before,i64(1))
	testing.expect_value(t,wd_scalar(&f,"SELECT needs_integration FROM chain_work_rollup WHERE chain_id='chain_a'"),i64(1))
	report_b.rows[0].bucket="landed"
	report_b.rows[0].cause=""
	err=delivery.apply_report(&f.service,bridge_b,report_b)
	testing.expect(t,err.code==.None,err.message)
	testing.expect_value(t,wd_scalar(&f,"SELECT pending_tasks FROM chain_work_rollup WHERE chain_id='chain_a'"),i64(0))
	testing.expect_value(t,wd_scalar(&f,"SELECT landed FROM chain_work_rollup WHERE chain_id='chain_a'"),i64(1))
	testing.expect_value(t,wd_scalar(&f,"SELECT work_pending FROM task_chains WHERE chain_id='chain_a'"),i64(0))
	before=wd_changes(f.conn.db)
	report_a.rows[0].bucket="uncommitted"
	wd_apply_ok(t,&f,report_a)
	testing.expect_value(t,wd_changes(f.conn.db)-before,i64(0))
}

@(test)
test_wd_ref_swaps_compare_only_pre_report_and_final_worst_bucket :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	a:=wd_work()
	b:=wd_work()
	b.branch="ticket/second"
	b.bucket="not_landed"
	wd_apply_ok(t,&f,wd_sample([]domain.Work_Observation{a,b}))
	ok:=exec(&f.conn,`
		UPDATE chain_work_rollup SET updated_at=123 WHERE chain_id='chain_a';
		CREATE TEMP TABLE wd_rollup_writes(value INTEGER);
		CREATE TEMP TRIGGER wd_rollup_probe AFTER UPDATE ON chain_work_rollup
		BEGIN INSERT INTO wd_rollup_writes VALUES(1); END;
	`)
	if !testing.expect(t,ok) do return
	swapped_a,swapped_b:=a,b
	swapped_a.bucket="not_landed"
	swapped_b.bucket="unpushed"
	for reverse in ([?]bool{false,true}) {
		wd_apply_ok(t,&f,wd_sample([]domain.Work_Observation{a,b}))
		swap:=[?]domain.Work_Observation{swapped_a,swapped_b}
		if reverse do swap[0],swap[1]=swap[1],swap[0]
		before:=wd_changes(f.conn.db)
		wd_apply_ok(t,&f,wd_sample(swap[:]))
		testing.expect_value(t,wd_changes(f.conn.db)-before,i64(2))
		testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM wd_rollup_writes"),i64(0))
		testing.expect_value(t,wd_scalar(&f,"SELECT updated_at FROM chain_work_rollup WHERE chain_id='chain_a'"),i64(123))
		testing.expect_value(t,wd_scalar(&f,"SELECT bucket FROM task_work_state WHERE task_id='task_0000'"),i64(4))
	}
	wd_explain(t,&f,WD_REFRESH_TASK_STATES,"idx_work_refs_worst")
	swapped_a.bucket="uncommitted"
	wd_apply_ok(t,&f,wd_sample([]domain.Work_Observation{swapped_a,swapped_b}))
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM wd_rollup_writes"),i64(1))
}

@(test)
test_wd_first_unknown_observation_stamps_registered_pointer_without_replay_writes :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	wd_apply_ok(t,&f,wd_sample())
	err:=delivery.register(&f.service,f.agent,"task_0000",{directory_id="dir_a",branch="missing"})
	if !testing.expect(t,err.code==.None,err.message) do return
	testing.expect_value(t,wd_scalar(&f,"SELECT reported_at FROM task_work_refs WHERE branch='missing'"),i64(0))
	row:=domain.Work_Observation{task_id="task_0000",branch="missing",bucket="unknown"}
	report:=wd_sample([]domain.Work_Observation{row})
	report.kind="full_snapshot"
	before:=wd_changes(f.conn.db)
	wd_apply_ok(t,&f,report)
	testing.expect_value(t,wd_changes(f.conn.db)-before,i64(1))
	stamp:=wd_scalar(&f,"SELECT reported_at FROM task_work_refs WHERE branch='missing'")
	testing.expect(t,stamp>0)
	view,_,read_err:=wd_task_delivery(&f.conn,"alice","task_0000",{limit=5})
	if !testing.expect(t,read_err.code==.None && len(view.task.refs)==1,read_err.message) do return
	testing.expect(t,view.task.refs[0].reported_at!="")
	before=wd_changes(f.conn.db)
	wd_apply_ok(t,&f,report)
	testing.expect_value(t,wd_changes(f.conn.db)-before,i64(0))
	testing.expect_value(t,wd_scalar(&f,"SELECT reported_at FROM task_work_refs WHERE branch='missing'"),stamp)
}

@(test)
test_wd_ref_directory_disambiguates_same_named_destinations_and_origin_tips :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	report_a:=wd_sample([]domain.Work_Observation{wd_work()})
	report_a.origin_tip=domain.Work_Origin_Tip{sha=WD_HEAD_B,fetched_at="2026-12-03T17:00:00Z"}
	wd_apply_ok(t,&f,report_a)
	report_b:=wd_sample([]domain.Work_Observation{wd_work()})
	report_b.directory_id="dir_b"
	report_b.repo.remote_url_norm="https://example.org/other"
	report_b.origin_tip=domain.Work_Origin_Tip{sha=WD_HEAD_C,fetched_at="2026-12-03T17:30:00Z"}
	bridge_b:=f.bridge
	bridge_b.bridge_id="bridge_b"
	err:=delivery.apply_report(&f.service,bridge_b,report_b)
	if !testing.expect(t,err.code==.None,err.message) do return
	view,_,read_err:=wd_chain_delivery(&f.conn,"alice","chain_a",{limit=5})
	if !testing.expect(t,read_err.code==.None && len(view.items)==1 && len(view.directories)==2,read_err.message) do return
	tips:=make(map[string]string,context.temp_allocator)
	for directory in view.directories {
		testing.expect_value(t,directory.destination_ref,"origin/main")
		tips[directory.directory_id]=directory.origin_sha
	}
	refs:=view.items[0].refs
	if !testing.expect_value(t,len(refs),2) do return
	for ref in refs {
		testing.expect_value(t,ref.destination_ref,"origin/main")
		if ref.bridge_id=="bridge_a" {
			testing.expect_value(t,ref.directory_id,"dir_a")
			testing.expect_value(t,tips[ref.directory_id],WD_HEAD_B)
		} else {
			testing.expect_value(t,ref.directory_id,"dir_b")
			testing.expect_value(t,tips[ref.directory_id],WD_HEAD_C)
		}
	}
}

@(test)
test_wd_directory_remaps_keep_ref_origin_on_original_clone :: proc(t: ^testing.T) {
	for move_bridge in ([?]bool{false,true}) {
		f: WD_Fixture
		defer close(&f.conn)
		if !wd_fixture(t,&f) do return
		second_bridge := f.bridge
		if move_bridge {
			second_bridge.bridge_id="bridge_b"
		} else {
			// Two distinct clones on one device, so changing just path is enough.
			if !testing.expect(t,exec(&f.conn,"UPDATE task_chain_directories SET bridge_id='bridge_a',path='/other' WHERE directory_id='dir_b'")) do return
		}
		a:=wd_sample([]domain.Work_Observation{wd_work()})
		a.origin_tip=domain.Work_Origin_Tip{sha=WD_HEAD_B,fetched_at="2026-12-03T17:00:00Z"}
		wd_apply_ok(t,&f,a)
		b:=wd_sample([]domain.Work_Observation{wd_work()})
		b.directory_id="dir_b"
		b.repo.remote_url_norm="https://example.org/other"
		b.origin_tip=domain.Work_Origin_Tip{sha=WD_HEAD_C,fetched_at="2026-12-03T17:30:00Z"}
		err:=delivery.apply_report(&f.service,second_bridge,b)
		if !testing.expect(t,err.code==.None,err.message) do return

		impl: Taskchain_Repo_SQLite
		repo:=new_taskchain_repository(&impl,&f.conn)
		first,ok,get_err:=iface.taskchain_get_directory(&repo,"dir_a","chain_a","alice")
		if !testing.expect(t,ok,get_err.message) do return
		second,ok_b,get_err_b:=iface.taskchain_get_directory(&repo,"dir_b","chain_a","alice")
		if !testing.expect(t,ok_b,get_err_b.message) do return
		first.path=second.path
		first.bridge_id=second.bridge_id
		_,saved,save_err:=iface.taskchain_save_directory(&repo,first)
		if !testing.expect(t,saved,save_err.message) do return
		testing.expect_value(t,wd_scalar(&f,"SELECT pending_tasks FROM chain_work_rollup WHERE chain_id='chain_a'"),i64(1))

		chain,_,read_err:=wd_chain_delivery(&f.conn,"alice","chain_a",{limit=5})
		if !testing.expect(t,read_err.code==.None && len(chain.items)==1 && len(chain.directories)==2,read_err.message) do return
		task,_,task_err:=wd_task_delivery(&f.conn,"alice","task_0000",{limit=5})
		if !testing.expect(t,task_err.code==.None,task_err.message) do return
		current_clone: i64
		for directory in chain.directories {
			testing.expect_value(t,directory.origin_sha,WD_HEAD_C)
			testing.expect_value(t,directory.destination_ref,"origin/main")
			if directory.directory_id=="dir_a" do current_clone=directory.clone_id
		}
		testing.expect(t,current_clone>0)
		for refs in ([?][]domain.Work_Read_Ref{chain.items[0].refs,task.task.refs}) {
			if !testing.expect_value(t,len(refs),2) do return
			for ref in refs {
				testing.expect_value(t,ref.destination_ref,"origin/main")
				if ref.directory_id=="dir_a" {
					testing.expect(t,ref.clone_id!=current_clone)
					testing.expect_value(t,ref.origin_sha,WD_HEAD_B)
					testing.expect_value(t,ref.origin_fetched_at,"2026-12-03T17:00:00Z")
				} else {
					testing.expect_value(t,ref.directory_id,"dir_b")
					testing.expect_value(t,ref.clone_id,current_clone)
					testing.expect_value(t,ref.origin_sha,WD_HEAD_C)
				}
			}
		}
	}
}

wd_test_move_directory :: proc(f: ^WD_Fixture, bridge, path: string) -> (bool, domain.Domain_Error) {
	// Directory snapshots own strings that are only needed within this test.
	context.allocator=context.temp_allocator
	impl: Taskchain_Repo_SQLite
	repo := new_taskchain_repository(&impl,&f.conn)
	dir,found,get_err := iface.taskchain_get_directory(&repo,"dir_a","chain_a","alice")
	if !found do return false,get_err
	dir.bridge_id,dir.path=bridge,path
	_,saved,save_err := iface.taskchain_save_directory(&repo,dir)
	return saved,save_err
}

@(test)
test_wd_registration_replay_follows_current_directory_mapping :: proc(t: ^testing.T) {
	cases := [?]struct { name, bridge, path: string }{
		{"path only", "bridge_a", "/moved"},
		{"bridge only", "bridge_b", "/repo"},
		{"bridge and path", "bridge_b", "/moved"},
	}
	for tc, i in cases {
		f: WD_Fixture
		defer close(&f.conn)
		if !wd_fixture(t,&f) do return
		if i==0 {
			wd_explain(t,&f,WD_REGISTER,"sqlite_autoindex_vcs_clones_1")
			wd_explain(t,&f,WD_REGISTER_REPLAY,"sqlite_autoindex_vcs_clones_1")
		}
		original := wd_sample()
		wd_apply_ok(t,&f,original)
		reg := domain.Work_Registration{directory_id="dir_a",branch="ticket/first",base_sha=WD_HEAD_A}
		err := delivery.register(&f.service,f.agent,"task_0000",reg)
		if !testing.expectf(t,err.code==domain.Error_Code.None,"%s: expected %v, got %v (%s)",tc.name,domain.Error_Code.None,err.code,err.message) do return

		saved,save_err := wd_test_move_directory(&f,tc.bridge,tc.path)
		if !testing.expect(t,saved,save_err.message) do return
		agent, bridge := f.agent, f.bridge
		agent.bridge_id,bridge.bridge_id=tc.bridge,tc.bridge

		// An existing registration on the old clone is not proof of one at
		// the new location. Only a report establishes the newly mapped clone.
		before := wd_changes(f.conn.db)
		err=delivery.register(&f.service,agent,"task_0000",reg)
		testing.expectf(t,err.code==domain.Error_Code.Not_Found,"%s: expected %v, got %v (%s)",tc.name,domain.Error_Code.Not_Found,err.code,err.message)
		testing.expect_value(t,wd_changes(f.conn.db),before)
		current := original
		current.repo.remote_url_norm="https://example.org/moved"
		err=delivery.apply_report(&f.service,bridge,current)
		if !testing.expectf(t,err.code==domain.Error_Code.None,"%s: expected %v, got %v (%s)",tc.name,domain.Error_Code.None,err.code,err.message) do return
		reg.base_sha=WD_HEAD_B
		err=delivery.register(&f.service,agent,"task_0000",reg)
		if !testing.expectf(t,err.code==domain.Error_Code.None,"%s: expected %v, got %v (%s)",tc.name,domain.Error_Code.None,err.code,err.message) do return

		before=wd_changes(f.conn.db)
		err=delivery.register(&f.service,agent,"task_0000",reg)
		testing.expectf(t,err.code==domain.Error_Code.None,"%s: expected %v, got %v (%s)",tc.name,domain.Error_Code.None,err.code,err.message)
		reg.base_sha=WD_HEAD_A
		err=delivery.register(&f.service,agent,"task_0000",reg)
		testing.expectf(t,err.code==domain.Error_Code.Conflict,"%s: expected %v, got %v (%s)",tc.name,domain.Error_Code.Conflict,err.code,err.message)
		foreign_agent := agent
		foreign_agent.user_id="bob"
		err=delivery.register(&f.service,foreign_agent,"task_0000",reg)
		testing.expectf(t,err.code==domain.Error_Code.Not_Found,"%s: expected %v, got %v (%s)",tc.name,domain.Error_Code.Not_Found,err.code,err.message)
		if tc.bridge!=f.agent.bridge_id {
			err=delivery.register(&f.service,f.agent,"task_0000",reg)
			testing.expectf(t,err.code==domain.Error_Code.Not_Found,"%s: expected %v, got %v (%s)",tc.name,domain.Error_Code.Not_Found,err.code,err.message)
		}
		err=delivery.apply_report(&f.service,f.bridge,original)
		want := domain.Error_Code.Conflict if tc.bridge==f.bridge.bridge_id else domain.Error_Code.Not_Found
		testing.expectf(t,err.code==want,"%s: expected %v, got %v (%s)",tc.name,want,err.code,err.message)
		testing.expect_value(t,wd_changes(f.conn.db),before)

		saved,save_err=wd_test_move_directory(&f,f.bridge.bridge_id,"/repo")
		if !testing.expect(t,saved,save_err.message) do return
		before=wd_changes(f.conn.db)
		err=delivery.register(&f.service,f.agent,"task_0000",reg)
		testing.expectf(t,err.code==domain.Error_Code.None,"%s: expected %v, got %v (%s)",tc.name,domain.Error_Code.None,err.code,err.message)
		reg.base_sha=WD_HEAD_B
		err=delivery.register(&f.service,f.agent,"task_0000",reg)
		testing.expectf(t,err.code==domain.Error_Code.Conflict,"%s: expected %v, got %v (%s)",tc.name,domain.Error_Code.Conflict,err.code,err.message)
		testing.expect_value(t,wd_changes(f.conn.db),before)
		testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM task_work_refs"),i64(2))
		testing.expect_value(t,wd_scalar(&f,"SELECT pending_tasks FROM chain_work_rollup WHERE chain_id='chain_a'"),i64(1))
	}
}

@(test)
test_wd_CX_H16_H17_inventory_keyset_and_unchanged_at_two_scales :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	wd_apply_ok(t,&f,wd_sample())
	wd_explain(t,&f,WD_INVENTORY_CLOCK,"SEARCH wd_inventory_clock USING PRIMARY KEY",true)
	wd_explain(t,&f,WD_INVENTORY_FULL,"SEARCH k USING INDEX wd_inventory_full",true)
	wd_explain(t,&f,WD_INVENTORY_DELTA,"SEARCH k USING INDEX wd_inventory_delta",true)
	for scale in ([]int{10,1000}) {
		seed := fmt.tprintf(`WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<%d)
		 INSERT OR IGNORE INTO tasks(task_id,chain_id,owner_user_id,title,created_at,updated_at)
		 SELECT printf('inv_%%04d',i),'chain_a','alice','Inventory','','' FROM n;
		 INSERT OR IGNORE INTO task_work_refs(task_id,clone_id,directory_id,branch,base_sha,head_sha,bucket,cause,flags,reported_at,bridge_id)
		 SELECT t.task_id,c.clone_id,'dir_a','missing/ref','','',2,0,0,0,c.bridge_id
		 FROM tasks t CROSS JOIN vcs_clones c WHERE t.task_id GLOB 'inv_*' AND c.bridge_id='bridge_a';`,scale)
		if !testing.expect(t,exec(&f.conn,seed)) do return
		trace: WD_Trace
		wd_trace(f.conn.db,1,wd_test_trace,&trace)
		full, cursor, err := wd_inventory(&f.conn,"alice","bridge_a",{since=-1,limit=3})
		testing.expect_value(t,trace.count,2)
		testing.expect_value(t,err.code,domain.Error_Code.None)
		if !testing.expect_value(t,len(full.items),3) do return
		testing.expect_value(t,full.items[0].path,"/repo")
		testing.expect_value(t,full.items[1].head_sha,"")
		testing.expect_value(t,full.items[1].bucket,"unknown")
		testing.expect(t,cursor.directory_id!="")
		trace={}
		next, _, page_err := wd_inventory(&f.conn,"alice","bridge_a",{since=-1,limit=3,after=cursor})
		testing.expect_value(t,trace.count,2)
		testing.expect_value(t,page_err.code,domain.Error_Code.None)
		if testing.expect_value(t,len(next.items),3) do testing.expect(t,next.items[0].task_id>full.items[2].task_id)
		trace={}
		empty, _, poll_err := wd_inventory(&f.conn,"alice","bridge_a",{since=full.inventory_revision,limit=3})
		testing.expect_value(t,trace.count,1)
		testing.expect_value(t,poll_err.code,domain.Error_Code.None)
		testing.expect_value(t,len(empty.items),0)
		wd_trace(f.conn.db,0,nil,nil)
	}
}

@(test)
test_wd_inventory_tombstones_owner_bridge_and_path_scope :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	wd_apply_ok(t,&f,wd_sample())
	reg_err := delivery.register(&f.service,f.agent,"task_0000",{directory_id="dir_a",branch="not-on-disk",base_sha=WD_HEAD_A})
	testing.expect_value(t,reg_err.code,domain.Error_Code.None)
	before, _, read_err := wd_inventory(&f.conn,"alice","bridge_a",{since=-1,limit=10})
	testing.expect_value(t,read_err.code,domain.Error_Code.None)
	if !testing.expect_value(t,len(before.items),2) do return
	testing.expect(t,before.items[1].manual)
	testing.expect_value(t,before.items[1].branch,"not-on-disk")
	foreign_owner, _, _ := wd_inventory(&f.conn,"bob","bridge_a",{since=-1,limit=10})
	testing.expect_value(t,len(foreign_owner.items),0)
	foreign_bridge, _, _ := wd_inventory(&f.conn,"alice","bridge_b",{since=-1,limit=10})
	if !testing.expect_value(t,len(foreign_bridge.items),1) do return
	testing.expect_value(t,foreign_bridge.items[0].directory_id,"dir_b")
	testing.expect(t,exec(&f.conn,`UPDATE task_chain_directories SET bridge_id='bridge_b',path='/moved' WHERE directory_id='dir_a';`))
	old, _, _ := wd_inventory(&f.conn,"alice","bridge_a",{since=before.inventory_revision,limit=10})
	if !testing.expect_value(t,len(old.items),2) do return
	for tombstone in old.items {
		testing.expect(t,tombstone.removed)
		testing.expect_value(t,tombstone.path,"")
		testing.expect_value(t,tombstone.base_sha,"")
	}
	moved, _, _ := wd_inventory(&f.conn,"alice","bridge_b",{since=foreign_bridge.inventory_revision,limit=10})
	if !testing.expect_value(t,len(moved.items),1) do return
	testing.expect_value(t,moved.items[0].path,"/moved")
	testing.expect(t,exec(&f.conn,`UPDATE task_chain_directories SET bridge_id='bridge_a',path='/repo' WHERE directory_id='dir_a';`))
	back, _, _ := wd_inventory(&f.conn,"alice","bridge_a",{since=old.inventory_revision,limit=10})
	if !testing.expect_value(t,len(back.items),2) do return
	testing.expect(t,back.items[1].manual)
	testing.expect_value(t,back.items[1].branch,"not-on-disk")
	testing.expect(t,exec(&f.conn,`DELETE FROM tasks WHERE task_id='task_0000';`))
	deleted, _, _ := wd_inventory(&f.conn,"alice","bridge_a",{since=back.inventory_revision,limit=10})
	if !testing.expect_value(t,len(deleted.items),1) do return
	testing.expect(t,deleted.items[0].removed)
	testing.expect_value(t,deleted.items[0].task_id,"task_0000")
}

@(test)
test_wd_CX_H6_lifecycle_checkpoint_is_one_indexed_statement_per_stage :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	created := domain.Work_Registration{
		directory_id="dir_a", branch="heimdall/task_0000", base_sha=WD_HEAD_A,
		base_source="remote_tracking_fallback", destination_ref="origin/main", repo=wd_sample().repo,
		creation_id="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
	}
	err := delivery.register_created(&f.service,f.bridge,"task_0000",created)
	if !testing.expect(t,err.code==.None,err.message) do return
	testing.expect_value(t,wd_scalar(&f,"SELECT flags FROM task_work_refs"),i64(2))
	err=delivery.register_created(&f.service,f.bridge,"task_0000",created)
	testing.expect(t,err.code==.None,err.message)
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM task_work_refs"),i64(1))
	row:=wd_work()
	row.branch=created.branch
	inventory,_,inventory_err:=wd_inventory(&f.conn,"alice","bridge_a",{since=-1,limit=10})
	if !testing.expect(t,inventory_err.code==.None,inventory_err.message) do return
	report:=wd_sample({row})
	report.inventory_revision=inventory.inventory_revision
	wd_apply_ok(t,&f,report)
	testing.expect_value(t,wd_scalar(&f,"SELECT flags FROM task_work_refs"),i64(0))
	testing.expect_value(t,wd_scalar(&f,"SELECT base_source FROM task_work_refs"),i64(2))
	wd_explain(t,&f,WD_CHECKPOINT_EXACT,"SEARCH w USING PRIMARY KEY")
	wd_explain(t,&f,WD_CHECKPOINT_DONE,"idx_work_checkpoint_submission",true)
	for scale in ([?]int{10,1000}) {
		seed:=fmt.tprintf(`WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<%d)
			INSERT OR IGNORE INTO tasks(task_id,chain_id,owner_user_id,title,created_at,updated_at)
			SELECT printf('noise_%%04d',i),'chain_a','alice','Noise','','' FROM n;
			INSERT OR IGNORE INTO task_work_refs(task_id,clone_id,directory_id,branch,base_sha,head_sha,bucket,cause,flags,reported_at,bridge_id)
			SELECT t.task_id,w.clone_id,w.directory_id,w.branch,w.base_sha,w.head_sha,w.bucket,w.cause,w.flags,w.reported_at,w.bridge_id
			FROM tasks t JOIN task_work_refs w ON w.task_id='task_0000' WHERE t.task_id GLOB 'noise_*';`,scale)
		if !testing.expect(t,exec(&f.conn,seed)) do return
		u, ok, begin_err := iface.unit_of_work_begin(&f.factory)
		if !testing.expect(t,ok,begin_err.message) do return
		defer iface.unit_of_work_rollback(&u)
		for stage in ([?]string{"submit","done","lease_end"}) {
			input := domain.Work_Checkpoint_Input{
				owner="alice",task="task_0000",bridge="bridge_a",branch=created.branch,
				path="/repo/.heimdall/worktrees/task_0000" if stage=="submit" else "",
				release_id="lease_budget" if stage=="lease_end" else "",
				head=WD_HEAD_B if stage=="submit" else "",stage=stage,at=1_800_000_000_000,event_id=0 if stage=="lease_end" else i64(scale),
			}
			trace: WD_Trace
			wd_trace(f.conn.db,1,wd_test_trace,&trace)
			err=u.repos.work_delivery.checkpoint(u.repos.work_delivery.ctx,input)
			wd_trace(f.conn.db,0,nil,nil)
			testing.expect(t,err.code==.None,err.message)
			testing.expect_value(t,trace.count,1)
		}
		_,err=iface.unit_of_work_commit(&u)
		u={}
		testing.expect(t,err.code==.None,err.message)
	}
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM task_work_checkpoints"),i64(5))
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM task_work_checkpoints WHERE stage IN ('submit','done') AND head_sha='" + WD_HEAD_B + "'"),i64(4))
}

@(test)
test_wd_explicit_path_registers_without_placing_the_task :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	reg:=domain.Work_Registration{path="/actual/task-worktree",branch="ticket/work",base_sha=WD_HEAD_A,repo=wd_sample().repo}
	err:=delivery.register(&f.service,f.agent,"task_0000",reg)
	testing.expect(t,err.code==.None,err.message)
	ref, read_err:=f.repos.work_delivery.find_worktree(f.repos.work_delivery.ctx,"alice","task_0000","bridge_a")
	testing.expect(t,read_err.code==.None,read_err.message)
	testing.expect_value(t,ref.path,reg.path)
	testing.expect_value(t,ref.branch,reg.branch)
	wrong, _:=f.repos.work_delivery.find_worktree(f.repos.work_delivery.ctx,"alice","task_0000","bridge_b")
	testing.expect_value(t,wrong.path,"")
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM task_chain_directories"),i64(3))
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM task_work_refs WHERE directory_id IS NULL AND base_source=0"),i64(1))
}

@(test)
test_wd_lifecycle_migration_preserves_refs_and_inventory :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f,stop_before="310_work_delivery_lease.sql") do return
	old_data := exec(&f.conn,`
		INSERT INTO vcs_repos(repo_id,owner_user_id,repo_key,provider) VALUES(31,'alice','https://example.org/work','git');
		INSERT INTO vcs_clones(clone_id,repo_id,bridge_id,path) VALUES(31,31,'bridge_a','/repo');
		INSERT INTO task_work_refs(task_id,clone_id,directory_id,branch,base_sha,head_sha,bucket,cause,flags,reported_at)
		VALUES('task_0000',31,'dir_a','ticket/first','','aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',4,0,0,1);
		INSERT INTO task_work_state(task_id,owner_user_id,chain_id,bucket) VALUES('task_0000','alice','chain_a',4);
		INSERT INTO task_work_checkpoints(task_id,clone_id,branch,stage,recorded_at,head_sha,bucket)
		VALUES('task_0000',31,'ticket/first','submit',100,'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',4);
	`)
	if !testing.expect(t,old_data) do return
	membership := wd_scalar(&f,"SELECT count(*) FROM wd_inventory_keys WHERE task='task_0000' AND removed=0")
	testing.expect_value(t,membership,i64(1))
	migrated, err := run_migrations(&f.conn)
	if !testing.expect(t,migrated,err.message) do return
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM task_work_refs WHERE task_id='task_0000' AND directory_id='dir_a' AND bucket=4 AND base_source=0"),i64(1))
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM wd_inventory_keys WHERE task='task_0000' AND removed=0"),membership)
	testing.expect_value(t,wd_scalar(&f,"SELECT pending_tasks FROM chain_work_rollup WHERE chain_id='chain_a'"),i64(1))
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM task_work_checkpoints WHERE event_id=0 AND recorded_at=100000"),i64(1))
	testing.expect(t,exec(&f.conn,"DELETE FROM task_work_refs WHERE task_id='task_0000'"))
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM wd_inventory_keys WHERE task='task_0000' AND removed=1"),membership)
}

@(test)
test_wd_CX_H6_checkpoint_vm_steps_are_bounded_on_the_same_task :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	target := wd_work()
	target.branch="zz/target"
	wd_apply_ok(t,&f,wd_sample({target}))
	wd_explain(t,&f,WD_CHECKPOINT_EXACT,"SEARCH w USING PRIMARY KEY")
	wd_explain(t,&f,WD_CHECKPOINT_BRIDGE,"idx_work_refs_task_bridge_branch")
	baseline: [4]int
	for scale in ([?]int{10,1000}) {
		seed:=fmt.tprintf(`WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<%d)
			INSERT OR IGNORE INTO task_work_refs(task_id,clone_id,directory_id,branch,base_sha,head_sha,bucket,cause,flags,reported_at,bridge_id)
			SELECT 'task_0000',c.clone_id,'dir_a',printf('noise/%%04d',i),'','',2,0,0,0,c.bridge_id
			FROM n CROSS JOIN vcs_clones c WHERE c.bridge_id='bridge_a';`,scale)
		if !testing.expect(t,exec(&f.conn,seed)) do return
		Test :: struct { sql: cstring, path, branch: string, changes: int }
		for probe,i in ([?]Test{
			{WD_CHECKPOINT_EXACT,"/repo","zz/target",1},
			{WD_CHECKPOINT_EXACT,"/repo","zz/missing",0},
			{WD_CHECKPOINT_CLONE,"/repo","",0},
			{WD_CHECKPOINT_BRIDGE,"","",0},
		}) {
			args := [?]WD_Arg{"alice","task_0000","bridge_a",probe.path,probe.branch,"submit",i64(1000),"","",i64(scale*10+i+1),""}
			stmt, err:=wd_prepare(&f.conn,probe.sql,args[:])
			if !testing.expect(t,err.code==.None,err.message) do return
			rc, changes:=step_changes(f.conn.db,stmt)
			vm:=int(sqlite3_stmt_status(stmt,SQLITE_STMTSTATUS_VM_STEP,0))
			sqlite3_finalize(stmt)
			testing.expect_value(t,rc,SQLITE_DONE)
			testing.expect_value(t,changes,probe.changes)
			if scale==10 do baseline[i]=vm
			if scale==1000 do fmt.printfln("checkpoint probe %d VM steps at 10 / 1000 refs: %d / %d",i,baseline[i],vm)
			testing.expectf(t,vm<=baseline[i]+8,"probe %d: %d VM steps at %d refs vs baseline %d",i,vm,scale,baseline[i])
		}
	}
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM task_work_checkpoints WHERE recorded_at=1000"),i64(2))
}

@(test)
test_wd_reopen_replaces_only_the_predecessor_creation_and_revives_inventory :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	old := domain.Work_Registration{
		directory_id="dir_a",branch="heimdall/task_0000",base_sha=WD_HEAD_A,base_source="remote_tracking_fallback",
		destination_ref="origin/main",repo=wd_sample().repo,creation_id="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
	}
	err := delivery.register_created(&f.service,f.bridge,"task_0000",old)
	if !testing.expect(t,err.code==.None,err.message) do return
	landed := wd_work()
	landed.branch,landed.base_sha,landed.bucket=old.branch,old.base_sha,"landed"
	view, _, read_err := wd_inventory(&f.conn,"alice","bridge_a",{since=-1,limit=10})
	testing.expect(t,read_err.code==.None,read_err.message)
	high := view.inventory_revision
	landed_report := wd_sample({landed})
	landed_report.inventory_revision=high
	wd_apply_ok(t,&f,landed_report)

	fresh := old
	fresh.creation_id="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
	fresh.previous_creation_id=old.creation_id
	fresh.base_sha,fresh.base_source=WD_HEAD_B,"origin_fetched"
	err=delivery.register_created(&f.service,f.bridge,"task_0000",fresh)
	if !testing.expect(t,err.code==.None,err.message) do return
	view, _, read_err=wd_inventory(&f.conn,"alice","bridge_a",{since=high,limit=10})
	if !testing.expect(t,read_err.code==.None && len(view.items)==1,read_err.message) do return
	testing.expect_value(t,view.items[0].creation_id,fresh.creation_id)
	testing.expect_value(t,view.items[0].bucket,"unknown")
	testing.expect_value(t,view.items[0].head_sha,WD_HEAD_B)
	testing.expect_value(t,wd_scalar(&f,"SELECT base_source FROM task_work_refs"),i64(1))
	testing.expect_value(t,wd_scalar(&f,"SELECT pending_tasks FROM chain_work_rollup"),i64(1))
	high=view.inventory_revision
	err=delivery.register_created(&f.service,f.bridge,"task_0000",fresh)
	testing.expect(t,err.code==.None,err.message)
	err=delivery.register_created(&f.service,f.bridge,"task_0000",old)
	testing.expect_value(t,err.code,domain.Error_Code.Conflict)
	landed_report.inventory_revision=high
	err=delivery.apply_report(&f.service,f.bridge,landed_report)
	testing.expect(t,err.code!=.None,"an incorrect base is rejected even with the current watermark")
	view,_,read_err=wd_inventory(&f.conn,"alice","bridge_a",{since=high,limit=10})
	testing.expect(t,read_err.code==.None && view.inventory_revision==high && len(view.items)==0,read_err.message)
}

@(test)
test_wd_same_base_reopen_rejects_in_flight_landed_report :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	old := domain.Work_Registration{
		directory_id="dir_a",branch="heimdall/task_0000",base_sha=WD_HEAD_A,base_source="origin_fetched",
		destination_ref="origin/main",repo=wd_sample().repo,creation_id="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
	}
	err := delivery.register_created(&f.service,f.bridge,"task_0000",old)
	if !testing.expect(t,err.code==.None,err.message) do return
	view,_,read_err := wd_inventory(&f.conn,"alice","bridge_a",{since=-1,limit=10})
	if !testing.expect(t,read_err.code==.None,read_err.message) do return
	old_row := domain.Work_Observation{task_id="task_0000",branch=old.branch,base_sha=old.base_sha,head_sha=WD_HEAD_B,bucket="landed"}
	stale := wd_sample({old_row})
	stale.inventory_revision=view.inventory_revision
	// The original report really lands the task before the branch is recreated.
	wd_apply_ok(t,&f,stale)
	testing.expect_value(t,wd_scalar(&f,"SELECT landed FROM chain_work_rollup"),i64(1))

	fresh := old
	fresh.creation_id="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
	fresh.previous_creation_id=old.creation_id
	err=delivery.register_created(&f.service,f.bridge,"task_0000",fresh)
	if !testing.expect(t,err.code==.None,err.message) do return

	// The old scanner retries before it has read the new inventory. Even a
	// mixed batch must not persist head, origin, rollup, or integration events.
	other := wd_work()
	other.branch,other.bucket,other.cause,other.dest_sha="sibling","needs_integration","conflict",WD_HEAD_C
	stale.rows={old_row,other}
	stale.origin_tip=domain.Work_Origin_Tip{WD_HEAD_B,"2026-12-03T17:00:00Z"}
	before := wd_changes(f.conn.db)
	err=delivery.apply_report(&f.service,f.bridge,stale)
	testing.expect_value(t,err.code,domain.Error_Code.Conflict)
	testing.expect_value(t,wd_changes(f.conn.db),before)
	task,_,task_err := wd_task_delivery(&f.conn,"alice","task_0000",{limit=10})
	if !testing.expect(t,task_err.code==.None && len(task.task.refs)==1,task_err.message) do return
	testing.expect_value(t,task.task.refs[0].head_sha,WD_HEAD_A)
	testing.expect_value(t,task.task.bucket,"unknown")
	testing.expect_value(t,wd_scalar(&f,"SELECT landed FROM chain_work_rollup"),i64(0))

	view,_,read_err=wd_inventory(&f.conn,"alice","bridge_a",{since=stale.inventory_revision,limit=10})
	if !testing.expect(t,read_err.code==.None && len(view.items)==1,read_err.message) do return
	testing.expect_value(t,view.items[0].creation_id,fresh.creation_id)
	scanned := old_row
	scanned.head_sha,scanned.bucket=WD_HEAD_C,"uncommitted"
	current := wd_sample({scanned})
	current.inventory_revision=view.inventory_revision
	// An unrelated inventory write must not invalidate a current batch.
	other.bucket,other.cause,other.dest_sha="unknown","",""
	wd_apply_ok(t,&f,wd_sample({other}))
	wd_apply_ok(t,&f,current)
	task,_,task_err=wd_task_delivery(&f.conn,"alice","task_0000",{limit=10})
	if !testing.expect(t,task_err.code==.None && len(task.task.refs)==2,task_err.message) do return
	testing.expect_value(t,task.task.refs[0].head_sha,WD_HEAD_C)
	testing.expect_value(t,task.task.refs[0].bucket,"uncommitted")
	testing.expect_value(t,task.task.bucket,"uncommitted")
	testing.expect_value(t,wd_scalar(&f,"SELECT pending_tasks FROM chain_work_rollup"),i64(1))
	testing.expect_value(t,wd_scalar(&f,"SELECT landed FROM chain_work_rollup"),i64(0))
}

@(test)
test_wd_directory_move_fences_in_flight_report_before_clone_or_ref_exists :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	row := wd_work()
	row.bucket="not_landed"
	wd_apply_ok(t,&f,wd_sample({row}))
	view,_,read_err := wd_inventory(&f.conn,"alice","bridge_a",{since=-1,limit=10})
	if !testing.expect(t,read_err.code==.None,read_err.message) do return
	stale_row := row
	stale_row.bucket,stale_row.head_sha="landed",WD_HEAD_B
	stale := wd_sample({stale_row})
	stale.inventory_revision=view.inventory_revision
	stale.origin_tip=domain.Work_Origin_Tip{WD_HEAD_B,"2026-12-03T17:00:00Z"}

	if !testing.expect(t,exec(&f.conn,`UPDATE task_chain_directories SET path='/repo-b' WHERE directory_id='dir_a'`)) do return
	current,_,current_err := wd_inventory(&f.conn,"alice","bridge_a",{since=stale.inventory_revision,limit=10})
	if !testing.expect(t,current_err.code==.None && len(current.items)==2,current_err.message) do return
	// The scanner at A has not seen the binding change or its ref tombstone.
	// Reject it both before and after a fresh B heartbeat creates the clone.
	for phase in 0..<2 {
		testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM vcs_clones"),i64(phase+1))
		before := wd_changes(f.conn.db)
		err := delivery.apply_report(&f.service,f.bridge,stale)
		testing.expect_value(t,err.code,domain.Error_Code.Conflict)
		testing.expect_value(t,wd_changes(f.conn.db),before)
		if phase==0 {
			heartbeat := wd_sample()
			heartbeat.kind="heartbeat"
			heartbeat.inventory_revision=current.inventory_revision
			wd_apply_ok(t,&f,heartbeat)
		}
	}
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM task_work_refs"),i64(1))
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM vcs_origin_tips"),i64(0))
	fresh_row := row
	fresh_row.bucket,fresh_row.head_sha="uncommitted",WD_HEAD_C
	fresh := wd_sample({fresh_row})
	fresh.inventory_revision=current.inventory_revision
	wd_apply_ok(t,&f,fresh)
	testing.expect_value(t,wd_scalar(&f,`SELECT count(*) FROM task_work_refs w JOIN vcs_clones c USING(clone_id)
		WHERE c.path='/repo-b' AND w.head_sha='` + WD_HEAD_C + `' AND w.bucket=5`),i64(1))
	testing.expect_value(t,wd_scalar(&f,`SELECT count(*) FROM task_work_refs w JOIN vcs_clones c USING(clone_id)
		WHERE c.path='/repo' AND w.head_sha='` + WD_HEAD_A + `' AND w.bucket=3`),i64(1))
	testing.expect_value(t,wd_scalar(&f,"SELECT pending_tasks FROM chain_work_rollup"),i64(1))
	testing.expect_value(t,wd_scalar(&f,"SELECT landed FROM chain_work_rollup"),i64(0))
}

@(test)
test_wd_same_second_claim_releases_keep_both_heads_and_deduplicate_replay :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	wd_apply_ok(t,&f,wd_sample({wd_work()}))
	u, ok, err := iface.unit_of_work_begin(&f.factory)
	if !testing.expect(t,ok,err.message) do return
	defer iface.unit_of_work_rollback(&u)
	input := domain.Work_Checkpoint_Input{
		owner="alice",task="task_0000",bridge="bridge_a",path="/repo",branch="ticket/first",
		at=123000,stage="lease_end",release_id="lease_first",head=WD_HEAD_A,
	}
	err=u.repos.work_delivery.checkpoint(u.repos.work_delivery.ctx,input)
	testing.expect(t,err.code==.None,err.message)
	input.release_id,input.head="lease_second",WD_HEAD_B
	err=u.repos.work_delivery.checkpoint(u.repos.work_delivery.ctx,input)
	testing.expect(t,err.code==.None,err.message)
	input.at,input.head=124000,WD_HEAD_C
	err=u.repos.work_delivery.checkpoint(u.repos.work_delivery.ctx,input)
	testing.expect(t,err.code==.None,err.message)
	_,err=iface.unit_of_work_commit(&u)
	u={}
	if !testing.expect(t,err.code==.None,err.message) do return
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM task_work_checkpoints"),i64(2))
	testing.expect_value(t,wd_scalar(&f,"SELECT count(DISTINCT head_sha) FROM task_work_checkpoints WHERE recorded_at=123000"),i64(2))
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM task_work_checkpoints WHERE release_id='lease_second' AND head_sha='" + WD_HEAD_B + "'"),i64(1))
}

test_wd_overview_projections_seek_owner_and_rollup :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	report:=wd_sample([]domain.Work_Observation{wd_work()})
	report.origin_tip=domain.Work_Origin_Tip{sha=WD_HEAD_B,fetched_at="2026-12-03T17:00:00Z"}
	wd_apply_ok(t,&f,report)
	wd_explain(t,&f,WD_HOME_ROLLUPS,"SEARCH r USING PRIMARY KEY")
	wd_explain(t,&f,WD_CHAIN_OVERVIEW,"SEARCH r USING PRIMARY KEY")
	rows,err:=wd_home_rollups(&f.conn,"alice")
	testing.expect_value(t,err.code,domain.Error_Code.None)
	testing.expect_value(t,len(rows),1)
	testing.expect_value(t,rows["chain_a"].pending_tasks,1)
	overview,read_err:=wd_chain_overview(&f.conn,"alice","chain_a")
	testing.expect_value(t,read_err.code,domain.Error_Code.None)
	if !testing.expect_value(t,len(overview.directories),2) do return
	testing.expect_value(t,overview.directories[0].destination_ref,"origin/main")
	testing.expect_value(t,overview.directories[0].origin_sha,WD_HEAD_B)
	testing.expect_value(t,overview.directories[1].origin_sha,"")
	_,foreign_err:=wd_chain_overview(&f.conn,"alice","chain_z")
	testing.expect_value(t,foreign_err.code,domain.Error_Code.Not_Found)
}

@(test)
test_wd_CX_H15_action_placement_has_no_hot_table_scan :: proc(t: ^testing.T) {
	f: WD_Fixture
	if !wd_fixture(t,&f) do return
	defer close(&f.conn)
	stmt, err := wd_prepare(&f.conn,"EXPLAIN QUERY PLAN " + WD_ACTION_PLACEMENT,{"alice","task_0000"})
	if !testing.expect(t,err.code==.None,err.message) do return
	defer sqlite3_finalize(stmt)
	plans := 0
	for sqlite3_step(stmt)==SQLITE_ROW {
		detail := wd_column(stmt,3)
		testing.expectf(t,strings.has_prefix(detail,"SEARCH "),"%s",detail)
		plans+=1
	}
	testing.expect_value(t,plans,6)
}

@(test)
test_wd_CX_H10_integration_notice_keys_stay_one_indexed_statement_at_two_scales :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	wd_explain(t,&f,WD_INTEGRATION_EVENTS,"SEARCH t USING INDEX")
	// Confirm the ignore key covers all four dimensions and is physically indexed.
	wd_explain(t,&f,`SELECT 1 FROM work_integration_events
	  WHERE task_id=? AND head_sha=? AND dest_sha=? AND cause=?`,"USING PRIMARY KEY")
	rows := `[{"task_id":"task_0000","bucket":"needs_integration","cause":"conflict",
	           "head_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
	           "dest_sha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}]`
	for size in ([]int{10,1000}) {
		testing.expect(t,exec(&f.conn,fmt.tprintf(`
		  DELETE FROM work_integration_events;
		  INSERT INTO work_integration_events(task_id, head_sha, dest_sha, cause)
		  WITH RECURSIVE n(value) AS (SELECT 1 UNION ALL SELECT value+1 FROM n WHERE value<%d)
		  SELECT 'task_0000', printf('%%040x', value), '%s', 1 FROM n;
		`,size,WD_HEAD_B)))
		for replay in 0..=1 {
			before := wd_changes(f.conn.db)
			trace: WD_Trace
			batch: domain.Work_Integration_Batch
			wd_trace(f.conn.db,1,wd_test_trace,&trace)
			err := wd_integration_events(&f.conn,rows,"alice","chain_a",0,&batch)
			wd_trace(f.conn.db,0,nil,nil)
			testing.expect_value(t,err.code,domain.Error_Code.None)
			testing.expect_value(t,trace.count,1)
			testing.expect(t,!trace.aggregate)
			testing.expect_value(t,len(batch.events),1-replay)
			testing.expect_value(t,wd_changes(f.conn.db)-before,i64(1-replay))
		}
	}
}

@(test)
test_wd_details_saved_peer_scope_index_and_statement_count :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	r := wd_work()
	wd_apply_ok(t,&f,wd_sample({r}))
	f.bridge.bridge_id="bridge_b"
	other := wd_sample({r})
	other.directory_id="dir_b"
	wd_apply_ok(t,&f,other)
	same, err := wd_directory_details(&f.conn,"alice","chain_a","dir_a","bridge_a",r.task_id)
	if !testing.expectf(t,err.code==.None && len(same.refs)==1,"%v, refs: %v",err,same.refs) do return
	if peer, ok := same.refs[0].cross_copy.?; testing.expect(t,ok) {
		testing.expect_value(t,peer.state,"same")
		testing.expect_value(t,len(peer.other_clone_ids),0)
	}
	r.head_sha=WD_HEAD_B
	other.rows={r}
	wd_apply_ok(t,&f,other)
	remote, err2 := wd_directory_details(&f.conn,"alice","chain_a","dir_b","bridge_b",r.task_id)
	if !testing.expect(t,err2.code==.None && len(remote.refs)==1) do return
	for scale in ([]int{10,1000}) {
		testing.expect(t,exec(&f.conn,fmt.tprintf(`
		  WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<%d)
		  INSERT OR IGNORE INTO tasks(task_id,chain_id,owner_user_id,title,created_at,updated_at)
		  SELECT 'noise_'||x,'chain_a','alice','noise','','' FROM n
		`,scale)))
		testing.expect(t,exec(&f.conn,`
		  INSERT OR IGNORE INTO task_work_refs(task_id,clone_id,directory_id,branch,base_sha,head_sha,bucket,cause,flags,reported_at,bridge_id)
		  SELECT t.task_id,c.clone_id,'dir_b','ticket/first','','aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',2,0,0,0,c.bridge_id
		  FROM tasks t JOIN vcs_clones c ON c.bridge_id='bridge_b' WHERE t.task_id LIKE 'noise_%'
		`))
		testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM task_work_refs WHERE task_id GLOB 'noise_*'"),i64(scale))
		info: WD_Trace
		wd_trace(f.conn.db,1,wd_test_trace,&info)
		got, read_err := wd_directory_details(&f.conn,"alice","chain_a","dir_a","bridge_a",r.task_id)
		wd_trace(f.conn.db,0,nil,nil)
		testing.expect_value(t,info.count,1)
		if !testing.expect(t,read_err.code==.None && len(got.refs)==1) do return
		if peer, ok := got.refs[0].cross_copy.?; testing.expect(t,ok) {
			testing.expect_value(t,peer.state,"different")
			if testing.expect_value(t,len(peer.other_clone_ids),1) do testing.expect_value(t,peer.other_clone_ids[0],remote.clone_id)
		}
	}
	wd_explain(t,&f,WD_DIRECTORY_DETAILS_QUERY,"SEARCH p USING INDEX idx_work_refs_task_branch_peer (task_id=? AND branch=?)")
	for args in ([3][4]string{{"bob","chain_a","dir_a","bridge_a"},{"alice","chain_a","dir_a","bridge_b"},{"alice","chain_a","dir_a","bridge_z"}}) {
		_, denied := wd_directory_details(&f.conn,args[0],args[1],args[2],args[3],r.task_id)
		testing.expect_value(t,denied.code,domain.Error_Code.Not_Found)
	}
	_, foreign_task := wd_directory_details(&f.conn,"alice","chain_a","dir_a","bridge_a","task_z")
	testing.expect_value(t,foreign_task.code,domain.Error_Code.Not_Found)
	testing.expect(t,exec(&f.conn,"UPDATE task_work_refs SET branch='ticket/other' WHERE directory_id='dir_b'"))
	not_same_branch, branch_err := wd_directory_details(&f.conn,"alice","chain_a","dir_a","bridge_a",r.task_id)
	if !testing.expect(t,branch_err.code==.None && len(not_same_branch.refs)==1) do return
	_, branch_peer := not_same_branch.refs[0].cross_copy.?
	testing.expect(t,!branch_peer)
	testing.expect(t,exec(&f.conn,`
	  INSERT INTO vcs_repos(owner_user_id,repo_key,provider) VALUES ('alice','https://example.org/unrelated','git');
	  UPDATE vcs_clones SET repo_id=(SELECT repo_id FROM vcs_repos WHERE repo_key='https://example.org/unrelated') WHERE bridge_id='bridge_b';
	  UPDATE task_work_refs SET branch='ticket/first' WHERE directory_id='dir_b' AND task_id='task_0000';
	`))
	not_same_repo, repo_err := wd_directory_details(&f.conn,"alice","chain_a","dir_a","bridge_a",r.task_id)
	if !testing.expect(t,repo_err.code==.None && len(not_same_repo.refs)==1) do return
	_, repo_peer := not_same_repo.refs[0].cross_copy.?
	testing.expect(t,!repo_peer)

	testing.expect(t,exec(&f.conn,`
	  WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<55)
	  INSERT INTO task_work_refs(task_id,clone_id,directory_id,branch,base_sha,head_sha,bucket,cause,flags,reported_at,bridge_id)
	  SELECT 'task_0000',c.clone_id,'dir_a',printf('cap/%02d',n.x),'','',2,0,0,0,c.bridge_id
	  FROM n JOIN vcs_clones c ON c.bridge_id='bridge_a'
	`))
	capped, capped_err := wd_directory_details(&f.conn,"alice","chain_a","dir_a","bridge_a",r.task_id)
	if !testing.expect(t,capped_err.code==.None) do return
	if testing.expect_value(t,len(capped.refs),50) {
		testing.expect_value(t,capped.refs[0].branch,"cap/01")
		testing.expect_value(t,capped.refs[49].branch,"cap/50")
	}
	// A path remap must not attach previous-clone refs to the new checkout.
	testing.expect(t,exec(&f.conn,"UPDATE task_chain_directories SET path='/new' WHERE directory_id='dir_a'"))
	moved, move_err := wd_directory_details(&f.conn,"alice","chain_a","dir_a","bridge_a",r.task_id)
	testing.expect_value(t,move_err.code,domain.Error_Code.None)
	testing.expect_value(t,moved.clone_id,"")
	testing.expect_value(t,len(moved.refs),0)
}

wd_path_scope :: proc(f: ^WD_Fixture, path: string, chain := "chain_a") -> string {
	sql := fmt.tprintf("SELECT clone_id FROM vcs_clones WHERE bridge_id='bridge_a' AND path='%s'",path)
	return fmt.tprintf("wdpath:%d:%s",wd_scalar(f,strings.clone_to_cstring(sql,context.temp_allocator)),chain)
}

@(test)
test_wd_path_registration_is_inventoried_and_observed_through_reports :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	second_task := exec(&f.conn,`INSERT INTO tasks(task_id,chain_id,owner_user_id,title,created_at,updated_at)
		VALUES('task_0001','chain_a','alice','Second task','','');`)
	if !testing.expect(t,second_task) do return
	base := wd_scalar(&f,"SELECT revision FROM wd_inventory_clock WHERE owner='alice' AND bridge='bridge_a'")
	reg := domain.Work_Registration{path="/actual/task-worktree",branch="ticket/work",base_sha=WD_HEAD_A,repo=wd_sample().repo}
	err := delivery.register(&f.service,f.agent,"task_0000",reg)
	if !testing.expect(t,err.code==.None,err.message) do return
	scope := wd_path_scope(&f,reg.path)
	full, _, read_err := wd_inventory(&f.conn,"alice","bridge_a",{since=base,limit=10})
	if !testing.expect(t,read_err.code==.None,read_err.message) do return
	if !testing.expect_value(t,len(full.items),2) do return
	dir := full.items[0]
	testing.expect_value(t,dir.directory_id,scope)
	testing.expect_value(t,dir.task_id,"")
	testing.expect_value(t,dir.path,reg.path)
	testing.expect_value(t,dir.vcs_kind,"git")
	ref := full.items[1]
	testing.expect_value(t,ref.directory_id,scope)
	testing.expect_value(t,ref.task_id,"task_0000")
	testing.expect_value(t,ref.branch,reg.branch)
	testing.expect_value(t,ref.base_sha,WD_HEAD_A)
	testing.expect_value(t,ref.path,"")
	testing.expect(t,ref.manual)
	// The chain directory on bridge_a has no ref: it is announced only by its
	// own key, which 309 seeded and this migration leaves alone.
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM wd_inventory_keys WHERE directory='dir_a' AND removed=0"),i64(1))

	// A replayed registration announces nothing new.
	err=delivery.register(&f.service,f.agent,"task_0000",reg)
	testing.expect(t,err.code==.None,err.message)
	same, _, _ := wd_inventory(&f.conn,"alice","bridge_a",{since=full.inventory_revision,limit=10})
	testing.expect_value(t,len(same.items),0)

	// The bridge reports under the scope key; the registered ref leaves unknown.
	report := wd_sample({{task_id="task_0000",branch=reg.branch,base_sha=WD_HEAD_A,head_sha=WD_HEAD_B,bucket="unpushed"}})
	report.directory_id=scope
	report.kind="full_snapshot"
	report.inventory_revision=full.inventory_revision
	wd_apply_ok(t,&f,report)
	testing.expect_value(t,wd_scalar(&f,"SELECT bucket FROM task_work_refs WHERE task_id='task_0000' AND directory_id IS NULL AND head_sha='"+WD_HEAD_B+"'"),i64(4))
	testing.expect_value(t,wd_scalar(&f,"SELECT bucket FROM task_work_state WHERE task_id='task_0000'"),i64(4))
	testing.expect_value(t,wd_scalar(&f,"SELECT pending_tasks FROM chain_work_rollup WHERE chain_id='chain_a'"),i64(1))
	testing.expect_value(t,wd_scalar(&f,"SELECT unknown FROM chain_work_rollup WHERE chain_id='chain_a'"),i64(0))
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM task_chain_directories WHERE directory_id='dir_a' AND destination_ref=''"),i64(1))
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM task_work_refs"),i64(1))

	// Refused: a stale binding, another bridge, a row outside the scope.
	stale := report
	stale.inventory_revision=full.inventory_revision-1
	testing.expect_value(t,delivery.apply_report(&f.service,f.bridge,stale).code,domain.Error_Code.Conflict)
	other := f.bridge
	other.bridge_id="bridge_b"
	testing.expect_value(t,delivery.apply_report(&f.service,other,report).code,domain.Error_Code.Not_Found)
	outside := report
	outside.rows=[]domain.Work_Observation{{task_id="task_0001",branch=reg.branch,head_sha=WD_HEAD_C,bucket="unpushed"}}
	testing.expect_value(t,delivery.apply_report(&f.service,f.bridge,outside).code,domain.Error_Code.Not_Found)
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM task_work_refs"),i64(1))

	// A second ref shares the scope; the scope goes with its last ref.
	err=delivery.register(&f.service,f.agent,"task_0001",reg)
	if !testing.expect(t,err.code==.None,err.message) do return
	second, _, _ := wd_inventory(&f.conn,"alice","bridge_a",{since=full.inventory_revision,limit=10})
	if !testing.expect_value(t,len(second.items),1) do return
	testing.expect_value(t,second.items[0].task_id,"task_0001")
	testing.expect(t,exec(&f.conn,`DELETE FROM tasks WHERE task_id='task_0000';`))
	first_gone, _, _ := wd_inventory(&f.conn,"alice","bridge_a",{since=second.inventory_revision,limit=10})
	if !testing.expect_value(t,len(first_gone.items),1) do return
	testing.expect(t,first_gone.items[0].removed)
	testing.expect_value(t,first_gone.items[0].task_id,"task_0000")
	testing.expect(t,exec(&f.conn,`DELETE FROM task_work_refs WHERE task_id='task_0001';`))
	last_gone, _, _ := wd_inventory(&f.conn,"alice","bridge_a",{since=first_gone.inventory_revision,limit=10})
	if !testing.expect_value(t,len(last_gone.items),2) do return
	for tombstone in last_gone.items {
		testing.expect(t,tombstone.removed)
		testing.expect_value(t,tombstone.directory_id,scope)
	}
	after, _, _ := wd_inventory(&f.conn,"alice","bridge_a",{since=-1,limit=10})
	if !testing.expect_value(t,len(after.items),1) do return
	testing.expect_value(t,after.items[0].directory_id,"dir_a")

	// Registering again revives the scope at a new revision.
	err=delivery.register(&f.service,f.agent,"task_0001",reg)
	if !testing.expect(t,err.code==.None,err.message) do return
	revived, _, _ := wd_inventory(&f.conn,"alice","bridge_a",{since=last_gone.inventory_revision,limit=10})
	if !testing.expect_value(t,len(revived.items),2) do return
	testing.expect(t,!revived.items[0].removed)
	testing.expect_value(t,revived.items[0].path,reg.path)
	testing.expect_value(t,revived.items[1].task_id,"task_0001")
}

@(test)
test_wd_path_report_records_head_without_inventing_destination :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	repo := domain.Work_Repo_Identity{root_sha=WD_HEAD_A,provider="git"}
	reg := domain.Work_Registration{path="/local-only/linked",branch="ticket/work",base_sha=WD_HEAD_A,repo=repo}
	err := delivery.register(&f.service,f.agent,"task_0000",reg)
	if !testing.expect(t,err.code==.None,err.message) do return
	rows := [?]domain.Work_Observation{{task_id="task_0000",branch=reg.branch,base_sha=WD_HEAD_A,head_sha=WD_HEAD_B,bucket="unknown"}}
	report := domain.Work_Report{version=1,kind="full_snapshot",directory_id=wd_path_scope(&f,reg.path),repo=repo,rows=rows[:]}
	wd_apply_ok(t,&f,report)
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM task_work_refs WHERE task_id='task_0000' AND directory_id IS NULL AND head_sha='"+WD_HEAD_B+"' AND bucket=2"),i64(1))

	// Neither a destinationless landed row nor the old bridge's guessed
	// destination can turn the local-only checkout into landed evidence.
	rows[0].bucket="landed"
	testing.expect_value(t,delivery.apply_report(&f.service,f.bridge,report).code,domain.Error_Code.Validation_Failed)
	report.destination_ref=reg.branch
	rows[0].dest_sha=WD_HEAD_B
	testing.expect_value(t,delivery.apply_report(&f.service,f.bridge,report).code,domain.Error_Code.Validation_Failed)
}

@(test)
test_wd_path_inventory_migration_backfills_existing_registrations :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	// Start at the shipped v0.5.120 schema before any I5 migration.
	if !wd_fixture(t,&f,stop_before="314_integration_links.sql") do return
	if !testing.expect(t,migration_applied(&f.conn,"313_extension_version_sync_0_5_120.sql")) do return
	if !testing.expect(t,!sqlite_object_exists(&f.conn,"work_integration_links")) do return
	if !testing.expect(t,!sqlite_object_exists(&f.conn,"idx_work_refs_task_branch_peer")) do return
	seeded := exec(&f.conn,`
		INSERT INTO vcs_repos(repo_id,owner_user_id,repo_key,provider)
		VALUES(41,'alice','https://example.org/work','git'),(43,'bob','https://example.org/bob','git');
		INSERT INTO vcs_clones(clone_id,repo_id,bridge_id,path)
		VALUES(41,41,'bridge_a','/hamwt/task'),(42,41,'bridge_a','/repo'),
		      (43,43,'bridge_z','/hamwt/bob'),(44,41,'bridge_z','/hamwt/private-alice');
		INSERT INTO task_work_refs(task_id,clone_id,directory_id,branch,base_sha,head_sha,bucket,cause,flags,reported_at,manual,bridge_id)
		VALUES('task_0000',41,NULL,'ticket/path','','',2,0,0,0,1,'bridge_a'),
		      ('task_0000',42,'dir_a','ticket/dir','','',2,0,0,0,1,'bridge_a'),
		      ('task_z',43,NULL,'ticket/bob','','',2,0,0,0,1,'bridge_z'),
		      ('task_z',44,NULL,'ticket/wrong-owner','','',2,0,0,0,1,'bridge_z'),
		      ('task_z',43,NULL,'ticket/wrong-bridge','','',2,0,0,0,1,'bridge_a');
	`)
	if !testing.expect(t,seeded) do return
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM wd_inventory_keys WHERE directory GLOB 'wdpath:*'"),i64(0))
	before := wd_scalar(&f,"SELECT revision FROM wd_inventory_clock WHERE owner='alice' AND bridge='bridge_a'")
	migrated, err := run_migrations(&f.conn)
	if !testing.expect(t,migrated,err.message) do return
	for name in ([]string{"314_integration_links.sql","315_work_delivery_details.sql","316_work_delivery_path_inventory.sql"}) {
		testing.expectf(t,migration_applied(&f.conn,name),"missing migration %s",name)
	}
	testing.expect(t,sqlite_object_exists(&f.conn,"work_integration_links"))
	testing.expect(t,sqlite_object_exists(&f.conn,"idx_work_refs_task_branch_peer"))
	testing.expect_value(t,wd_scalar(&f,"SELECT revision FROM wd_inventory_clock WHERE owner='alice' AND bridge='bridge_a'"),before+1)
	testing.expect_value(t,wd_scalar(&f,"SELECT revision FROM wd_inventory_clock WHERE owner='bob' AND bridge='bridge_z'"),i64(2))
	full, _, read_err := wd_inventory(&f.conn,"alice","bridge_a",{since=before,limit=10})
	if !testing.expect(t,read_err.code==.None,read_err.message) do return
	if !testing.expect_value(t,len(full.items),2) do return
	testing.expect_value(t,full.items[0].directory_id,"wdpath:41:chain_a")
	testing.expect_value(t,full.items[0].path,"/hamwt/task")
	testing.expect_value(t,full.items[1].task_id,"task_0000")
	testing.expect_value(t,full.items[1].branch,"ticket/path")
	// UPDATE and post-migration INSERT must not announce invalid refs either.
	testing.expect(t,exec(&f.conn,`UPDATE task_work_refs SET base_sha='`+WD_HEAD_A+`' WHERE branch IN ('ticket/wrong-owner','ticket/wrong-bridge');`))
	testing.expect(t,exec(&f.conn,`
		INSERT INTO task_work_refs(task_id,clone_id,directory_id,branch,base_sha,head_sha,bucket,cause,flags,reported_at,manual,bridge_id)
		VALUES('task_z',44,NULL,'ticket/new-wrong-owner','','',2,0,0,0,1,'bridge_z'),
		      ('task_z',43,NULL,'ticket/new-wrong-bridge','','',2,0,0,0,1,'bridge_a');
	`))
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM wd_inventory_keys WHERE directory GLOB 'wdpath:*' AND owner='bob'"),i64(2))
	testing.expect_value(t,wd_scalar(&f,"SELECT revision FROM wd_inventory_clock WHERE owner='bob' AND bridge='bridge_z'"),i64(2))
	wrong_bridge, _, _ := wd_inventory(&f.conn,"bob","bridge_a",{since=-1,limit=10})
	testing.expect_value(t,len(wrong_bridge.items),0)

	// Even a stale key pointing at the other user's clone cannot publish a
	// scope path or ref. The genuine Bob scope/ref still make the delta.
	testing.expect(t,exec(&f.conn,`
		INSERT INTO wd_inventory_keys VALUES
		  ('bob','bridge_z','wdpath:44:chain_z','','',2,44,0),
		  ('bob','bridge_z','wdpath:44:chain_z','task_z','ticket/wrong-owner',2,44,0);
	`))
	bob_items, _, bob_err := wd_inventory(&f.conn,"bob","bridge_z",{since=1,limit=10})
	if !testing.expect(t,bob_err.code==.None,bob_err.message) do return
	if !testing.expect_value(t,len(bob_items.items),2) do return
	testing.expect_value(t,bob_items.items[0].directory_id,"wdpath:43:chain_z")
	testing.expect_value(t,bob_items.items[0].path,"/hamwt/bob")
	testing.expect_value(t,bob_items.items[1].task_id,"task_z")
	testing.expect_value(t,bob_items.items[1].branch,"ticket/bob")
	// The directory-backed ref keeps its 309 key; nothing is duplicated.
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM wd_inventory_keys WHERE task='task_0000'"),i64(2))
	migrated, err = run_migrations(&f.conn)
	testing.expect(t,migrated,err.message)
	testing.expect_value(t,wd_scalar(&f,"SELECT revision FROM wd_inventory_clock WHERE owner='alice' AND bridge='bridge_a'"),before+1)
}

@(test)
test_wd_submitted_delivery_report_is_fenced_by_attempt_and_destination :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer close(&f.conn)
	if !wd_fixture(t,&f) do return
	reg := domain.Work_Registration{
		directory_id="dir_a",branch="heimdall/task_0000",base_sha=WD_HEAD_A,
		base_source="origin_fetched",destination_ref="origin/main",repo=wd_sample().repo,
		creation_id="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
	}
	err := delivery.register_created(&f.service,f.bridge,"task_0000",reg)
	if !testing.expect(t,err.code==.None,err.message) do return
	baseline,_,_ := wd_inventory(&f.conn,"alice","bridge_a",{since=-1,limit=10})
	u,ok,begin_err := iface.unit_of_work_begin(&f.factory)
	if !testing.expect(t,ok,begin_err.message) do return
	defer if u.ctx!=nil do iface.unit_of_work_rollback(&u)
	for i in 0..<2 {
		head := WD_HEAD_B if i==0 else WD_HEAD_C
		event := i64(10+i)
		input := domain.Work_Checkpoint_Input{
			owner="alice",task="task_0000",bridge="bridge_a",path="/repo/.heimdall/worktrees/task_0000",branch=reg.branch,
			head=head,stage="submit",at=100,event_id=event,submitted_base=reg.base_sha,
			submitted_commits_json=fmt.tprintf(`{{"base_sha":"%s","state":"complete","commits":["%s"]}}`,reg.base_sha,head),
		}
		cp := &u.repos.work_delivery
		err=cp.checkpoint(cp.ctx,input)
		if !testing.expect(t,err.code==.None,err.message) do return
	}
	cp := &u.repos.work_delivery
	err=cp.checkpoint(cp.ctx,{owner="alice",task="task_0000",stage="done",at=200,event_id=11})
	if !testing.expect(t,err.code==.None,err.message) do return
	_,err=iface.unit_of_work_commit(&u)
	u={}
	if !testing.expect(t,err.code==.None,err.message) do return
	if !testing.expect(t,exec(&f.conn,"UPDATE tasks SET state='done' WHERE task_id='task_0000'")) do return
	delta,_,derr := wd_inventory(&f.conn,"alice","bridge_a",{since=baseline.inventory_revision,limit=10})
	if !testing.expect(t,derr.code==.None && len(delta.items)==1,derr.message) do return
	testing.expect_value(t,delta.items[0].submitted_event_id,i64(11))
	testing.expect_value(t,delta.items[0].submitted_head_sha,WD_HEAD_C)

	legacy := wd_work()
	legacy.branch,legacy.base_sha,legacy.bucket=reg.branch,reg.base_sha,"landed"
	report := wd_sample({legacy})
	report.inventory_revision=delta.inventory_revision
	wd_apply_ok(t,&f,report)
	testing.expect_value(t,wd_scalar(&f,"SELECT bucket FROM task_work_state"),i64(2))
	report.rows[0].submitted_event_id=10 // rejected attempt, even with a current inventory revision
	report.rows[0].submitted_bucket,report.rows[0].submitted_dest_sha="landed",WD_HEAD_B
	report.origin_tip=domain.Work_Origin_Tip{sha=WD_HEAD_B,fetched_at="2026-12-04T00:00:00Z"}
	wd_apply_ok(t,&f,report)
	testing.expect_value(t,wd_scalar(&f,"SELECT bucket FROM task_work_state"),i64(2))

	report.rows[0].submitted_event_id=11
	report.rows[0].submitted_bucket="not_landed"
	wd_apply_ok(t,&f,report)
	testing.expect_value(t,wd_scalar(&f,"SELECT bucket FROM task_work_state"),i64(3))
	report.rows[0].head_sha="" // actual workspace already retired
	report.rows[0].submitted_bucket,report.rows[0].submitted_dest_sha="landed",WD_HEAD_C
	report.origin_tip=domain.Work_Origin_Tip{sha=WD_HEAD_C,fetched_at="2026-12-04T00:05:00Z"}
	wd_apply_ok(t,&f,report)
	got,_,rerr := f.repos.work_delivery.task_delivery(&f.conn,"alice","task_0000",{limit=10})
	if !testing.expect(t,rerr.code==.None && len(got.task.refs)==1 && len(got.checkpoints)==3,rerr.message) do return
	testing.expect_value(t,got.task.bucket,"landed")
	testing.expect_value(t,got.task.refs[0].head_sha,"")
	testing.expect_value(t,got.task.refs[0].submitted_head_sha,WD_HEAD_C)
	testing.expect_value(t,got.task.refs[0].submitted_dest_sha,WD_HEAD_C)
	for point in got.checkpoints {
		commits, present := point.submitted_commits.?
		if !testing.expect(t,present && len(commits.commits)==1) do return
		testing.expect_value(t,commits.commits[0],point.head_sha)
	}
	report.rows[0]=legacy
	wd_apply_ok(t,&f,report)
	testing.expect_value(t,wd_scalar(&f,"SELECT bucket FROM task_work_state"),i64(0))

	// A target change fences the old snapshot without discarding submit facts.
	if !testing.expect(t,exec(&f.conn,"UPDATE task_chain_directories SET destination_ref='origin/release' WHERE directory_id='dir_a'")) do return
	testing.expect_value(t,wd_scalar(&f,"SELECT bucket FROM task_work_state"),i64(2))
	testing.expect_value(t,delivery.apply_report(&f.service,f.bridge,report).code,domain.Error_Code.Conflict)
	if !testing.expect(t,exec(&f.conn,"UPDATE tasks SET state='ready' WHERE task_id='task_0000'")) do return
	testing.expect_value(t,wd_scalar(&f,"SELECT submitted_event_id FROM task_work_refs"),i64(0))
	testing.expect_value(t,wd_scalar(&f,"SELECT count(*) FROM task_work_checkpoints"),i64(3))
}
