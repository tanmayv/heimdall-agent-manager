package main

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"
import iface "odin_test:hub/repository/iface"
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
	recall_topic_record_use(&state.index, "ktop_5:section:1")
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
	defer task_chain_search_index_close(&state.index)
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
		stamp := "2026-07-20T00:00:00Z"
		switch i {
		case 5: conversation, body = "chat_other", "tungsten other conversation"
		case 6: conversation, author, body = "chat_foreign", "foreign_owner", "tungsten foreign owner"
		case 7: body = "tungsten current question"
		case 8: body, stamp = "tungsten future message", "2026-07-23T00:00:00Z"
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
	block := bridge_message_recall(&state, true, owner, "tungsten", "msg_7", "2026-07-22T00:00:00Z", audience, deadline)
	testing.expect(t, strings.has_prefix(block, "Context you may need\n- [topic-section ktop_0:section:1]"))
	testing.expect_value(t, strings.count(block, "\n- "), 5)
	for hidden in ([?]string{"msg_5", "msg_6", "msg_7", "msg_8", "legacy", "Private"}) {
		testing.expect(t, !strings.contains(block, hidden))
	}
	testing.expect_value(t, bridge_message_recall(&state, false, owner, "tungsten", "msg_7", "", audience, deadline), "")
	testing.expect_value(t, bridge_message_recall(&state, true, owner, "tungsten", "msg_7", "", audience, time.tick_now()), "")
	sync.rw_mutex_lock(&state.mutex)
	testing.expect_value(t, bridge_message_recall(&state, true, owner, "tungsten", "msg_7", "", audience, deadline), "")
	sync.rw_mutex_unlock(&state.mutex)
	state.vault_locked = true
	testing.expect_value(t, bridge_message_recall(&state, true, owner, "tungsten", "msg_7", "", audience, deadline), "")
	state.vault_locked = false

	// The PTY read gets its own annotated response. Production keeps the
	// ciphertext body unchanged for the CLI's normal vault-open operation.
	sealed_question, _ := vault.seal_string("tungsten", &kr, context.temp_allocator)
	chat_wire := fmt.tprintf(`{{"data":{{"mode":"inbox_unread",
		"conversation":{{"agent_instance_id":"inst_self","conversation_id":"chat_current"}},
		"recall_scope":{{"project_id":"proj_current","template_id":"tmpl_current","conversation_id":"chat_current"}},
		"messages":[{{"direction":"user_to_agent","message_status":"complete","message_id":"msg_7","body":"%s","created_at":"2026-07-22T00:00:00Z"}}]}}}}`,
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
