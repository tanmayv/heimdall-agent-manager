package http

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import content_service "odin_test:hub/service/content"
import events "odin_test:hub/service/events"

// REST and agent-action artifact versions (REQ-ART-V1..V4): upload, 409
// version_conflict, versioned content/download, rollback, multipart, events.

@(private = "file")
Av_Fixture :: struct {
	f:    ^wire_fixture,
	impl: sqlite.Content_Repo_SQLite,
	repo: iface.Content_Repository,
	svc:  content_service.Content_Service,
	bus:  events.User_Event_Bus,
	ch:   Content_Handlers,
}

@(private = "file")
av_setup :: proc(t: ^testing.T, tag: string) -> ^Av_Fixture {
	x := new(Av_Fixture, context.temp_allocator)
	x.f = wire_setup(t, tag)
	x.repo = sqlite.new_content_repository(&x.impl, &x.f.conn)
	x.svc = content_service.new_content_service(&x.repo, &x.f.ag_repo, &x.f.br_repo, nil, &x.f.tc_repo, &x.f.clock, &x.f.ids)
	x.f.ah.content = &x.svc
	x.f.ah.event_bus = &x.bus
	x.ch = Content_Handlers{auth = &x.f.auth_svc, content = &x.svc, event_bus = &x.bus}
	return x
}

@(private = "file")
av_get :: proc(x: ^Av_Fixture, path, query: string) -> Request {
	r := wire_cookie_request(x.f, "GET", path, "")
	r.query = query
	return r
}

@(private = "file")
av_header :: proc(resp: Response, name: string) -> string {
	for h in resp.headers do if h.name == name do return h.value
	return ""
}

Av_Version_Wire :: struct { version_no, size_bytes, rollback_of: int, link, change_summary, author_kind, author_id, author_instance_id: string }
Av_Result_Wire :: struct { data: struct { artifact: struct { artifact_id: string, current_version, version_count: int }, version: Av_Version_Wire } }

@(test)
test_artifact_versions_rest_flow :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	x := av_setup(t, "artifact-versions-rest")
	defer wire_teardown(x.f)

	created := create_artifact_handler(&x.ch, wire_cookie_request(x.f, "POST", "/api/v1/artifacts", `{"name":"plan.md","kind":"markdown","content_type":"text/markdown","content":"v1 body"}`))
	if !testing.expect_value(t, created.status, 201) do return
	art: struct { data: struct { artifact_id: string, current_version, version_count: int } }
	testing.expect(t, json.unmarshal_string(created.body, &art, .JSON, context.temp_allocator) == nil)
	id := art.data.artifact_id
	testing.expect_value(t, art.data.current_version, 1)
	testing.expect_value(t, art.data.version_count, 1)
	base := fmt.tprintf("/api/v1/artifacts/%s", id)

	// Upload v2 (JSON, base64) and publish one artifact resource_changed.
	seq := x.bus.event_seq
	up := create_artifact_version_handler(&x.ch, wire_cookie_request(x.f, "POST", strings.concatenate({base, "/versions"}), `{"base_version":1,"content_base64":"djIgYm9keQ==","change_summary":"vault:v2:sealed"}`))
	if !testing.expectf(t, up.status == 201, "upload: %d %s", up.status, up.body) do return
	res: Av_Result_Wire
	testing.expect(t, json.unmarshal_string(up.body, &res, .JSON, context.temp_allocator) == nil)
	testing.expect_value(t, res.data.artifact.current_version, 2)
	testing.expect_value(t, res.data.version.version_no, 2)
	testing.expect_value(t, res.data.version.link, fmt.tprintf("artifact://%s@v2", id))
	testing.expect_value(t, res.data.version.change_summary, "vault:v2:sealed")
	testing.expect_value(t, res.data.version.author_kind, "user")
	testing.expect_value(t, x.bus.event_seq, seq + 1)

	// Stale base: 409 version_conflict with current_version, nothing published.
	conflict := create_artifact_version_handler(&x.ch, wire_cookie_request(x.f, "POST", strings.concatenate({base, "/versions"}), `{"base_version":1,"content":"lost"}`))
	testing.expect_value(t, conflict.status, 409)
	testing.expectf(t, strings.contains(conflict.body, `"version_conflict"`) && strings.contains(conflict.body, `"current_version":2`), "conflict body %s", conflict.body)
	testing.expect_value(t, x.bus.event_seq, seq + 1)
	// Missing base_version is a validation error, not a blind overwrite.
	missing := create_artifact_version_handler(&x.ch, wire_cookie_request(x.f, "POST", strings.concatenate({base, "/versions"}), `{"content":"x"}`))
	testing.expect_value(t, missing.status, 400)

	// Versioned content and download.
	c1 := artifact_content_handler(&x.ch, av_get(x, strings.concatenate({base, "/content"}), "version=1"))
	testing.expect_value(t, c1.status, 200)
	testing.expect_value(t, c1.body, "v1 body")
	testing.expect_value(t, av_header(c1, "X-Artifact-Version"), "1")
	testing.expect(t, strings.contains(av_header(c1, "Cache-Control"), "immutable"))
	head := artifact_content_handler(&x.ch, av_get(x, strings.concatenate({base, "/content"}), ""))
	testing.expect_value(t, head.body, "v2 body")
	testing.expect_value(t, av_header(head, "X-Artifact-Version"), "2")
	dl := artifact_download_handler(&x.ch, av_get(x, strings.concatenate({base, "/download"}), "version=v2"))
	testing.expect_value(t, dl.body, "v2 body")
	testing.expect(t, strings.has_prefix(av_header(dl, "Content-Disposition"), "attachment"))
	testing.expect_value(t, artifact_content_handler(&x.ch, av_get(x, strings.concatenate({base, "/content"}), "version=9")).status, 404)
	testing.expect_value(t, artifact_content_handler(&x.ch, av_get(x, strings.concatenate({base, "/content"}), "version=abc")).status, 400)

	// Rollback to v1 creates v3; history is preserved.
	rb := rollback_artifact_handler(&x.ch, wire_cookie_request(x.f, "POST", strings.concatenate({base, "/rollback"}), `{"target_version":1,"base_version":2}`))
	if !testing.expectf(t, rb.status == 201, "rollback: %d %s", rb.status, rb.body) do return
	testing.expect(t, json.unmarshal_string(rb.body, &res, .JSON, context.temp_allocator) == nil)
	testing.expect_value(t, res.data.version.version_no, 3)
	testing.expect_value(t, res.data.version.rollback_of, 1)
	testing.expect_value(t, x.bus.event_seq, seq + 2)
	testing.expect_value(t, artifact_content_handler(&x.ch, av_get(x, strings.concatenate({base, "/content"}), "version=3")).body, "v1 body")
	testing.expect_value(t, artifact_content_handler(&x.ch, av_get(x, strings.concatenate({base, "/content"}), "version=2")).body, "v2 body")

	// Multipart upload of v4.
	boundary :: "avBoundary42"
	body := strings.concatenate({"--", boundary, "\r\nContent-Disposition: form-data; name=\"base_version\"\r\n\r\n3\r\n--", boundary,
		"\r\nContent-Disposition: form-data; name=\"file\"; filename=\"plan.md\"\r\nContent-Type: text/plain\r\n\r\nv4 multipart\r\n--", boundary, "--\r\n"})
	mp := wire_cookie_request(x.f, "POST", strings.concatenate({base, "/versions"}), body)
	headers := make([dynamic]contracts.HTTP_Header)
	append(&headers, ..mp.headers)
	append(&headers, contracts.HTTP_Header{name = "Content-Type", value = "multipart/form-data; boundary=" + boundary})
	mp.headers = headers[:]
	up4 := create_artifact_version_handler(&x.ch, mp)
	if !testing.expectf(t, up4.status == 201, "multipart: %d %s", up4.status, up4.body) do return
	testing.expect_value(t, artifact_content_handler(&x.ch, av_get(x, strings.concatenate({base, "/content"}), "version=4")).body, "v4 multipart")

	// List: newest first, metadata only, paged with before=.
	list := list_artifact_versions_handler(&x.ch, av_get(x, strings.concatenate({base, "/versions"}), "limit=3"))
	testing.expect_value(t, list.status, 200)
	page: struct { data: []Av_Version_Wire, page: struct { has_more: bool, next_cursor: string } }
	testing.expect(t, json.unmarshal_string(list.body, &page, .JSON, context.temp_allocator) == nil)
	if testing.expect_value(t, len(page.data), 3) {
		testing.expect_value(t, page.data[0].version_no, 4)
		testing.expect_value(t, page.data[2].version_no, 2)
	}
	testing.expect(t, page.page.has_more)
	testing.expect_value(t, page.page.next_cursor, "2")
	testing.expect(t, !strings.contains(list.body, `"content"`), "listing never carries payloads")
	rest := list_artifact_versions_handler(&x.ch, av_get(x, strings.concatenate({base, "/versions"}), "before=2"))
	testing.expect(t, json.unmarshal_string(rest.body, &page, .JSON, context.temp_allocator) == nil)
	if testing.expect_value(t, len(page.data), 1) do testing.expect_value(t, page.data[0].version_no, 1)

	// Existing contracts: detail and PATCH metadata keep working, with additive version fields.
	detail := artifact_detail_handler(&x.ch, av_get(x, base, ""))
	testing.expect(t, strings.contains(detail.body, `"current_version":4`) && strings.contains(detail.body, `"version_count":4`))
	patched := patch_artifact_handler(&x.ch, wire_cookie_request(x.f, "PATCH", base, `{"name":"renamed.md"}`))
	testing.expect_value(t, patched.status, 200)
	testing.expect_value(t, artifact_content_handler(&x.ch, av_get(x, strings.concatenate({base, "/content"}), "")).body, "v4 multipart")
	testing.expect_value(t, artifact_content_handler(&x.ch, av_get(x, strings.concatenate({base, "/content"}), "version=1")).body, "v1 body")
}

@(test)
test_artifact_versions_agent_actions :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	x := av_setup(t, "artifact-versions-agent")
	defer wire_teardown(x.f)
	_, agent_saved, _ := iface.agent_save(&x.f.ag_repo, domain.Agent{agent_id = "agt_wire_tb2", owner_user_id = x.f.owner, name = "Worker", slug = "artifact-version-worker"})
	testing.expect(t, agent_saved)
	created := agent_action_artifact_create_handler(&x.f.ah, wire_agent_request(x.f, "artifact/create", `{"agent_instance_id":"inst_wire_tb2","params":{"name":"report","kind":"markdown","content":"agent v1"}}`))
	if !testing.expect_value(t, created.status, 201) do return
	art: struct { data: struct { artifact_id: string } }
	testing.expect(t, json.unmarshal_string(created.body, &art, .JSON, context.temp_allocator) == nil)
	id := art.data.artifact_id

	seq := x.bus.event_seq
	up := agent_action_artifact_update_handler(&x.f.ah, wire_agent_request(x.f, "artifact/update", fmt.tprintf(`{{"agent_instance_id":"inst_wire_tb2","params":{{"artifact_id":"%s","base_version":1,"content":"agent v2","change_summary":"vault:v2:s"}}}}`, id)))
	if !testing.expectf(t, up.status == 201, "update: %d %s", up.status, up.body) do return
	res: Av_Result_Wire
	testing.expect(t, json.unmarshal_string(up.body, &res, .JSON, context.temp_allocator) == nil)
	testing.expect_value(t, res.data.version.version_no, 2)
	testing.expect_value(t, res.data.version.author_kind, "agent")
	testing.expect_value(t, res.data.version.author_instance_id, x.f.instance_id)
	testing.expect(t, x.bus.event_seq > seq, "update publishes artifact resource_changed")

	stale := agent_action_artifact_update_handler(&x.f.ah, wire_agent_request(x.f, "artifact/update", fmt.tprintf(`{{"agent_instance_id":"inst_wire_tb2","params":{{"artifact_id":"%s","base_version":1,"content":"stale"}}}}`, id)))
	testing.expect_value(t, stale.status, 409)
	testing.expect(t, strings.contains(stale.body, `"version_conflict"`) && strings.contains(stale.body, `"current_version":2`))

	versions := agent_action_artifact_versions_handler(&x.f.ah, wire_agent_request(x.f, "artifact/versions", fmt.tprintf(`{{"agent_instance_id":"inst_wire_tb2","params":{{"artifact_id":"%s"}}}}`, id)))
	testing.expect_value(t, versions.status, 200)
	testing.expect(t, strings.contains(versions.body, `"version_no":2`) && strings.contains(versions.body, `"version_no":1`))

	content1 := agent_action_artifact_content_handler(&x.f.ah, wire_agent_request(x.f, "artifact/content", fmt.tprintf(`{{"agent_instance_id":"inst_wire_tb2","params":{{"artifact_id":"%s","version":1}}}}`, id)))
	testing.expectf(t, strings.contains(content1.body, `"content":"agent v1"`) && strings.contains(content1.body, `"version_no":1`), "content v1: %s", content1.body)
	head := agent_action_artifact_content_handler(&x.f.ah, wire_agent_request(x.f, "artifact/content", fmt.tprintf(`{{"agent_instance_id":"inst_wire_tb2","params":{{"artifact_id":"%s"}}}}`, id)))
	testing.expectf(t, strings.contains(head.body, `"content":"agent v2"`) && strings.contains(head.body, `"version_no":2`), "content head: %s", head.body)
	show := agent_action_artifact_show_handler(&x.f.ah, wire_agent_request(x.f, "artifact/show", fmt.tprintf(`{{"agent_instance_id":"inst_wire_tb2","params":{{"artifact_id":"%s","version":"v1","with_content":true}}}}`, id)))
	testing.expectf(t, strings.contains(show.body, `"content":"agent v1"`) && strings.contains(show.body, `"version_no":1`) && strings.contains(show.body, `"current_version":2`), "show v1: %s", show.body)

	seq = x.bus.event_seq
	rb := agent_action_artifact_rollback_handler(&x.f.ah, wire_agent_request(x.f, "artifact/rollback", fmt.tprintf(`{{"agent_instance_id":"inst_wire_tb2","params":{{"artifact_id":"%s","target_version":1}}}}`, id)))
	if !testing.expectf(t, rb.status == 201, "rollback: %d %s", rb.status, rb.body) do return
	testing.expect(t, json.unmarshal_string(rb.body, &res, .JSON, context.temp_allocator) == nil)
	testing.expect_value(t, res.data.version.version_no, 3)
	testing.expect_value(t, res.data.version.rollback_of, 1)
	testing.expect(t, x.bus.event_seq > seq, "rollback publishes artifact resource_changed")
	after := agent_action_artifact_content_handler(&x.f.ah, wire_agent_request(x.f, "artifact/content", fmt.tprintf(`{{"agent_instance_id":"inst_wire_tb2","params":{{"artifact_id":"%s"}}}}`, id)))
	testing.expect(t, strings.contains(after.body, `"content":"agent v1"`))
}

// Review blocker regression: PATCH metadata must never write a stale head back
// over a version committed after the caller read the row. A stale read, then a
// new version, then PATCH: the head, every version's bytes, current_version and
// the storage total are unchanged; only the name moves.
@(test)
test_artifact_patch_metadata_never_overwrites_a_newer_version :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	x := av_setup(t, "artifact-versions-patch-race")
	defer wire_teardown(x.f)
	created := create_artifact_handler(&x.ch, wire_cookie_request(x.f, "POST", "/api/v1/artifacts", `{"name":"doc.md","content":"version one"}`))
	if !testing.expect_value(t, created.status, 201) do return
	art: struct { data: struct { artifact_id: string } }
	testing.expect(t, json.unmarshal_string(created.body, &art, .JSON, context.temp_allocator) == nil)
	id := art.data.artifact_id
	base := fmt.tprintf("/api/v1/artifacts/%s", id)
	owner := string(x.f.owner)

	// The PATCH caller's (stale) view of the row, taken before the version write.
	stale, found, _ := iface.content_get_artifact(&x.repo, id)
	testing.expect(t, found && stale.content == "version one")
	up := create_artifact_version_handler(&x.ch, wire_cookie_request(x.f, "POST", strings.concatenate({base, "/versions"}), `{"base_version":1,"content":"version two, longer"}`))
	if !testing.expect_value(t, up.status, 201) do return
	used_before := av_storage_used(x, owner)

	// Deterministic race guard: PATCH must not write the payload columns at all
	// (a read-modify-write would carry the stale head into this window).
	testing.expect(t, sqlite.exec(&x.f.conn, `CREATE TEMP TRIGGER patch_writes_no_payload BEFORE UPDATE OF content, size_bytes, sha256, mime, content_type, ext ON main.artifacts BEGIN SELECT RAISE(ABORT, 'PATCH wrote the artifact payload'); END;`))
	patched := patch_artifact_handler(&x.ch, wire_cookie_request(x.f, "PATCH", base, `{"name":"renamed.md","description":"d"}`))
	testing.expect(t, sqlite.exec(&x.f.conn, "DROP TRIGGER temp.patch_writes_no_payload;"))
	if !testing.expectf(t, patched.status == 200, "patch: %d %s", patched.status, patched.body) do return
	testing.expect(t, strings.contains(patched.body, `"name":"renamed.md"`) && strings.contains(patched.body, `"current_version":2`))
	head, _, _ := iface.content_get_artifact(&x.repo, id)
	testing.expect_value(t, head.content, "version two, longer")
	testing.expect_value(t, head.size_bytes, len("version two, longer"))
	testing.expect_value(t, head.current_version, 2)
	testing.expect_value(t, head.name, "renamed.md")
	testing.expect_value(t, av_storage_used(x, owner), used_before)
	// v2 stays readable after it becomes history (its hash was not cleared).
	up3 := create_artifact_version_handler(&x.ch, wire_cookie_request(x.f, "POST", strings.concatenate({base, "/versions"}), `{"base_version":2,"content":"version three"}`))
	testing.expect_value(t, up3.status, 201)
	testing.expect_value(t, artifact_content_handler(&x.ch, av_get(x, strings.concatenate({base, "/content"}), "version=1")).body, "version one")
	testing.expect_value(t, artifact_content_handler(&x.ch, av_get(x, strings.concatenate({base, "/content"}), "version=2")).body, "version two, longer")
	testing.expect_value(t, artifact_content_handler(&x.ch, av_get(x, strings.concatenate({base, "/content"}), "version=3")).body, "version three")
	// PATCH of a missing or foreign artifact is a 404, not an empty error.
	testing.expect_value(t, patch_artifact_handler(&x.ch, wire_cookie_request(x.f, "PATCH", "/api/v1/artifacts/art_missing", `{"name":"x"}`)).status, 404)
}

@(private = "file")
av_storage_used :: proc(x: ^Av_Fixture, owner: string) -> int {
	uimpl: sqlite.Usage_Repo_SQLite
	urepo := sqlite.new_usage_repository(&uimpl, &x.f.conn)
	used, _ := iface.usage_used(&urepo, owner, iface.USAGE_STORAGE_ARTIFACTS)
	return used
}
