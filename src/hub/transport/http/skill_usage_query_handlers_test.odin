package http

// Skill usage reads (docs/plans/skills-catalog-and-usage.md §3.2, §4.3,
// ticket T7): GET /api/v1/skill-usage for every group_by over a seeded
// dataset, keyset paging on /events, loads_30d/last_used_at in the list and
// per-bridge delivery status in the detail. Real session auth, real SQLite.

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import sqlite "odin_test:hub/repository/sqlite"
import auth_service "odin_test:hub/service/auth"
import skill_service "odin_test:hub/service/skill"
import user_service "odin_test:hub/service/user"

@(private = "file")
Usage_Query_Fixture :: struct {
	conn:           sqlite.Conn,
	us_repo_sqlite: sqlite.User_Repo_SQLite,
	us_repo:        iface.User_Repository,
	clock:          platform.Clock,
	ids:            platform.ID_Generator,
	us_svc:         user_service.User_Service,
	auth_svc:       auth_service.Auth_Service,
	skills_impl:    sqlite.Skill_Repo_SQLite,
	skills_repo:    iface.Skill_Repository,
	content_impl:   sqlite.Content_Repo_SQLite,
	content_repo:   iface.Content_Repository,
	usage_impl:     sqlite.Skill_Usage_Repo_SQLite,
	usage_repo:     iface.Skill_Usage_Repository,
	vault_repo:     iface.Vault_Directory_Repository,
	svc:            skill_service.Skill_Service,
	h:              Skills_Handlers,
	base:           time.Time, // every seeded time is relative to this instant
}

// No owner has a vault: plaintext skill text is allowed (vaultless mode).
@(private = "file")
uq_no_vault :: proc(ctx: rawptr, user_id: string) -> (domain.Vault_Directory, bool, domain.Domain_Error) {
	return {}, false, {}
}

@(private = "file")
uq_setup :: proc(t: ^testing.T) -> ^Usage_Query_Fixture {
	f := new(Usage_Query_Fixture)
	conn, open_ok, _ := sqlite.open(":memory:")
	testing.expect(t, open_ok, "sqlite open ok")
	f.conn = conn
	mig_ok, _ := sqlite.run_migrations(&f.conn)
	testing.expect(t, mig_ok, "migrations ok")
	f.us_repo = sqlite.new_user_repository(&f.us_repo_sqlite, &f.conn)
	f.clock = platform.real_clock()
	f.ids = http_test_id_generator()
	f.us_svc = user_service.new_user_service_basic(&f.us_repo, &f.clock, &f.ids)
	f.auth_svc = auth_service.new_auth_service(auth_service.Auth_Config{auto_provision_users = true}, &f.us_svc)
	f.auth_svc.clock = &f.clock
	f.auth_svc.ids = &f.ids
	f.skills_repo = sqlite.new_skill_repository(&f.skills_impl, &f.conn)
	f.content_repo = sqlite.new_content_repository(&f.content_impl, &f.conn)
	f.usage_repo = sqlite.new_skill_usage_repository(&f.usage_impl, &f.conn)
	f.vault_repo = iface.Vault_Directory_Repository{get_directory = uq_no_vault}
	f.svc = skill_service.new_skill_service(&f.skills_repo, &f.content_repo, &f.vault_repo, &f.clock, &f.ids)
	f.svc.usage = &f.usage_repo
	f.base = time.now()
	f.h = Skills_Handlers{auth = &f.auth_svc, skills = &f.svc}
	return f
}

@(private = "file")
uq_call :: proc(f: ^Usage_Query_Fixture, handler: Handler_Proc, method, path, query, body, username: string) -> Response {
	headers: []contracts.HTTP_Header
	if username != "" do headers = http_test_session_headers(&f.auth_svc, username)
	return handler(rawptr(&f.h), Request{
		method = method, path = path, query = query, body = body,
		request_id = "req_usage_q", remote_addr = "127.0.0.1:4444", headers = headers,
	})
}

@(private = "file")
uq_day :: proc(f: ^Usage_Query_Fixture, days_ago: int) -> string {
	return platform.format_rfc3339_utc(time.time_add(f.base, -time.Duration(days_ago) * 24 * time.Hour))[:10]
}

@(private = "file")
uq_at :: proc(f: ^Usage_Query_Fixture, minutes_ago: int) -> string {
	return platform.format_rfc3339_utc(time.time_add(f.base, -time.Duration(minutes_ago) * time.Minute))
}

@(private = "file")
uq_report :: proc(t: ^testing.T, resp: Response) -> contracts.Skill_Usage_Report {
	testing.expectf(t, resp.status == 200, "%d %s", resp.status, resp.body)
	env: struct { data: contracts.Skill_Usage_Report `json:"data"` }
	testing.expect(t, json.unmarshal_string(resp.body, &env, allocator = context.temp_allocator) == nil, resp.body)
	return env.data
}

@(private = "file")
uq_loads :: proc(rows: []contracts.Skill_Usage_Row) -> string {
	b := strings.builder_make(context.temp_allocator)
	for r, i in rows {
		if i > 0 do strings.write_byte(&b, ' ')
		fmt.sbprintf(&b, "%s=%d/%d", r.key, r.loads, r.delivered)
	}
	return strings.to_string(b)
}

@(test)
test_skill_usage_rest_aggregates_paging_and_stats :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := uq_setup(t)
	defer { sqlite.close(&f.conn); free(f) }
	user := "usage_owner"
	owner: string
	{
		headers := http_test_login(t, &f.auth_svc, user)
		ctx, ok, _ := auth_service.resolve_auth_any(&f.auth_svc, auth_service.Auth_Request{remote_addr = "127.0.0.1:4444", headers = headers})
		testing.expect(t, ok)
		owner = strings.clone(ctx.user_id)
	}
	created := uq_call(f, create_skill_handler, "POST", "/api/v1/skills", "", `{"slug":"pdf-tools","title":"PDF","description":"d","body":"Use pdftotext."}`, user)
	if !testing.expectf(t, created.status == 201, "%d %s", created.status, created.body) do return
	detail_env: struct { data: contracts.Skill_Detail `json:"data"` }
	testing.expect(t, json.unmarshal_string(created.body, &detail_env, allocator = context.temp_allocator) == nil)
	skl := detail_env.data.skill_id
	testing.expect(t, strings.has_prefix(skl, "skl_"), skl)

	// Seeded dataset. Daily rollup:
	//   ham-ctl-reference agt_a claude: today 3 (1 delivered), -5d 2, -40d 7
	//   pdf-tools         agt_b codex:  today 4 (2 delivered)
	//   another owner's row, never visible.
	d0, d5, d40 := uq_day(f,0), uq_day(f,5), uq_day(f,40)
	seed := make([dynamic]string)
	append(&seed,
		fmt.tprintf("INSERT INTO skill_usage_daily VALUES ('%s','%s','builtin','ham-ctl-reference','agt_a','claude',3,1)", owner, d0),
		fmt.tprintf("INSERT INTO skill_usage_daily VALUES ('%s','%s','builtin','ham-ctl-reference','agt_a','claude',2,0)", owner, d5),
		fmt.tprintf("INSERT INTO skill_usage_daily VALUES ('%s','%s','builtin','ham-ctl-reference','agt_a','claude',7,0)", owner, d40),
		fmt.tprintf("INSERT INTO skill_usage_daily VALUES ('%s','%s','catalog','%s','agt_b','codex',4,2)", owner, d0, skl),
		fmt.tprintf("INSERT INTO skill_usage_daily VALUES ('usr_other','%s','builtin','ham-ctl-reference','agt_x','claude',100,0)", d0),
	)
	// Raw events: chain_1 has three ham-ctl-reference loads, chain_2 two pdf-tools loads.
	events := []struct{id, kind, ref, agent, chain, provider: string, minutes: int}{
		{"e1", "builtin", "ham-ctl-reference", "agt_a", "chain_1", "claude", 50},
		{"e2", "builtin", "ham-ctl-reference", "agt_a", "chain_1", "claude", 40},
		{"e3", "catalog", skl, "agt_b", "chain_2", "codex", 30},
		{"e4", "builtin", "ham-ctl-reference", "agt_a", "chain_1", "claude", 20},
		{"e5", "catalog", skl, "agt_b", "chain_2", "codex", 10},
	}
	for e in events {
		append(&seed, fmt.tprintf("INSERT INTO skill_usage_events(event_id, owner_user_id, skill_kind, skill_ref, skill_revision, agent_id, instance_id, chain_id, task_id, project_id, bridge_id, provider, signal, occurred_at) VALUES ('%s','%s','%s','%s',0,'%s','inst_1','%s','','','brg_1','%s','skill_tool','%s')",
			e.id, owner, e.kind, e.ref, e.agent, e.chain, e.provider, uq_at(f,e.minutes)))
	}
	append(&seed, fmt.tprintf("INSERT INTO skill_usage_events(event_id, owner_user_id, skill_kind, skill_ref, skill_revision, agent_id, instance_id, chain_id, task_id, project_id, bridge_id, provider, signal, occurred_at) VALUES ('ex','usr_other','builtin','ham-ctl-reference',0,'agt_x','inst_x','chain_x','','','brg_x','claude','skill_tool','%s')", uq_at(f,1)))
	// Deliveries of pdf-tools: two instances on brg_1, one skipped on brg_2.
	for d in ([]struct{inst, bridge, status, reason: string}{
		{"inst_1", "brg_1", "delivered", ""}, {"inst_2", "brg_1", "delivered", ""}, {"inst_3", "brg_2", "skipped", "vault_locked"},
	}) {
		append(&seed, fmt.tprintf("INSERT INTO skill_deliveries VALUES ('%s','catalog','%s','%s','agt_b','%s',1,1,'%s','%s','%s')", d.inst, skl, owner, d.bridge, d.status, d.reason, uq_at(f,5)))
	}
	for s in seed do testing.expectf(t, sqlite.exec(&f.conn, s), "seed: %s", s)

	// Unauthenticated, bad group_by, unknown skill.
	testing.expect_value(t, uq_call(f, skill_usage_report_handler, "GET", "/api/v1/skill-usage", "", "", "").status, 401)
	testing.expect_value(t, uq_call(f, skill_usage_report_handler, "GET", "/api/v1/skill-usage", "group_by=week", "", user).status, 400)
	testing.expect_value(t, uq_call(f, skill_usage_report_handler, "GET", "/api/v1/skill-usage", "skill=nope", "", user).status, 404)
	testing.expect_value(t, uq_call(f, skill_usage_report_handler, "GET", "/api/v1/skill-usage", "from=yesterday", "", user).status, 400)

	// day (default): ascending days from the rollup; today sums both skills.
	r := uq_report(t, uq_call(f, skill_usage_report_handler, "GET", "/api/v1/skill-usage", "", "", user))
	testing.expect_value(t, r.source, "daily")
	testing.expect_value(t, r.group_by, "day")
	testing.expect_value(t, uq_loads(r.rows), fmt.tprintf("%s=7/0 %s=2/0 %s=7/3", d40, d5, d0))
	// Quality comes from the compiled table (REQ-SKILL-7).
	found_claude_pty := false
	for q in r.quality do if q.provider == "claude" && q.transport == "pty" do found_claude_pty = q.quality == "exact"
	testing.expect(t, found_claude_pty, "quality lists claude/pty exact")
	testing.expect_value(t, len(r.quality), len(contracts.skill_usage_quality_table))

	// skill: keyed by slug, most loads first.
	r = uq_report(t, uq_call(f, skill_usage_report_handler, "GET", "/api/v1/skill-usage", "group_by=skill", "", user))
	testing.expect_value(t, uq_loads(r.rows), "ham-ctl-reference=12/1 pdf-tools=4/2")
	testing.expect(t, len(r.rows) == 2 && r.rows[1].skill_kind == "catalog" && r.rows[1].skill_ref == skl)

	// agent and provider, with filters.
	r = uq_report(t, uq_call(f, skill_usage_report_handler, "GET", "/api/v1/skill-usage", "group_by=agent", "", user))
	testing.expect_value(t, uq_loads(r.rows), "agt_a=12/1 agt_b=4/2")
	r = uq_report(t, uq_call(f, skill_usage_report_handler, "GET", "/api/v1/skill-usage", "group_by=provider&skill=pdf-tools", "", user))
	testing.expect_value(t, uq_loads(r.rows), "codex=4/2")
	r = uq_report(t, uq_call(f, skill_usage_report_handler, "GET", "/api/v1/skill-usage", fmt.tprintf("group_by=day&provider=claude&from=%s", uq_day(f,10)), "", user))
	testing.expect_value(t, uq_loads(r.rows), fmt.tprintf("%s=2/0 %s=3/1", d5, d0))
	r = uq_report(t, uq_call(f, skill_usage_report_handler, "GET", "/api/v1/skill-usage", fmt.tprintf("group_by=skill&agent_id=agt_a&to=%s", d5), "", user))
	testing.expect_value(t, uq_loads(r.rows), "ham-ctl-reference=9/0")

	// chain reads raw events.
	r = uq_report(t, uq_call(f, skill_usage_report_handler, "GET", "/api/v1/skill-usage", "group_by=chain", "", user))
	testing.expect_value(t, r.source, "events")
	testing.expect_value(t, uq_loads(r.rows), "chain_1=3/0 chain_2=2/0")
	// A window starting at a time of day inside retention reads events too.
	r = uq_report(t, uq_call(f, skill_usage_report_handler, "GET", "/api/v1/skill-usage", fmt.tprintf("group_by=skill&from=%s", uq_at(f,35)), "", user))
	testing.expect_value(t, r.source, "events")
	testing.expect_value(t, uq_loads(r.rows), "pdf-tools=2/0 ham-ctl-reference=1/0")

	// Events: newest first, keyset paging on seq, owner-scoped.
	Page :: struct {
		data: []contracts.Skill_Usage_Event_View `json:"data"`,
		page: struct { has_more: bool `json:"has_more"`, next_cursor: json.Value `json:"next_cursor"` } `json:"page"`,
	}
	read_page :: proc(t: ^testing.T, resp: Response) -> (ids: string, cursor: string, more: bool) {
		testing.expectf(t, resp.status == 200, "%d %s", resp.status, resp.body)
		p: Page
		testing.expect(t, json.unmarshal_string(resp.body, &p, allocator = context.temp_allocator) == nil, resp.body)
		b := strings.builder_make(context.temp_allocator)
		for e, i in p.data {
			if i > 0 do strings.write_byte(&b, ' ')
			fmt.sbprintf(&b, "%s:%s", e.slug, e.chain_id)
		}
		c, _ := p.page.next_cursor.(json.String)
		return strings.to_string(b), string(c), p.page.has_more
	}
	ids, cursor, more := read_page(t, uq_call(f, skill_usage_events_handler, "GET", "/api/v1/skill-usage/events", "limit=2", "", user))
	testing.expect_value(t, ids, "pdf-tools:chain_2 ham-ctl-reference:chain_1")
	testing.expect(t, more && cursor != "")
	ids, cursor, more = read_page(t, uq_call(f, skill_usage_events_handler, "GET", "/api/v1/skill-usage/events", fmt.tprintf("limit=2&cursor=%s", cursor), "", user))
	testing.expect_value(t, ids, "pdf-tools:chain_2 ham-ctl-reference:chain_1")
	testing.expect(t, more && cursor != "")
	ids, cursor, more = read_page(t, uq_call(f, skill_usage_events_handler, "GET", "/api/v1/skill-usage/events", fmt.tprintf("limit=2&cursor=%s", cursor), "", user))
	testing.expect_value(t, ids, "ham-ctl-reference:chain_1")
	testing.expect(t, !more && cursor == "")
	ids, _, _ = read_page(t, uq_call(f, skill_usage_events_handler, "GET", "/api/v1/skill-usage/events", "skill=pdf-tools", "", user))
	testing.expect_value(t, ids, "pdf-tools:chain_2 pdf-tools:chain_2")
	testing.expect_value(t, uq_call(f, skill_usage_events_handler, "GET", "/api/v1/skill-usage/events", "cursor=abc", "", user).status, 400)
	testing.expect_value(t, uq_call(f, skill_usage_events_handler, "GET", "/api/v1/skill-usage/events", "", "", "").status, 401)

	// The merged list carries loads_30d (the -40d day is outside) and last_used_at.
	list := uq_call(f, list_skills_handler, "GET", "/api/v1/skills", "", "", user)
	testing.expectf(t, list.status == 200, "%d %s", list.status, list.body)
	list_env: struct { data: []contracts.Skill_Summary `json:"data"` }
	testing.expect(t, json.unmarshal_string(list.body, &list_env, allocator = context.temp_allocator) == nil)
	seen := 0
	for row in list_env.data {
		switch row.slug {
		case "ham-ctl-reference":
			seen += 1
			testing.expect_value(t, row.loads_30d, i64(5))
			testing.expect_value(t, row.last_used_at, uq_at(f,20))
		case "pdf-tools":
			seen += 1
			testing.expect_value(t, row.loads_30d, i64(4))
			testing.expect_value(t, row.last_used_at, uq_at(f,10))
		case:
			// No usage seeded for any other skill.
			testing.expectf(t, row.loads_30d == 0 && row.last_used_at == "", "%s has no usage", row.slug)
		}
	}
	testing.expect_value(t, seen, 2)

	// The detail carries per-bridge delivery status (§4.3).
	detail := uq_call(f, skill_detail_handler, "GET", "/api/v1/skills/pdf-tools", "", "", user)
	testing.expectf(t, detail.status == 200, "%d %s", detail.status, detail.body)
	testing.expect(t, json.unmarshal_string(detail.body, &detail_env, allocator = context.temp_allocator) == nil)
	dl := detail_env.data.deliveries
	if testing.expect_value(t, len(dl), 2) {
		testing.expect(t, dl[0].bridge_id == "brg_1" && dl[0].delivered == 2 && dl[0].skipped == 0 && dl[0].revision == 1 && dl[0].reason == "" && dl[0].last_reported_at == uq_at(f,5))
		testing.expect(t, dl[1].bridge_id == "brg_2" && dl[1].delivered == 0 && dl[1].skipped == 1 && dl[1].revision == 0 && dl[1].reason == "vault_locked")
	}
}
