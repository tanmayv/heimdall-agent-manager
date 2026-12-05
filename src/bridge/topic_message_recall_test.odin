package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import transport "odin_test:hub/transport/http"
import httpc "odin_test:lib/httpc"
import sqlite "odin_test:hub/repository/sqlite"
import topicvault "odin_test:lib/topicvault"
import vault "odin_test:lib/vault"

recall_topic_fixture :: proc(kr: ^vault.Vault_Keyring, id, slug, title, body: string, pinned := false) -> contracts.Topic_Sealed {
	ta := context.temp_allocator
	header, _ := topicvault.seal_header({key=slug, title=title, pinned=pinned, last_updated="2026-07-20T00:00:00Z"}, kr)
	key, _ := vault.seal_string(slug, kr, ta)
	section, _ := topicvault.seal(contracts.Topic_Section{
		title="Recovery", claims=[]contracts.Topic_Claim{{text=body}},
	}, kr)
	sections := make([]string, 1, ta)
	sections[0] = section
	return {topic_id=id, header=header, sealed_key=key, sections=sections, revision=1}
}

@(test)
topic_recall_bootstrap_keeps_profile_and_index_outside_memory_budget :: proc(t: ^testing.T) {
	state := Task_Chain_Search_State{}
	opened: bool
	state.index, opened = task_chain_search_index_open()
	if !testing.expect(t, opened) do return
	defer task_chain_search_index_close(&state.index)
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	long := strings.repeat("Café notes. ", 210, context.temp_allocator)
	for i in 0..<24 {
		key := fmt.tprintf("ktop_%d", i)
		doc := recall_topic_fixture(&kr, key, fmt.tprintf("topic-%d",i), fmt.tprintf("title-%d",i), "Writer preferences")
		switch i {
		case 0: doc = recall_topic_fixture(&kr,key,"about-the-user","Profile",long)
		case 1: doc = recall_topic_fixture(&kr,key,"pinned","Pinned second","Writer preferences",true)
		case 2: doc = recall_topic_fixture(&kr,key,"actual","Relevant answer","Tungsten WAL workaround")
		case 3: doc.project_id = "proj_private"
		case 4: doc.template_id = "tmpl_private"
		}
		if !testing.expect(t, recall_feed_apply_page(&state.index, {
			next_revision=i64(i+1), documents=[]contracts.Recall_Feed_Document{{
				revision=i64(i+1), operation="upsert", owner_user_id="owner", kind="topic", id=key, topic=doc,
			}},
		}, "owner", &kr)) { return }
	}
	reply := bridge_agent_search_rpc_via("req", `{"query":"ktop_5:section:1","scopes":"topic","limit":1}`,
		{}, "owner", &state, agent_search_test_relay)
	defer delete(reply)
	if !testing.expect(t, strings.contains(reply, "ktop_5:section:1"), reply) do return
	// A simultaneous reader used to prevent the bootstrap from rendering at all.
	sync.rw_mutex_shared_lock(&state.mutex)
	defer sync.rw_mutex_shared_unlock(&state.mutex)
	base := strings.repeat("m", 12000)
	result := bridge_bootstrap_topics(base, "owner", "Tungsten WAL", {}, &state)
	defer delete(result)
	profile_at := strings.index(result, "## About the user")
	index_at := strings.index(result, "## Knowledge topics")
	if !testing.expect(t, profile_at >= 12000 && index_at > profile_at) do return
	testing.expect(t, index_at-profile_at <= RECALL_PROFILE_BYTES)
	testing.expect(t, len(result)-index_at <= RECALL_TOPIC_INDEX_BYTES)
	testing.expect(t, strings.contains(result, "Café notes."))
	testing.expect(t, strings.contains(result, "more topics: ham-ctl topic list"))
	index := result[index_at:]
	pinned := strings.index(index, "Pinned second")
	relevant := strings.index(index, "Relevant answer")
	used := strings.index(index, "title-5")
	testing.expect(t, pinned >= 0 && relevant > pinned && used > relevant)
	testing.expect(t, !strings.contains(index, "ham-ctl topic show ktop_3\x60") && !strings.contains(index, "ham-ctl topic show ktop_4\x60"))
}

@(test)
topic_message_recall_round_trips_sealed_feed_and_fails_open :: proc(t: ^testing.T) {
	conn, opened, _ := sqlite.open(":memory:")
	if !testing.expect(t, opened) do return
	defer sqlite.close(&conn)
	migrated, migration_err := sqlite.run_migrations(&conn)
	if !testing.expect(t, migrated, migration_err.message) do return
	impl: sqlite.Taskchain_Repo_SQLite
	repo := sqlite.new_taskchain_repository(&impl, &conn)
	state := Task_Chain_Search_State{}
	state.index, opened = task_chain_search_index_open()
	if !testing.expect(t, opened) do return
	defer task_chain_search_set_vault_locked(&state, true)
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)

	owner :: "topic_owner"
	room :: "chat_current"
	for sql in ([]string{
		`INSERT INTO chat_conversations(conversation_id,owner_user_id,project_id,created_at,updated_at) VALUES
		('chat_current','topic_owner','proj_current','1','1'),('chat_other','topic_owner','proj_other','1','1'),('chat_foreign','foreign_owner','proj_current','1','1')`,
		`INSERT INTO chat_messages(message_id,conversation_id,owner_user_id,body,created_at)
		VALUES('msg_legacy','chat_current','topic_owner','plain tungsten legacy','2026-07-20T00:00:00Z')`,
	}) {
		if !testing.expect(t, sqlite.exec(&conn, sql)) do return
	}
	for i in 0..<9 {
		conversation := room
		author := owner
		body := fmt.tprintf("tungsten repair step %d", i)
		stamp := "2099-07-20T00:00:00Z"
		switch i {
		case 5: conversation, body = "chat_other", "tungsten other conversation"
		case 6: conversation, author, body = "chat_foreign", "foreign_owner", "tungsten foreign owner"
		case 7: body = "tungsten current question"
		case 8: body, stamp = "tungsten future message", "2099-07-23T00:00:00Z"
		}
		sealed, _ := vault.seal_string(body, &kr, context.temp_allocator)
		if !testing.expect(t, sqlite.exec(&conn, fmt.tprintf(
			`INSERT INTO chat_messages(message_id,conversation_id,owner_user_id,body,created_at)
			VALUES('msg_%d','%s','%s','%s','%s')`, i, conversation, author, sealed, stamp))) { return }
	}
	for i in 0..<3 {
		id := fmt.tprintf("ktop_%d", i)
		project, role, title := "proj_current", "tmpl_current", "Tungsten answer"
		if i == 1 do project, title = "proj_other", "Private project"
		if i == 2 do role, title = "tmpl_other", "Private role"
		row := recall_topic_fixture(&kr, id, fmt.tprintf("topic-%d",i), title, "tungsten is the approved repair")
		row.header, _ = topicvault.seal_header({key=fmt.tprintf("topic-%d",i), title=title, last_updated="2099-07-20T00:00:00Z"}, &kr)
		if !testing.expect(t, sqlite.exec(&conn, fmt.tprintf(
			`INSERT INTO knowledge_topics(topic_id,owner_user_id,project_id,template_id,key_tag,sealed_key,header,sections_json)
			VALUES('%s','%s','%s','%s','tag_%d','%s','%s','["%s"]')`,
			id, owner, project, role, i, row.sealed_key, row.header, row.sections[0]))) { return }
	}

	page, err := iface.taskchain_recall_feed_page(&repo, owner, 0, 50)
	if !testing.expect(t, err.code == .None && len(page.documents) == 12) do return
	legacy, _ := iface.taskchain_recall_feed_page(&repo, owner, 0, 50, false)
	testing.expect_value(t, len(legacy.documents), 0)
	wire, _ := json.marshal(struct {data: contracts.Recall_Feed_Page}{page}, allocator=context.temp_allocator)
	testing.expect(t, !strings.contains(string(wire), "tungsten") && !strings.contains(string(wire), "foreign_owner"))
	decoded, ok := bridge_recall_feed_decode(string(wire))
	if !testing.expect(t, ok && recall_feed_apply_page(&state.index, decoded, owner, &kr)) do return
	audience := Recall_Audience{project_id="proj_current", template_id="tmpl_current", conversation_id=room}
	cite := "ktop_0:section:1"
	reply, _ := bridge_agent_recall_rpc_via("recall", `{"query":"What is the tungsten repair?"}`, owner, &state, audience=audience)
	defer delete(reply)
	top_at := strings.index(reply, cite)
	chat_at := strings.index(reply, "msg_")
	testing.expect(t, top_at >= 0 && chat_at > top_at && !strings.contains(reply, "Private"))
	by_id, _ := bridge_agent_recall_rpc_via("recall", `{"query":"ktop_0:section:1","scopes":"topic"}`, owner, &state, audience=audience)
	defer delete(by_id)
	testing.expect(t, strings.contains(by_id, cite))

	deadline := time.tick_add(time.tick_now(), time.Second)
	block := bridge_message_recall(&state, true, owner, "tungsten", "msg_7", "2099-07-22T00:00:00Z", audience, deadline)
	testing.expect(t, strings.has_prefix(block, "Context you may need\n- [topic-section ktop_0:section:1]"))
	testing.expect_value(t, strings.count(block, "\n- "), RECALL_MESSAGE_ITEMS)
	for hidden in ([?]string{"msg_5", "msg_6", "msg_7", "msg_8", "legacy", "Private"}) {
		testing.expect(t, !strings.contains(block, hidden))
	}
	testing.expect_value(t, bridge_message_recall(&state, false, owner, "tungsten", "msg_7", "", audience, deadline), "")
	testing.expect_value(t, bridge_message_recall(&state, true, owner, "tungsten", "msg_7", "", audience, time.tick_now()), "")
	sync.rw_mutex_lock(&state.mutex)
	testing.expect_value(t, bridge_message_recall(&state, true, owner, "tungsten", "msg_7", "", audience,
		time.tick_add(time.tick_now(), RECALL_MESSAGE_BUDGET)), "")
	sync.rw_mutex_unlock(&state.mutex)
	task_chain_search_set_vault_locked(&state, true)
	testing.expect_value(t, bridge_message_recall(&state, true, owner, "tungsten", "msg_7", "", audience, deadline), "")
	task_chain_search_set_vault_locked(&state, false)
	state.index, opened = task_chain_search_index_open()
	if !testing.expect(t, opened && recall_feed_apply_page(&state.index, decoded, owner, &kr)) do return

	// The PTY read gets its own annotated response. Production keeps the
	// ciphertext body unchanged for the CLI's normal vault-open operation.
	sealed_question, _ := vault.seal_string("tungsten", &kr, context.temp_allocator)
	chat_wire := fmt.tprintf(`{{"data":{{"mode":"inbox_unread",
		"conversation":{{"agent_instance_id":"inst_self","conversation_id":"chat_current"}},
		"recall_scope":{{"project_id":"proj_current","template_id":"tmpl_current","conversation_id":"chat_current"}},
		"messages":[{{"direction":"user_to_agent","message_status":"complete","message_id":"msg_7","body":"%s","created_at":"2099-07-22T00:00:00Z"}}]}}}}`,
		sealed_question)
	enriched := bridge_chat_attach_recall_via(chat_wire, "inst_self", owner, &kr, &state, deadline)
	testing.expect(t, strings.contains(enriched, "context_you_may_need") && strings.contains(enriched, sealed_question) && strings.contains(enriched, cite))
	testing.expect_value(t, bridge_chat_attach_recall_via(chat_wire, "inst_other", owner, &kr, &state, deadline), chat_wire)
	history, _ := strings.replace_all(chat_wire, "inbox_unread", "history", context.temp_allocator)
	testing.expect_value(t, bridge_chat_attach_recall_via(history, "inst_self", owner, &kr, &state, deadline), history)

	if !testing.expect(t, sqlite.exec(&conn, "DELETE FROM knowledge_topics WHERE topic_id='ktop_0';")) do return
	delta, _ := iface.taskchain_recall_feed_page(&repo, owner, decoded.next_revision, 50)
	if !testing.expect(t, recall_feed_apply_page(&state.index, delta, owner, &kr)) do return
	after := bridge_message_recall(&state, true, owner, "tungsten", "msg_7", "", audience, deadline)
	testing.expect(t, strings.contains(after, "[message") && !strings.contains(after, cite))
}

@(test)
topic_bootstrap_uses_usage_before_freshness_for_text_ties :: proc(t: ^testing.T) {
	state := Task_Chain_Search_State{}
	opened: bool
	state.index, opened = task_chain_search_index_open()
	if !testing.expect(t, opened) do return
	defer task_chain_search_index_close(&state.index)
	key := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&key)
	for date, i in ([?]string{"2025-01-01T00:00:00Z", "2026-01-01T00:00:00Z"}) {
		id := fmt.tprintf("ktop_tie%d", i)
		row := recall_topic_fixture(&key, id, "tie", "Same tungsten runbook", "Same tungsten repair")
		row.header, _ = topicvault.seal_header({title="Same tungsten runbook", last_updated=date}, &key)
		if !testing.expect(t, recall_feed_apply_page(&state.index, {
			next_revision=i64(i+1), documents=[]contracts.Recall_Feed_Document{{
				revision=i64(i+1), operation="upsert", owner_user_id="owner", kind="topic", id=id, topic=row,
			}},
		}, "owner", &key)) { return }
	}
	order :: proc(t: ^testing.T, state: ^Task_Chain_Search_State, first, second: string) {
		doc := bridge_bootstrap_topics(strings.clone("Ordinary memories"), "owner", "tungsten repair", {}, state)
		defer delete(doc)
		a, b := strings.index(doc, first), strings.index(doc, second)
		testing.expect(t, a >= 0 && b > a, doc)
	}
	order(t, &state, "ktop_tie1", "ktop_tie0")
	params :: `{"body":"Used ktop_tie0:section:1 in the fix (see ktop_tie0:section:1)."}`
	passthrough :: proc(owned: string) -> string { return owned }
	bridge_report_memory_write_citations("agent.task.comment", params, {status=409,ok=true}, &state, passthrough)
	order(t, &state, "ktop_tie1", "ktop_tie0")
	bridge_report_memory_write_citations("agent.task.comment", params, {status=200,ok=true}, &state, passthrough)
	order(t, &state, "ktop_tie0", "ktop_tie1")
	response := bridge_agent_search_rpc_via("req", `{"query":"ktop_tie1:section:1","scopes":"topic","limit":1}`,
		{}, "owner", &state, agent_search_test_relay)
	defer delete(response)
	testing.expect(t, strings.contains(response, "ktop_tie1:section:1"), response)
	// The duplicate citation was counted once. Search ties the counter, and
	// only then may the fresher of the two identical text matches win.
	order(t, &state, "ktop_tie1", "ktop_tie0")
}

@(test)
topic_bootstrap_cold_renders_sections_from_hub_sqlite :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: transport.Knowledge_CLI_Fixture
	transport.knowledge_cli_fixture_open(&f, t)
	defer transport.knowledge_cli_fixture_close(&f)
	owner := domain.User_ID(f.owner)
	base := f.http.base
	instance :: "inst_topic_bootstrap"
	_, saved, err := iface.agent_save(&base.ag_repo, domain.Agent{
		agent_id="agt_topic_bootstrap", owner_user_id=owner, name="Topic reader", slug="topic-reader",
		template_id=domain.TEMPLATE_EMPTY_ID, state=.Active,
	})
	if !testing.expect(t, saved, err.message) do return
	_, saved, err = iface.agent_save_instance(&base.ag_repo, domain.Agent_Instance{
		agent_instance_id=instance, agent_id="agt_topic_bootstrap", owner_user_id=owner,
		bridge_id=base.bridge_id, runtime_status="running", startup_status="ready",
	})
	if !testing.expect(t, saved, err.message) do return
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	for seed in ([]struct{id, key, title, claim, updated, project: string}{
		{"ktop_profile", "about-the-user", "Profile", "Prefers small reversible releases", "2026-07-21T00:00:00Z", ""},
		{"ktop_old", "rollback", "Recovery plan", "Use the tungsten fallback", "2026-07-19T00:00:00Z", ""},
		{"ktop_new", "checklist", "Release checklist", "Verify the metrics first", "2026-07-22T00:00:00Z", ""},
		{"ktop_hidden", "private-plan", "Other project", "Use the tungsten fallback", "2026-07-23T00:00:00Z", "proj_hidden"},
	}) {
		row := recall_topic_fixture(&kr, seed.id, seed.key, seed.title, seed.claim)
		row.project_id = seed.project
		row.header, _ = topicvault.seal_header({key=seed.key, title=seed.title, last_updated=seed.updated}, &kr)
		tag, _ := topicvault.key_tag(seed.key, row.project_id, "", &kr)
		result := f.http.repo.create_topic(f.http.repo.ctx, owner, row, tag)
		if !testing.expect(t, result.code == .None, result.message) do return
	}

	// Only the network is substituted. The router, instance authentication,
	// scope checks, HTTP codec and SQLite projections are the production ones.
	topic_bootstrap_http_fixture = &f
	defer topic_bootstrap_http_fixture = nil
	load_topics :: proc(index: ^Task_Chain_Search_Index, owner, instance: string) -> bool {
		key := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
		defer vault.keyring_wipe(&key)
		return bridge_bootstrap_topic_load_via(index, owner,
			{agent_instance_id=instance, instance_token=fmt.tprintf("hit_%s", instance)}, &key, topic_bootstrap_http_fetch)
	}
	state: Task_Chain_Search_State
	rendered := bridge_bootstrap_topics(strings.clone("Ordinary memories"), f.owner, "tungsten", {},
		&state, instance=instance, load_topics=load_topics)
	defer recall_feed_destroy_plain(rendered)
	testing.expect(t, strings.contains(rendered, "## About the user\n\n- Prefers small reversible releases"), rendered)
	testing.expect(t, strings.contains(rendered, "Recovery plan | global | 2026-07-19T00:00:00Z | Use the tungsten fallback"), rendered)
	older := strings.index(rendered, "- Recovery plan |")
	newer := strings.index(rendered, "- Release checklist |")
	testing.expect(t, older >= 0 && newer > older, "an older topic matching only in its section must rank above a newer nonmatch")
	testing.expect(t, !strings.contains(rendered, "Other project"), rendered)
}

@(thread_local) topic_bootstrap_http_fixture: ^transport.Knowledge_CLI_Fixture

topic_bootstrap_http_fetch :: proc(req: httpc.Request) -> (httpc.Response, httpc.Error) {
	f := topic_bootstrap_http_fixture
	if req.method != .GET || len(req.query) != 1 do return {}, .Invalid_Body
	headers := [?]contracts.HTTP_Header{
		{name="Authorization", value=fmt.tprintf("Bearer %s", f.http.base.bridge_token)},
		{name="X-Heimdall-Instance-Token"},
	}
	for header in req.headers do if header.name == headers[1].name do headers[1].value = header.value
	response := transport.router_dispatch(&f.router, {
		method=httpc.method_name(req.method), path=fmt.tprintf("/%s", strings.join(req.path, "/", context.temp_allocator)),
		query=fmt.tprintf("%s=%s", req.query[0].name, req.query[0].value),
		headers=headers[:], remote_addr="127.0.0.1:4444",
	})
	return {status=response.status, body=transmute([]byte)strings.clone(response.body)}, .None
}

@(test)
topic_bootstrap_cold_hydrates_pages_and_skips_disappeared_topics :: proc(t: ^testing.T) {
	state := Task_Chain_Search_State{}
	fetch :: proc(req: httpc.Request) -> (httpc.Response, httpc.Error) {
		if req.method != .GET || len(req.path) != 3 || req.path[2] != "knowledge-topics" || len(req.query) != 1 {
			return {}, .Invalid_Body
		}
		assertion := false
		for header in req.headers do if header.name == "X-Heimdall-Instance-Token" && header.value == "test_assertion" do assertion = true
		if !assertion do return {}, .Invalid_Header
		kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
		defer vault.keyring_wipe(&kr)
		profile := recall_topic_fixture(&kr, "ktop_profile", "about-the-user", "Profile", "Writes with a cold vault index")
		reference := recall_topic_fixture(&kr, "ktop_reference", "reference", "Tungsten reference", "Use the new fix")
		if req.query[0].name == "topic_id" {
			row: contracts.Topic_Sealed
			switch req.query[0].value {
			case profile.topic_id: row = profile
			case reference.topic_id: row = reference
			case "ktop_gone": return {status=404}, .None
			case: return {}, .Invalid_Body
			}
			encoded, err := json.marshal(struct{data: contracts.Topic_Sealed}{row})
			return {status=200, body=encoded}, .None if err == nil else .Invalid_Body
		}
		if req.query[0].name != "after_id" do return {}, .Invalid_Body
		profile.sections, reference.sections = nil, nil
		page: contracts.Topic_Page
		switch req.query[0].value {
		case "":
			page.topics = []contracts.Topic_Sealed{{topic_id="ktop_gone"}, profile}
			page.next_id = profile.topic_id
		case profile.topic_id:
			page.topics = []contracts.Topic_Sealed{reference}
		case: return {}, .Invalid_Body
		}
		encoded, err := json.marshal(struct{data: contracts.Topic_Page}{page})
		return {status=200, body=encoded}, .None if err == nil else .Invalid_Body
	}
	load_scoped :: proc(index: ^Task_Chain_Search_Index, owner, instance: string) -> bool {
		if instance != "inst_cold" do return false
		kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
		defer vault.keyring_wipe(&kr)
		return bridge_bootstrap_topic_load_via(index, owner, {agent_instance_id=instance, instance_token="test_assertion"}, &kr, fetch)
	}
	rendered := bridge_bootstrap_topics(strings.clone("Ordinary memories"), "owner", "tungsten", {}, &state, instance="inst_cold", load_topics=load_scoped)
	defer delete(rendered)
	testing.expect(t, strings.contains(rendered, "About the user") && strings.contains(rendered, "cold vault index") &&
		strings.contains(rendered, "Tungsten reference") && !strings.contains(rendered, "ktop_gone"), rendered)
	testing.expect(t, state.index.db == nil, "cold bootstrap must not replace the shared feed")
	state.vault_locked = true
	locked := bridge_bootstrap_topics(strings.clone("Ordinary memories"), "owner", "tungsten", {}, &state, instance="inst_cold", load_topics=load_scoped)
	defer delete(locked)
	testing.expect_value(t, locked, "Ordinary memories")
}

@(test)
topic_bootstrap_publication_drops_only_the_revoked_suffix :: proc(t: ^testing.T) {
	state := Task_Chain_Search_State{vault_generation=7}
	base :: "ordinary memory"
	suffix :: "\n## About the user\nUseful profile"
	file := Bridge_Bootstrap_File{content=base+suffix, topic_bytes=len(suffix), topic_generation=7}
	testing.expect_value(t, bridge_bootstrap_topic_visible(file, &state), base+suffix)
	state.vault_generation = 8
	testing.expect_value(t, bridge_bootstrap_topic_visible(file, &state), base)
	file.topic_generation = 8
	state.vault_locked = true
	testing.expect_value(t, bridge_bootstrap_topic_visible(file, &state), base)
}

@(test)
topic_bootstrap_standalone_recovers_only_a_current_saved_assertion :: proc(t: ^testing.T) {
	ta := context.temp_allocator
	parent, parent_err := os.temp_directory(ta)
	if !testing.expect(t, parent_err == nil) do return
	dir, dir_err := os.make_directory_temp(parent, "ham-kt-standalone-*", ta)
	if !testing.expect(t, dir_err == nil) do return
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/local-tokens.jsonl", dir)
	key := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&key)
	fetch :: proc(req: httpc.Request) -> (httpc.Response, httpc.Error) {
		if req.method != .GET || len(req.path) != 3 || req.path[2] != "knowledge-topics" || len(req.query) != 1 do return {}, .Invalid_Body
		match := false
		for header in req.headers do if header.name == "X-Heimdall-Instance-Token" &&
		   header.value == "hit_inst_saved~fixture_epoch" { match = true }
		if !match do return {}, .Invalid_Header
		kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
		defer vault.keyring_wipe(&kr)
		profile := recall_topic_fixture(&kr, "ktop_profile", "about-the-user", "Profile", "Saved preference")
		topic := recall_topic_fixture(&kr, "ktop_project", "reference", "Scoped runbook", "Scoped answer")
		topic.project_id, topic.template_id = "proj_saved", "tmpl_saved"
		if req.query[0].name == "topic_id" {
			row := profile if req.query[0].value == profile.topic_id else topic
			if row.topic_id != req.query[0].value do return {}, .Invalid_Body
			encoded, err := json.marshal(struct{data: contracts.Topic_Sealed}{row})
			return {status=200, body=encoded}, .None if err == nil else .Invalid_Body
		}
		if req.query[0].name != "after_id" || req.query[0].value != "" do return {}, .Invalid_Body
		profile.sections, topic.sections = nil, nil
		encoded, err := json.marshal(struct{data: contracts.Topic_Page}{{topics=[]contracts.Topic_Sealed{profile, topic}}})
		return {status=200, body=encoded}, .None if err == nil else .Invalid_Body
	}
	active :: `{"token_hash":"sha1:fixture","agent_instance_id":"inst_saved","instance_token":"hit_inst_saved~fixture_epoch","run_count":8,"invalidated_at_unix_ms":0}`
	revoked :: `{"token_hash":"sha1:fixture","agent_instance_id":"inst_saved","instance_token":"hit_inst_saved~fixture_epoch","run_count":8,"invalidated_at_unix_ms":10}`
	fenced := strings.join({active, `{"token_hash":"revoked:inst_saved","agent_instance_id":"inst_saved","instance_token":"","revoked_through":8,"invalidated_at_unix_ms":11}`}, "\n", ta)
	for fixture, i in ([]string{"", active, revoked, fenced}) {
		if fixture != "" {
			if !testing.expect(t, os.write_entire_file_from_string(path, fixture) == nil) do return
		}
		index, opened := task_chain_search_index_open()
		if !testing.expect(t, opened) do return
		defer task_chain_search_index_close(&index)
		// No initialized daemon token records or pre-seeded topics.
		loaded := bridge_bootstrap_topic_load_persisted_via(&index, "owner", "inst_saved", path, &key, fetch)
		suffix := recall_bootstrap_topic_suffix(&index, "owner", "", {project_id="proj_saved", template_id="tmpl_saved"})
		defer delete(suffix)
		testing.expect_value(t, loaded, i == 1)
		if i == 1 {
			testing.expect(t, strings.contains(suffix, "About the user") && strings.contains(suffix, "Saved preference") &&
				strings.contains(suffix, "Scoped runbook"), suffix)
			out_of_scope := recall_bootstrap_topic_suffix(&index, "owner", "", {project_id="proj_other", template_id="tmpl_saved"})
			defer delete(out_of_scope)
			testing.expect(t, !strings.contains(out_of_scope, "Scoped runbook"), out_of_scope)
		} else {
			testing.expect_value(t, suffix, "")
		}
		if fixture != "" {
			data, err := os.read_entire_file(path, ta)
			testing.expect(t, err == nil && string(data) == fixture, "one-shot bootstrap must not rewrite the token store")
		}
	}
}
