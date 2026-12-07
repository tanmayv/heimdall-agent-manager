package main

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:time"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"
import topicvault "odin_test:lib/topicvault"
import vault "odin_test:lib/vault"

bridge_topics_fetch :: proc(rec: Bridge_Local_Agent_Token_Record, fetch: Bridge_Hub_Fetch, query: []httpc.Query_Param, w: ^contracts.Topic_Wire_Write = nil, timeout_ms := httpc.DEFAULT_TIMEOUT_MS, batch_body: []byte = nil) -> Bridge_Local_Relay_Result {
	credential := bridge_credential_snapshot()
	defer delete(credential)
	headers := [?]httpc.Header{httpc.bearer(credential), {name="X-Heimdall-Instance-Token", value=rec.instance_token}}
	req := httpc.Request{
		method=.GET, url=bridge_hub_url(), path={"api", "v1", "knowledge-topics"},
		query=query, headers=headers[:], timeout_ms=timeout_ms,
	}
	if batch_body != nil {
		req.method = .POST
		req.path = {"api", "v1", "knowledge-topics", "batch"}
		req.body = httpc.Json_Body{encoded=batch_body}
	} else if w != nil {
		req.method = .POST
		req.body = httpc.json_body(w^)
	}
	resp, err := fetch(req)
	defer httpc.response_destroy(&resp)
	return bridge_local_relay_result(resp, err)
}

bridge_topic_decode :: proc(body: string, dest: ^$T) -> bool {
	envelope: struct {data: T}
	if json.unmarshal_string(body, &envelope, allocator=context.temp_allocator) != nil do return false
	dest^ = envelope.data
	return true
}

bridge_topic_reply :: proc(request_id: string, v: $T) -> string {
	raw, err := json.marshal(v, allocator=context.temp_allocator)
	if err != nil do return bridge_local_response_error(request_id, "topic_encoding_error", "Could not encode knowledge topic result")
	return bridge_local_response_data(request_id, string(raw))
}

bridge_topic_bad :: proc(request_id, why: string) -> string {
	return bridge_local_response_error(request_id, "topic_bad_request", why)
}

bridge_topic_fail :: proc(request_id: string, relay: Bridge_Local_Relay_Result) -> string {
	if !relay.ok do return bridge_local_relay_failure(request_id, "Knowledge topic relay failed", relay)
	// The server error contains safe generic diagnostics and no decrypted data.
	return bridge_local_response_error(request_id, "hub_error", relay.body)
}

bridge_topic_project_id_valid :: proc(value, prefix: string) -> bool {
	if value == "" do return true
	if len(value) <= len(prefix) || len(value) > 100 || !strings.has_prefix(value, prefix) do return false
	for c in transmute([]u8)value[len(prefix):] {
		if !(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'z') && c != '_' && c != '-' do return false
	}
	return true
}

// The K2 consumer can reuse bridge_topics_fetch and bridge_topic_open. All
// plaintext selection happens after the Hub has fenced the read to this agent.
bridge_topic_rpc :: proc(request_id, method, params: string, rec: Bridge_Local_Agent_Token_Record, fetch: Bridge_Hub_Fetch) -> string {
	kr, loaded := bridge_read_vault_keyring()
	defer vault.keyring_wipe(&kr)
	if !loaded do return bridge_local_response_error(request_id, "vault_locked", "Unlock the Bridge vault to read or write knowledge topics")
	retrieved: string
	generation, _ := bridge_task_chain_search_admission()
	result := bridge_topic_rpc_with_key(request_id, method, params, rec, fetch, &kr, &retrieved)
	if retrieved != "" do bridge_topic_health_capture(.Topic_Retrieved,retrieved,generation)
	return result
}

bridge_topic_rpc_with_key :: proc(request_id, method, params: string, rec: Bridge_Local_Agent_Token_Record, fetch: Bridge_Hub_Fetch, kr: ^vault.Vault_Keyring, retrieved: ^string = nil) -> string {
	if method == "agent.topic.batch" do return bridge_topic_batch_rpc(request_id, params, rec, fetch, kr)
	input: contracts.Topic_Input
	if len(params) > contracts.TOPIC_CONTENT_LIMIT ||
	   json.unmarshal_string(params, &input, allocator=context.temp_allocator) != nil {
		return bridge_topic_bad(request_id, "Invalid knowledge topic parameters")
	}
	if !bridge_topic_project_id_valid(input.project_id, "proj_") ||
	   !bridge_topic_project_id_valid(input.role, "tmpl_") ||
	   (input.after_id != "" && !contracts.topic_id_valid(input.after_id)) ||
	   (input.topic_id != "" && !contracts.topic_id_valid(input.topic_id)) {
		return bridge_topic_bad(request_id, "Invalid knowledge topic routing ID")
	}

	if method == "agent.topic.archive" || method == "agent.topic.unarchive" {
		action := strings.trim_prefix(method, "agent.topic.")
		wire, failure := topicvault.archive_write(action, input, kr)
		if failure != "" do return bridge_topic_bad(request_id, failure)
		relay := bridge_topics_fetch(rec, fetch, nil, &wire)
		defer delete(relay.body)
		if !relay.ok || relay.status != 200 do return bridge_topic_fail(request_id, relay)
		result: contracts.Topic_Write_Result
		if !bridge_topic_decode(relay.body, &result) || result.card_id == "" do return bridge_topic_bad(request_id, "Invalid topic archive proposal from Hub")
		return bridge_topic_reply(request_id, result)
	}
	include := "true" if input.include_archived else ""
	if method == "agent.topic.list" {
		relay := bridge_topics_fetch(rec, fetch, {{"project_id", input.project_id}, {"after_id", input.after_id}, {"include_archived", include}})
		defer delete(relay.body)
		if !relay.ok || relay.status != 200 do return bridge_topic_fail(request_id, relay)
		page: contracts.Topic_Page
		if !bridge_topic_decode(relay.body, &page) do return bridge_topic_bad(request_id, "Invalid topic page from Hub")
		rows := make([]contracts.Topic_View, len(page.topics), context.temp_allocator)
		for row, i in page.topics {
			view, _ := topicvault.open(row, kr)
			rows[i] = view
		}
		return bridge_topic_reply(request_id, contracts.Topic_View_Page{topics=rows, next_id=page.next_id, project_id=page.project_id})
	}

	current: contracts.Topic_View
	w: contracts.Topic_Wire_Write
	creating := method == "agent.topic.create"
	if creating {
		if !contracts.topic_key_valid(input.key) || strings.trim_space(input.title) == "" ||
		   (input.scope != "global" && input.scope != "project") || (input.scope == "global" && input.project_id != "") ||
		   (input.key == "about-the-user" && input.scope != "global") {
			return bridge_topic_bad(request_id, "Creation requires a slug key, a title, and global or project scope. about-the-user is global.")
		}
		w.write.action = "create"
		w.write.project_id = input.project_id
		w.write.template_id = input.role
		if input.scope == "project" && w.write.project_id == "" {
			relay := bridge_topics_fetch(rec, fetch, nil)
			defer delete(relay.body)
			if !relay.ok || relay.status != 200 do return bridge_topic_fail(request_id, relay)
			page: contracts.Topic_Page
			if !bridge_topic_decode(relay.body, &page) do return bridge_topic_bad(request_id, "Invalid knowledge topic page from Hub")
			w.write.project_id = page.project_id
			if page.project_id == "" do return bridge_topic_bad(request_id, "The agent does not have a current project")
		}
		tag, tag_ok := topicvault.key_tag(input.key, w.write.project_id, input.role, kr)
		key_sealed, key_ok := vault.seal_string(input.key,kr,context.temp_allocator)
		if !tag_ok || !key_ok do return bridge_topic_bad(request_id,"Could not derive and seal the knowledge topic key")
		w.write.key_tag = tag
		w.write.sealed_key = key_sealed

		current.header.key = input.key
		current.header.title = input.title
		current.header.pinned = input.pinned
	} else {
		if input.topic_id == "" do return bridge_topic_bad(request_id, "A topic ID is required")
		relay := bridge_topics_fetch(rec, fetch, {{"topic_id", input.topic_id}, {"include_archived", include if method == "agent.topic.show" else ""}})
		defer delete(relay.body)
		if !relay.ok || relay.status != 200 do return bridge_topic_fail(request_id, relay)
		row: contracts.Topic_Sealed
		if !bridge_topic_decode(relay.body, &row) do return bridge_topic_bad(request_id, "Invalid knowledge topic from Hub")
		view, opened := topicvault.open(row, kr)
		if !opened do return bridge_topic_bad(request_id, "Could not open the knowledge topic")
		current = view
		if method == "agent.topic.show" {
			if retrieved != nil && !current.archived do retrieved^ = current.topic_id
			return bridge_topic_reply(request_id, current)
		}
		w.write.topic_id = current.topic_id
		w.write.expected_revision = current.revision
	}

	{
		now := bridge_topic_time()
		sections := input.sections
		if input.content != "" {
			if len(sections) > 0 do return bridge_topic_bad(request_id, "Supply content or structured sections, not both")
			claims := make([]contracts.Topic_Claim, 1, context.temp_allocator)
			claims[0].text = input.content
			sections = make([]contracts.Topic_Section, 1, context.temp_allocator)
			sections[0] = {title="Answer", claims=claims}
		}
		switch method {
		case "agent.topic.create":
		case "agent.topic.append":
			w.write.action = "append"
			stamp, stamp_ok := topicvault.seal(max_topic_timestamp(now,current.header.last_updated),kr)
			if !stamp_ok do return bridge_topic_bad(request_id,"Could not seal topic timestamp")
			w.write.freshness = stamp
			if len(sections) == 0 do return bridge_topic_bad(request_id, "At least one section is required")
		case "agent.topic.edit":
			w.write.action = "replace"
			if input.title != "" {
				if strings.trim_space(input.title)=="" do return bridge_topic_bad(request_id,"Topic title cannot be blank")
				current.header.title = input.title
			}
			if !input.clear_sections && len(input.sections)==0 && input.content=="" do w.write.action = "metadata"
		case "agent.topic.pin":
			w.write.action = "pin"
			current.header.pinned = input.pinned
			sections = nil
		case:
			return bridge_topic_bad(request_id, "Unknown knowledge topic command")
		}
		if w.write.action != "append" {
			current.header.last_updated = max_topic_timestamp(now,current.header.last_updated)
			if input.verify do current.header.last_verified = now
			header, ok := topicvault.seal_header(current.header, kr)
			if !ok do return bridge_topic_bad(request_id, "Could not seal topic header")
			w.write.header = header
		}
		existing := current.sections if w.write.action == "append" else nil
		if topicvault.claims_duplicate(sections, existing) {
			return bridge_topic_bad(request_id, "Two claims in this topic would say the same thing. Merge them into one claim with all of their sources.")
		}
		w.write.sections = make([]string, len(sections), context.temp_allocator)
		for original, i in sections {
			section := original
			if !topicvault.section_valid(section) do return bridge_topic_bad(request_id, "Each section needs a title and claims with valid source references")
			section.last_updated = now
			sealed, ok := topicvault.seal(section, kr)
			if !ok do return bridge_topic_bad(request_id, "Could not seal topic section")
			w.write.sections[i] = sealed
		}
		if w.write.action == "replace" || w.write.action == "metadata" || w.write.action == "pin" {
			description := fmt.tprintf("Review the proposed replacement for %q (%s). It contains %d sections.", current.header.title, current.header.key, len(sections))
			if w.write.action == "metadata" do description = fmt.tprintf("Update the question or verification for %q (%s) without changing its answer.", current.header.title, current.header.key)
			if w.write.action == "pin" do description = fmt.tprintf("Set the always-show pin for %q (%s) to %v.", current.header.title, current.header.key, current.header.pinned)
			sealed, ok := vault.seal_string(description, kr, context.temp_allocator)
			if !ok do return bridge_topic_bad(request_id, "Could not seal topic review text")
			w.review_text = sealed
		}
	}
	relay := bridge_topics_fetch(rec, fetch, nil, &w)
	defer delete(relay.body)
	if !relay.ok || relay.status != 200 do return bridge_topic_fail(request_id, relay)
	return bridge_local_response_data(request_id, relay.body)
}

bridge_topic_time :: proc() -> string {
	return bridge_format_rfc3339_utc_ms(time.to_unix_nanoseconds(time.now()) / 1_000_000)
}

max_topic_timestamp :: proc(a,b: string) -> string {
	return a if a >= b else b
}

Bridge_Topic_Batch_Source :: struct {
	rec: Bridge_Local_Agent_Token_Record,
	fetch: Bridge_Hub_Fetch,
}

bridge_topic_batch_load :: proc(ctx: rawptr, id: string) -> (contracts.Topic_Sealed, string) {
	source := (^Bridge_Topic_Batch_Source)(ctx)
	relay := bridge_topics_fetch(source.rec, source.fetch, {{"topic_id", id}})
	defer delete(relay.body)
	row: contracts.Topic_Sealed
	if !relay.ok || relay.status != 200 do return {}, "could not read the current topic from Hub"
	if !bridge_topic_decode(relay.body, &row) do return {}, "invalid topic from Hub"
	return row, ""
}

bridge_topic_batch_project :: proc(ctx: rawptr) -> (string, string) {
	source := (^Bridge_Topic_Batch_Source)(ctx)
	relay := bridge_topics_fetch(source.rec, source.fetch, nil)
	defer delete(relay.body)
	page: contracts.Topic_Page
	if !relay.ok || relay.status != 200 || !bridge_topic_decode(relay.body, &page) do return "", "could not resolve the current project"
	if page.project_id == "" do return "", "the agent does not have a current project"
	return page.project_id, ""
}

bridge_topic_batch_rpc :: proc(request_id, params: string, rec: Bridge_Local_Agent_Token_Record, fetch: Bridge_Hub_Fetch, kr: ^vault.Vault_Keyring) -> string {
	input: contracts.Topic_Batch_Input
	if !topicvault.batch_input_decode(params, &input) {
		return bridge_topic_bad(request_id, "Invalid knowledge topic batch parameters")
	}
	for entry in input.entries {
		if !bridge_topic_project_id_valid(entry.project_id, "proj_") || !bridge_topic_project_id_valid(entry.role, "tmpl_") {
			return bridge_topic_bad(request_id, "Invalid knowledge topic batch routing ID")
		}
	}
	source := Bridge_Topic_Batch_Source{rec, fetch}
	w, failure := topicvault.batch_write(input, bridge_topic_time(), kr, &source, bridge_topic_batch_load, bridge_topic_batch_project)
	if failure != "" do return bridge_topic_bad(request_id, failure)
	encoded, err := json.marshal(w, allocator=context.temp_allocator)
	if err != nil || len(encoded) > contracts.TOPIC_BATCH_BODY_LIMIT do return bridge_topic_bad(request_id, "Sealed knowledge topic batch exceeds its size limit")
	relay := bridge_topics_fetch(rec, fetch, nil, batch_body=encoded)
	defer delete(relay.body)
	if relay.ok && relay.status != 200 {
		if message := topicvault.batch_error_message(relay.body); message != "" {
			return bridge_local_response_error(request_id, "topic_batch_refused", message)
		}
	}
	if !relay.ok || relay.status != 200 do return bridge_topic_fail(request_id, relay)
	result: contracts.Topic_Batch_Result
	if !bridge_topic_decode(relay.body, &result) || result.card_id == "" do return bridge_topic_bad(request_id, "Invalid topic batch proposal from Hub")
	return bridge_topic_reply(request_id, result)
}
