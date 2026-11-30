// Attention load test (plan A6): 1,000 live and 100,000 settled cards.
//
// RUN: odin run tests/attention_load_test.odin -file -collection:odin_test=src
//
// Reports page bytes, read times and recheck work, with the A6 targets beside
// them. It fails on wrong results, never on a slow machine: misses are printed.
package attention_load_test

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import card "odin_test:hub/service/card"
import content_service "odin_test:hub/service/content"
import events "odin_test:hub/service/events"
import taskchain "odin_test:hub/service/taskchain"
import taskv2 "odin_test:hub/service/taskv2"
import http "odin_test:hub/transport/http"

OWNER :: domain.User_ID("usr_load")
TASKS, MESSAGES, MEMORIES, APPROVALS :: 500, 300, 150, 50
CHAINS  :: 40
SETTLED :: 100_000
RUNS    :: 200
PAGE_TARGET  :: 50 * 1024
QUERY_TARGET :: 20 * time.Millisecond

check :: proc(ok: bool, args: ..any) {
	if ok do return
	fmt.eprint("FAIL: ")
	fmt.eprintln(..args)
	os.exit(1)
}

sql :: proc(conn: ^sqlite.Conn, format: string, args: ..any) {
	check(sqlite.exec(conn, fmt.tprintf(format, ..args)), format)
}

Hub :: struct {
	conn: sqlite.Conn,
	card_impl: sqlite.Card_Repo_SQLite,
	attention_impl: sqlite.Attention_Repo_SQLite,
	task_impl: sqlite.Taskchain_Repo_SQLite,
	content_impl: sqlite.Content_Repo_SQLite,
	agent_impl: sqlite.Agent_Repo_SQLite,
	outbox_impl: sqlite.Event_Outbox_Repo_SQLite,
	factory_impl: sqlite.SQLite_Unit_Of_Work_Factory,
	cards: iface.Card_Repository,
	attention: iface.Attention_Repository,
	tasks: iface.Taskchain_Repository,
	content: iface.Content_Repository,
	agents: iface.Agent_Repository,
	repos: iface.Repositories,
	factory: iface.Unit_Of_Work_Factory,
	clock: platform.Clock,
	ids: platform.ID_Generator,
	taskchains: taskchain.Taskchain_Service,
	engine: taskv2.Service,
	content_svc: content_service.Content_Service,
	versions: events.Attention_Debouncer,
	svc: card.Card_Service,
}

hub: Hub

open :: proc(path: string) {
	h := &hub
	ok: bool
	err: domain.Domain_Error
	h.conn, ok, err = sqlite.open(path)
	check(ok, err.message)
	ok, err = sqlite.run_migrations(&h.conn)
	check(ok, err.message)
	// As the hub's request connection (app/wiring.odin).
	for pragma in ([]string{"PRAGMA journal_mode = WAL;", "PRAGMA synchronous = NORMAL;", sqlite.MAIN_CONN_CACHE_SIZE_PRAGMA}) do check(sqlite.exec(&h.conn, pragma), pragma)
	h.cards = sqlite.new_card_repository(&h.card_impl, &h.conn)
	h.attention = sqlite.new_attention_repository(&h.attention_impl, &h.conn)
	h.tasks = sqlite.new_taskchain_repository(&h.task_impl, &h.conn)
	h.content = sqlite.new_content_repository(&h.content_impl, &h.conn)
	h.agents = sqlite.new_agent_repository(&h.agent_impl, &h.conn)
	h.repos = {content = h.content, agents = h.agents, taskchains = h.tasks, cards = h.cards, attention = h.attention, event_outbox = sqlite.new_event_outbox_repository(&h.outbox_impl, &h.conn)}
	h.factory = sqlite.new_unit_of_work_factory(&h.factory_impl, &h.conn, &h.repos)
	h.clock = platform.real_clock()
	h.ids = platform.real_id_generator()
	h.engine = {repo = &h.tasks, agents = &h.agents, clock = &h.clock, ids = &h.ids}
	h.taskchains = {repo = &h.tasks, agents = &h.agents, clock = &h.clock, ids = &h.ids, engine = &h.engine}
	h.content_svc = {content = &h.content, agents = &h.agents, clock = &h.clock, ids = &h.ids, uow_factory = &h.factory}
	h.svc = card.new_card_service(cards = &h.cards, projects = nil, taskchains = &h.taskchains, content = &h.content_svc, uow_factory = &h.factory, clock = &h.clock, ids = &h.ids)
	card.init_attention(&h.svc, &h.attention)
	events.init_attention_debouncer(&h.versions, nil, time.Hour)
	h.svc.card_changed = {
		ctx = &h.versions,
		changed = proc(ctx: rawptr, owner, kind, id: string) { events.attention_debouncer_note((^events.Attention_Debouncer)(ctx), owner, kind, id) },
		version = proc(ctx: rawptr, owner: string) -> (string, u64) { return events.attention_debouncer_version((^events.Attention_Debouncer)(ctx), owner) },
	}
}

text :: proc(n: int) -> string {
	WORDS :: "the plan keeps the current layout and changes how the list is read so that a change is small "
	b := strings.builder_make(context.temp_allocator)
	for strings.builder_len(b) < n do strings.write_string(&b, WORDS)
	return strings.trim_space(strings.to_string(b)[:n])
}

// A ticket block with a structured ask. full = every REQ-ASK field at its limit.
block :: proc(i: int, full: bool) -> string {
	headline, gist, gists, options, links := 60, 80, 2, 3, 1
	hint := 0
	if full do headline, gist, gists, options, links, hint = 89, 119, 3, 4, 3, 79
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"kind":"human","since_ms":%d,"reason":"%s","user_ask":{{"v":1,"headline":"%s","gist":[`, i, text(200), text(headline))
	for n in 0 ..< gists do fmt.sbprintf(&b, `%s"%s"`, "," if n > 0 else "", text(gist))
	strings.write_string(&b, `],"options":[`)
	for n in 0 ..< options {
		fmt.sbprintf(&b, `%s{{"id":"o%d","label":"%s"`, "," if n > 0 else "", n, text(39 if full else 18))
		if hint > 0 do fmt.sbprintf(&b, `,"hint":"%s"`, text(hint))
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, `],"recommended":"o0","links":[`)
	for n in 0 ..< links do fmt.sbprintf(&b, `%s{{"label":"%s","ref":"artifact://art_18ec920a2f324fb%d"}}`, "," if n > 0 else "", text(39 if full else 12), n)
	strings.write_string(&b, `]}}`)
	return strings.to_string(b)
}

save_task :: proc(i: int, full: bool, at: string, state := domain.Task_State.Backlog) -> domain.Task_ID {
	id := domain.Task_ID(fmt.tprintf("task_18ecbcc7e8a%05d", i))
	_, ok, err := iface.taskchain_save_task(&hub.tasks, {
		task_id = id, chain_id = chain_id(i), owner_user_id = OWNER, title = text(60), state = state, priority = .P1, publish_state = .Published, kind = .Task,
		brief_json = `{"goal":"g"}`, blocked_on_json = block(i, full) if state == .Backlog else "", attempt_no = 1, created_at = at, updated_at = at,
	})
	check(ok, err.message)
	return id
}

chain_id :: proc(i: int) -> domain.Task_Chain_ID { return domain.Task_Chain_ID(fmt.tprintf("chain_18ec90bc75e2%04d", i % CHAINS)) }

at :: proc(i: int) -> string { return platform.format_rfc3339_utc(time.time_add(time.now(), -time.Duration(i) * time.Minute)) }

seed :: proc() {
	h := &hub
	sql(&h.conn, "BEGIN;")
	for i in 0 ..< CHAINS {
		_, ok, err := iface.taskchain_save_chain(&h.tasks, {chain_id = chain_id(i), owner_user_id = OWNER, title = text(40), status = .Active, kind = domain.CHAIN_KIND_MIXED_WORK, publish_state = .Published, created_at = at(0), updated_at = at(0)})
		check(ok, err.message)
	}
	for i in 0 ..< TASKS do _ = save_task(i, false, at(i))
	for i in 0 ..< MESSAGES {
		conv, inst := fmt.tprintf("chat_18ec90bc75fa%04d", i), fmt.tprintf("inst_18eca50eaa15%04d", i)
		_, ok, err := iface.content_save_conversation(&h.content, {conversation_id = conv, owner_user_id = OWNER, agent_instance_id = inst, chain_id = string(chain_id(i)), created_at = at(i), updated_at = at(i)})
		check(ok, err.message)
		_, ok, err = iface.content_save_message(&h.content, {message_id = fmt.tprintf("msg_%s", conv), conversation_id = conv, owner_user_id = OWNER, direction = "agent_to_user", sender_agent_instance_id = inst, body = text(400), metadata_json = `{"options":["Keep the current layout","Use the new one","Ask again later"]}`, created_at = at(i)})
		check(ok, err.message)
	}
	for i in 0 ..< MEMORIES do sql(&h.conn, `INSERT INTO memories (memory_id, owner_user_id, agent_ids, project_ids, template_ids, bridge_ids, type, status, title, description, body, evidence, expires_at, proposed_in_chain_id, created_at, updated_at) VALUES ('mem_18ecbcc7%04d', '%s', '[]', '[]', '[]', '[]', 'fact', 'pending', '%s', '%s', '%s', '', '', '%s', '%s', '%s');`, i, OWNER, text(60), text(120), text(800), chain_id(i), at(i), at(i))
	sql(&h.conn, "COMMIT;")

	// The recheck turns the marks the writes left into the live cards.
	start := time.tick_now()
	stats := card.reconcile_attention_changed(&h.svc)
	fmt.printfln("seeded: %d marked sources projected in %v", stats.projected, time.tick_since(start))
	check(stats.failed == 0 && stats.projected == TASKS + MESSAGES + MEMORIES, stats)
	sql(&h.conn, `WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < %d)
INSERT INTO cards (card_id, owner_user_id, project_id, title, rationale, scope, provider, confidence, source_refs_json, status, operations_json, guard_json, snooze_until, ttl_at, created_at, updated_at, kind, attention_since, source_marker, details_json, action_refs_json)
SELECT printf('crd_act_%%06d', i), '%s', '', '%s', '%s', 'project', 'agent_action', 1, '[]', 'pending', '[{{"op":"issue.create","label":"Create issue","args":{{"title":"x"}}}}]', '{{}}', '', '', '%s', '%s', 'approval', '%s', '', '{{}}', '{{}}' FROM n;`, APPROVALS, OWNER, text(60), text(200), at(0), at(0), at(0))
	// Settled rows are copies of the live ones, as the sources leave them.
	sql(&h.conn, `WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < %d),
live AS (SELECT *, row_number() OVER (ORDER BY card_id) - 1 AS k FROM cards)
INSERT INTO cards (card_id, owner_user_id, project_id, title, rationale, scope, provider, confidence, source_refs_json, status, operations_json, guard_json, snooze_until, ttl_at, created_at, updated_at, kind, attention_since, source_marker, details_json, action_refs_json)
SELECT printf('%%s_s%%06d', card_id, i), owner_user_id, project_id, title, rationale, scope, provider, confidence, source_refs_json, CASE i %% 4 WHEN 0 THEN 'accepted' WHEN 1 THEN 'rejected' WHEN 2 THEN 'discarded' ELSE 'resolved' END, operations_json, guard_json, '', '', created_at, updated_at, kind, attention_since, source_marker, details_json, action_refs_json
FROM n JOIN live ON k = i %% %d;`, SETTLED, TASKS + MESSAGES + MEMORIES + APPROVALS)
	for c in ([]struct{status, where_sql: string, want: int}{
		{"live", "status IN ('pending', 'snoozed')", TASKS + MESSAGES + MEMORIES + APPROVALS},
		{"settled", "status NOT IN ('pending', 'snoozed')", SETTLED},
	}) {
		sql(&h.conn, "CREATE TEMP TABLE chk AS SELECT count(*) AS n FROM cards WHERE %s;", c.where_sql)
		sql(&h.conn, "CREATE TEMP TRIGGER chk_t BEFORE UPDATE ON chk WHEN OLD.n != %d BEGIN SELECT RAISE(ABORT, 'count'); END; UPDATE chk SET n = n; DROP TABLE chk;", c.want)
		fmt.printfln("%s cards: %d", c.status, c.want)
	}
}

auth := contracts.Auth_Context{kind = .Session, user_id = string(OWNER)}

cpu_now :: proc() -> time.Duration {
	ts: posix.timespec
	posix.clock_gettime(.THREAD_CPUTIME_ID, &ts)
	return time.Duration(ts.tv_sec) * time.Second + time.Duration(ts.tv_nsec)
}

Result :: struct { median, p95, cpu: time.Duration, bytes: int }

// Wall time includes waiting for a busy machine; cpu is the median of this
// thread's own work.
measure :: proc(label: string, run: proc() -> (bytes: int)) -> (r: Result) {
	wall, cpu: [RUNS]time.Duration
	for i in 0 ..< RUNS {
		start, cpu_start := time.tick_now(), cpu_now()
		r.bytes = run()
		cpu[i], wall[i] = cpu_now() - cpu_start, time.tick_since(start)
		free_all(context.temp_allocator)
	}
	slice.sort(wall[:])
	slice.sort(cpu[:])
	r.median, r.p95, r.cpu = wall[RUNS / 2], wall[RUNS * 95 / 100], cpu[RUNS / 2]
	fmt.printfln("%-58s wall median %.2f ms  p95 %.2f ms  cpu median %.2f ms  %d bytes", label, ms(r.median), ms(r.p95), ms(r.cpu), r.bytes)
	return
}

ms :: proc(d: time.Duration) -> f64 { return time.duration_milliseconds(d) }

target :: proc(name: string, ok: bool) { fmt.printfln("  target %s: %s", name, "met" if ok else "MISSED") }

Page_Kind :: struct { kind, label: string }
PAGES := [?]Page_Kind{
	{"", "first page, every kind (read, display, JSON)"}, {"task", "first page, tickets"}, {"message", "first page, questions"},
	{"memory", "first page, memories"}, {"approval", "first page, action cards"},
}

page_bytes :: proc(filters: card.Attention_Filters, kind := "") -> int {
	context.allocator = context.temp_allocator
	f := filters
	f.light = true
	r, err := card.list_attention(&hub.svc, auth, "all", kind, true, f)
	check(err.code == .None && len(r.items) > 0, kind, err.message)
	return len(http.attention_result_json(r, true, true))
}

query_run :: proc() -> int {
	context.allocator = context.temp_allocator
	q := card.attention_page_query(time.now(), 0, true)
	q.limit = 51
	rows, counts, _, _, err := iface.attention_read_page(&hub.attention, OWNER, q)
	check(err.code == .None && len(rows) == 51 && counts.task == TASKS && counts.message == MESSAGES && counts.memory == MEMORIES && counts.approval == APPROVALS, counts)
	return 0
}

changes_bytes :: proc(id: string, scopes: []card.Attention_Scope) -> int {
	context.allocator = context.temp_allocator
	r, err := card.list_attention_changes(&hub.svc, auth, {id}, scopes)
	check(err.code == .None && len(r.items) == 1 && len(r.views) == len(scopes), err.message)
	return len(http.attention_changes_json(r))
}

main :: proc() {
	keep := os.get_env("ATTENTION_LOAD_KEEP_DB", context.temp_allocator) != ""
	path := fmt.aprintf("%s/.cache/heimdall-tests/attention_load_%d.db", os.get_env("HOME", context.temp_allocator), os.get_pid())
	defer if !keep do for suffix in ([]string{"", "-wal", "-shm"}) do _ = os.remove(fmt.tprintf("%s%s", path, suffix))
	open(path)
	defer sqlite.close(&hub.conn)
	seed()
	free_all(context.temp_allocator)

	fmt.println("\nList (cards sized as agents write them)")
	query := measure("list query (SQL, whole deck, 51 rows)", query_run)
	target("list query under 20 ms (p95 wall)", query.p95 < QUERY_TARGET)
	worst := 0
	for p in PAGES {
		@(static) kind: string
		kind = p.kind
		worst = max(worst, measure(p.label, proc() -> int { return page_bytes({}, kind) }).bytes)
	}
	target("page at most 50 KB", worst <= PAGE_TARGET)
	_ = measure("chat tray, one chain", proc() -> int { return page_bytes({chain_id = string(chain_id(3))}) })
	_ = measure("bar counts", proc() -> int {
		context.allocator = context.temp_allocator
		r, err := card.list_attention(&hub.svc, auth, "24h", "", false)
		check(err.code == .None, err.message)
		return len(http.attention_result_json(r, false, false))
	})

	fmt.println("\nOne changed card")
	_ = measure("changes, 1 card, 1 scope", proc() -> int { return changes_bytes("crd_task_task_18ecbcc7e8a00007", {{"all", "", ""}}) })
	_ = measure("changes, 1 card, 2 scopes (bar and tray)", proc() -> int { return changes_bytes("crd_task_task_18ecbcc7e8a00007", {{"24h", "", ""}, {"all", string(chain_id(7)), ""}}) })

	fmt.println("\nRecheck")
	start := time.tick_now()
	none := card.reconcile_attention_changed(&hub.svc)
	fmt.printfln("changed-only, nothing changed: %d rechecked in %v", none.projected, time.tick_since(start))
	check(none.projected == 0 && none.failed == 0, none)
	for i in 0 ..< 10 do _ = save_task(i, false, at(0), .Done)
	start = time.tick_now()
	ten := card.reconcile_attention_changed(&hub.svc)
	fmt.printfln("changed-only, 10 tickets changed unnoticed: %d rechecked in %v", ten.projected, time.tick_since(start))
	check(ten.projected == 10 && ten.failed == 0, ten)
	start = time.tick_now()
	full := card.reconcile_attention(&hub.svc)
	fmt.printfln("full check: %d rechecked in %v", full.projected, time.tick_since(start))
	check(full.failed == 0, full)

	fmt.println("\nList, every ticket ask at its REQ-ASK limits")
	for i in 10 ..< TASKS do _ = save_task(i, true, at(i))
	grown := card.reconcile_attention_changed(&hub.svc)
	check(grown.failed == 0 && grown.projected == TASKS - 10, grown)
	bytes := measure("first page of tickets, all asks at their limits", proc() -> int { return page_bytes({}, "task") }).bytes
	target("page at most 50 KB", bytes <= PAGE_TARGET)
	fmt.println("ATTENTION LOAD TEST DONE")
}
