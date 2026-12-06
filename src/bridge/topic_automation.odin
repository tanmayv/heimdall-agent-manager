package main

import "base:runtime"

import "core:c"
import "core:crypto"
import "core:crypto/hash"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"
import topicvault "odin_test:lib/topicvault"
import vault "odin_test:lib/vault"

// Bridge-generated topics (recurring questions, completion digests, document and
// memory seeds) are off: their deterministic text read as snippet dumps and the
// recurrence detector clustered task briefs and hiccup boilerplate as questions.
// Agents and the topic maintainer create topics instead. Health updates, file
// refreshes and drafts for empty agent-created topics still run.
// Build with -define:HAM_TOPIC_AUTO_CREATE=true to restore.
TOPIC_AUTO_CREATE :: #config(HAM_TOPIC_AUTO_CREATE, false)

Topic_Automation :: struct {
	owner, project, root, credential: string,
	generation: i64,
	now: time.Time,
	kr: ^vault.Vault_Keyring,
	fetch: Bridge_Hub_Fetch,
}

topic_automation_snapshot_ok :: proc(env: ^Topic_Automation) -> bool {
	gen, open := bridge_task_chain_search_admission()
	return open && gen == env.generation
}

topic_automation_http :: proc(env: ^Topic_Automation, query: []httpc.Query_Param,
	input: ^contracts.Topic_Automation_Request = nil) -> Bridge_Local_Relay_Result {
	if !topic_automation_snapshot_ok(env) do return {}
	req := httpc.Request{method=.GET, url=bridge_hub_url(), path={"api","v1","bridge","knowledge-enrichment"},
		headers={httpc.bearer(env.credential)}, query=query, timeout_ms=5000}
	if input != nil {
		req.method = .POST
		req.body = httpc.json_body(input^)
	}
	resp, err := env.fetch(req)
	defer httpc.response_destroy(&resp)
	return bridge_local_relay_result(resp, err)
}

topic_automation_list :: proc(env: ^Topic_Automation) -> ([]contracts.Topic_View, bool) {
	views := make([dynamic]contracts.Topic_View, context.temp_allocator)
	cursor := ""
	for {
		relay := topic_automation_http(env, {{"after_id",cursor}})
		defer delete(relay.body)
		page: contracts.Topic_Page
		if !relay.ok || relay.status != 200 || !bridge_topic_decode(relay.body,&page) ||
		   page.project_id == "" || (env.project != "" && env.project != page.project_id) { return nil,false }
		env.project = page.project_id
		topic_query_pilot_set(env.project,env.generation,env.now)
		for row in page.topics {
			if row.template_id != "" || (row.project_id != "" && row.project_id != env.project) do return nil,false
			relay_detail := topic_automation_http(env, {{"topic_id",row.topic_id}})
			defer delete(relay_detail.body)
			detail: contracts.Topic_Sealed
			if !relay_detail.ok || relay_detail.status != 200 || !bridge_topic_decode(relay_detail.body,&detail) ||
			   detail.topic_id != row.topic_id || detail.project_id != row.project_id || detail.template_id != "" { return nil,false }
			view, _ := topicvault.open(detail,env.kr)
			append(&views,view)
		}
		if page.next_id == "" do return views[:],true
		if page.next_id <= cursor do return nil,false
		cursor = page.next_id
	}
}

topic_automation_by_key :: proc(views: []contracts.Topic_View, project,key: string) -> (contracts.Topic_View, bool) {
	for topic in views {
		if !topic.locked && topic.template_id == "" && topic.project_id == project && topic.header.key == key do return topic,true
	}
	return {},false
}

topic_automation_proposal_tag :: proc(plan: Topic_Plan, kr: ^vault.Vault_Keyring) -> (string,bool) {
	wire, err := json.marshal(plan.sections, allocator=context.temp_allocator)
	if err != nil do return "",false
	defer crypto.zero_explicit(raw_data(wire),len(wire))
	digest: [32]byte
	hash.hash_bytes_to_buffer(.SHA256,wire,digest[:])
	// Keyed, revision-bound idempotency. A rejected card is not recreated on
	// every sweep and a legitimately different replacement remains reviewable.
	return topicvault.key_tag(string(vault.hex_encode_lower(digest[:],context.temp_allocator)),
		fmt.tprintf("%s/%d",plan.topic.topic_id,plan.topic.revision),"automation-proposal",kr)
}

topic_automation_encode :: proc(env: ^Topic_Automation, plan: Topic_Plan) -> (contracts.Topic_Automation_Request,bool) {
	if plan.kind == .None || (plan.project != "" && plan.project != env.project) ||
	   (plan.kind != .Create && (plan.topic.locked || plan.topic.template_id != "" ||
	    plan.topic.project_id != plan.project || plan.topic.topic_id == "")) { return {},false }
	stamp := bridge_format_rfc3339_utc_ms(time.to_unix_nanoseconds(env.now)/1_000_000)
	out := contracts.Topic_Automation_Request{project_id=env.project}
	w := &out.write
	header := plan.topic.header
	switch plan.kind {
	case .None: return {},false
	case .Create:
		if !contracts.topic_key_valid(plan.key) || strings.trim_space(plan.title) == "" ||
		   (plan.project == "" && plan.key != "about-the-user") { return {},false }
		w.action,w.project_id = "create",plan.project
		tag, tagged := topicvault.key_tag(plan.key,plan.project,"",env.kr)
		key, sealed := vault.seal_string(plan.key,env.kr,context.temp_allocator)
		if !tagged || !sealed do return {},false
		w.key_tag,w.sealed_key = tag,key
		header.title = plan.title
	case .Append:
		if len(plan.sections) == 0 do return {},false
		w.action,w.topic_id,w.expected_revision = "append",plan.topic.topic_id,plan.topic.revision
		freshness, sealed := topicvault.seal(max_topic_timestamp(stamp,header.last_updated),env.kr)
		if !sealed do return {},false
		w.freshness = freshness
	case .Replace:
		if plan.topic.unreadable_sections > 0 do return {},false
		w.action,w.topic_id,w.expected_revision = "replace",plan.topic.topic_id,plan.topic.revision
		tag, tagged := topic_automation_proposal_tag(plan,env.kr)
		explanation := fmt.tprintf("Review sourced changes to %q. Accept only if the updated claims reflect the evidence.",header.title)
		review, sealed := vault.seal_string(explanation,env.kr,context.temp_allocator)
		defer crypto.zero_explicit(raw_data(explanation),len(explanation))
		if !tagged || !sealed do return {},false
		out.proposal_tag,out.review_text = tag,review
	}
	if plan.kind != .Append {
		header.last_updated = max_topic_timestamp(stamp,header.last_updated)
		if plan.verified do header.last_verified = stamp
		sealed, ok := topicvault.seal_header(header,env.kr)
		if !ok do return {},false
		w.header = sealed
	}
	w.sections = make([]string,len(plan.sections),context.temp_allocator)
	for original,i in plan.sections {
		section := original
		if !topicvault.section_valid(section) do return {},false
		if section.last_updated == "" do section.last_updated = stamp
		sealed, ok := topicvault.seal(section,env.kr)
		if !ok do return {},false
		w.sections[i] = sealed
	}
	return out,true
}

topic_automation_allows :: proc(plan: Topic_Plan, auto_create := TOPIC_AUTO_CREATE) -> bool {
	return plan.kind != .Create || auto_create
}

topic_automation_publish :: proc(env: ^Topic_Automation, plan: Topic_Plan) -> bool {
	// A refused creation is not a failure: the sweep must not retry it.
	if plan.kind == .None || !topic_automation_allows(plan) do return true
	input, sealed := topic_automation_encode(env,plan)
	if !sealed do return false
	relay := topic_automation_http(env,nil,&input)
	defer delete(relay.body)
	return relay.ok && (relay.status == 200 || relay.status == 409)
}

topic_scoped_draft :: proc(env: ^Topic_Automation, query: string, state_arg: ^Task_Chain_Search_State = nil) -> (contracts.Topic_Section,bool) {
	if !recall_query_input_valid(query) do return {},false
	state := state_arg if state_arg != nil else &bridge_task_chain_search_state
	sync.rw_mutex_shared_lock(&state.mutex)
	defer sync.rw_mutex_shared_unlock(&state.mutex)
	if state.vault_locked || state.vault_generation != env.generation || !state.index.recall_ready do return {},false
	hits, ok := recall_hybrid_query(&state.index,query,{owner=env.owner,projects=env.project,
		kinds="decision,handoff,task",raw_excerpt=true},12,{},env.now,{project=env.project},sentence=true)
	defer task_chain_search_hits_destroy(hits)
	if !ok do return {},false
	claims := make([dynamic]contracts.Topic_Claim,context.temp_allocator)
	seen := make(map[string]bool,context.temp_allocator)
	for hit in hits {
		text := strings.trim_space(hit.description_snippet)
		if hit.project_id != env.project || hit.id == "" || len(text) < 24 || text == query || seen[text] ||
		   !prompt_recall_plain(text) || (topic_similarity(hit.title,query) == .None && topic_similarity(text,query) == .None && hit.score < 0.018) { continue }
		kind := "decision" if hit.kind == "decision" else "task"
		id := hit.id if hit.kind == "decision" else hit.task_id
		if id == "" do continue
		seen[text] = true
		append(&claims,topic_claim(strings.clone(text,context.temp_allocator),{kind,strings.clone(id,context.temp_allocator)}))
		if len(claims) == 3 do break
	}
	return {title="Draft from prior work",claims=claims[:]},len(claims)>0
}

topic_file_relative :: proc(path: string) -> bool {
	if path == "" || len(path) > 384 || strings.contains(path,"\\") || strings.contains(path,":") || strings.contains(path,"\x00") do return false
	for part in strings.split(path,"/",context.temp_allocator) {
		if part == "" || part == "." || part == ".." || strings.has_prefix(part,".") do return false
	}
	return true
}

Topic_File_Status :: enum { Unknown, Missing, Present }
when ODIN_OS == .Windows {
	// The current pilot checkout is POSIX-only. Do not fall back to a
	// path-based check/open pair on a platform without this bound reader.
	topic_read_bound_file :: proc(root, relative: string, bytes: []byte) -> (int,time.Time,Topic_File_Status) {
		return 0,{},.Unknown
	}
}

topic_file_snapshot :: proc(root, relative: string) -> (string,time.Time,Topic_File_Status) {
	if !topic_file_relative(relative) do return "",{},.Unknown
	bytes: [4096]byte
	defer crypto.zero_explicit(raw_data(bytes[:]),len(bytes))
	n,modified,status := topic_read_bound_file(root,relative,bytes[:])
	if status != .Present || n == 0 do return "",modified,status
	text := recall_completion_clip(strings.trim_space(string(bytes[:n])),900)
	if !prompt_recall_plain(text) || strings.contains(text,"\x00") do text = ""
	return strings.clone(text,context.temp_allocator),modified,.Present
}

topic_automation_file_plan :: proc(topic: contracts.Topic_View, root: string) -> (bool,Topic_Plan) {
	if topic.locked || topic.project_id == "" do return false,{}
	stale := false
	updated := make([dynamic]contracts.Topic_Section,context.temp_allocator)
	for section in topic.sections {
		claims := make([dynamic]contracts.Topic_Claim,context.temp_allocator)
		changed := false
		for claim in section.claims {
			new_claim := claim
			remove := false
			for ref in claim.sources {
				if ref.kind != "file" do continue
				text,modified,status := topic_file_snapshot(root,ref.id)
				if status == .Unknown || (status == .Present && !topic_needs_refresh(topic.header.last_verified,modified)) do continue
				stale = true
				// Multiple-source claims need human synthesis. Preserve them;
				// the status still tells the owner what needs review.
				if len(claim.sources) != 1 do continue
				if status == .Missing {
					remove = true
					changed = true
				} else if text != "" && text != claim.text {
					new_claim.text = text
					changed = true
				}
			}
			if !remove do append(&claims,new_claim)
		}
		if len(claims) > 0 do append(&updated,contracts.Topic_Section{section.title,claims[:],"" if changed else section.last_updated})
	}
	if !stale || topic.unreadable_sections > 0 do return stale,{}
	return stale,{kind=.Replace,project=topic.project_id,topic=topic,sections=updated[:],verified=true}
}

topic_automation_health :: proc(env: ^Topic_Automation, topic: contracts.Topic_View, health: contracts.Topic_Health) {
	if topic.locked || health == topic.health do return
	sealed, ok := topicvault.seal(health,env.kr)
	if !ok do return
	request := contracts.Topic_Automation_Request{project_id=env.project,sealed_health=sealed,
		write={action="health",topic_id=topic.topic_id,expected_revision=topic.revision}}
	relay := topic_automation_http(env,nil,&request)
	delete(relay.body)
}

topic_automation_seed_doc :: proc(root,project,path: string, topics: []contracts.Topic_View) -> Topic_Plan {
	key := topic_key_for("doc-",path)
	if _, exists := topic_automation_by_key(topics,project,key); exists do return {}
	text,_,status := topic_file_snapshot(root,path)
	if status != .Present || text == "" do return {}
	title := fmt.tprintf("What does %s cover?",path)
	sections := slice.clone([]contracts.Topic_Section{topic_section("Seed from project documentation",text,{"file",path})},context.temp_allocator)
	return {kind=.Create,project=project,key=key,title=title,verified=true,sections=sections}
}

topic_automation_seeds :: proc(env: ^Topic_Automation, topics: []contracts.Topic_View) {
	for path in TOPIC_SEED_DOCS do _ = topic_automation_publish(env,topic_automation_seed_doc(env.root,env.project,path,topics))
	cursor := ""
	for topic_automation_snapshot_ok(env) {
		relay := topic_automation_http(env,{{"seed_memories","true"},{"after_memory",cursor}})
		defer delete(relay.body)
		page: contracts.Topic_Automation_Memories
		if !relay.ok || relay.status != 200 || !bridge_topic_decode(relay.body,&page) do return
		for row in page.rows {
			_ = topic_automation_publish(env,topic_automation_seed_memory(env,topics,row))
		}
		if page.next_id == "" || page.next_id <= cursor do return
		cursor = page.next_id
	}
}

topic_automation_seed_memory :: proc(env: ^Topic_Automation, topics: []contracts.Topic_View,
	row: contracts.Topic_Automation_Memory) -> Topic_Plan {
	key := topic_key_for("seed-",row.id)
	if _, exists := topic_automation_by_key(topics,env.project,key); exists do return {}
	text,opened := bridge_decrypt_vault_token(row.body,env.kr)
	defer recall_feed_destroy_plain(text)
	if !opened || !topic_evidence_valid({text=text,source={"memory",row.id}}) do return {}
	title := ""
	if row.title != "" {
		title, opened = bridge_decrypt_vault_token(row.title,env.kr)
		if !opened || !prompt_recall_plain(title) do return {}
	}
	defer recall_feed_destroy_plain(title)
	heading := "Project memory" if strings.trim_space(title) == "" else strings.clone(recall_completion_clip(title,120),context.temp_allocator)
	excerpt := strings.clone(recall_completion_clip(text,700),context.temp_allocator)
	sections := slice.clone([]contracts.Topic_Section{topic_section("Seed from active memory",excerpt,{"memory",row.id})},context.temp_allocator)
	return {kind=.Create,project=env.project,key=key,title=heading,sections=sections}
}

topic_automation_digests :: proc(env: ^Topic_Automation, topics: []contracts.Topic_View, after: ^i64) {
	relay := topic_automation_http(env,{{"after_digest",fmt.tprintf("%d",after^)}})
	defer delete(relay.body)
	page: contracts.Topic_Automation_Digests
	if !relay.ok || relay.status != 200 || !bridge_topic_decode(relay.body,&page) do return
	for row in page.rows {
		if row.completion_id <= after^ do break
		after^ = row.completion_id
		digest, opened := bridge_decrypt_vault_token(row.digest,env.kr)
		defer recall_feed_destroy_plain(digest)
		if !opened do continue
		title, title_ok := bridge_decrypt_vault_token(row.title,env.kr)
		defer recall_feed_destroy_plain(title)
		if !title_ok do continue
		_ = topic_automation_publish(env,topic_automation_digest_plan(env.project,topics,row.chain_id,row.completion_id,title,digest,row.completed_at))
	}
	if len(page.rows) < 16 do after^ = 0
}

Topic_Digest_Anchor :: struct {
	topic: contracts.Topic_View,
	section, claim, ref: int,
	completion: i64,
}

topic_automation_digest_anchor :: proc(topics: []contracts.Topic_View, project, chain, label: string) -> Topic_Digest_Anchor {
	anchor: Topic_Digest_Anchor
	for topic in topics {
		if topic.locked || topic.project_id != project || topic.template_id != "" do continue
		for section, si in topic.sections {
			if section.title != label do continue
			for claim, ci in section.claims {
				for ref, ri in claim.sources {
					if ref.kind != "chain" || len(ref.id) <= len(chain) || ref.id[len(chain)] != '#' ||
					   !strings.has_prefix(ref.id,chain) { continue }
					id, parsed := strconv.parse_i64(ref.id[len(chain)+1:],10)
					if !parsed || id <= 0 do continue
					if id > anchor.completion || (id == anchor.completion && topic.topic_id < anchor.topic.topic_id) {
						anchor = {topic,si,ci,ri,id}
					}
				}
			}
		}
	}
	return anchor
}

topic_automation_digest_plan :: proc(project: string, topics: []contracts.Topic_View, chain: string,
	completion: i64, title, digest, completed_at: string) -> Topic_Plan {
	if project == "" || !strings.has_prefix(chain,"chain_") || completion <= 0 ||
	   !strings.has_prefix(digest,"Outcome — completed") || !prompt_recall_plain(digest) { return {} }
	text := recall_completion_clip(digest,900)
	source := contracts.Topic_Source{"chain",fmt.tprintf("%s#%d",chain,completion)}
	label := fmt.tprintf("Completion evidence · %s",chain)
	// The chain title may have changed. Require the generated section identity
	// and an exact chain citation: ordinary claims can cite the same completion.
	anchor := topic_automation_digest_anchor(topics,project,chain,label)
	if anchor.completion > 0 {
		topic := anchor.topic
		if completion <= anchor.completion || topic.unreadable_sections != 0 do return {}
		original := topic.sections[anchor.section]
		// Equal excerpts still need approval to advance the cited completion.
		sections := slice.clone(topic.sections,context.temp_allocator)
		claims := slice.clone(original.claims,context.temp_allocator)
		refs := slice.clone(claims[anchor.claim].sources,context.temp_allocator)
		refs[anchor.ref] = source
		claims[anchor.claim] = {text=text,sources=refs}
		sections[anchor.section] = {title=original.title,claims=claims,last_updated=completed_at}
		return {kind=.Replace,project=project,topic=topic,sections=sections}
	}
	if strings.trim_space(title)=="" || !prompt_recall_plain(title) do return {}
	key := topic_key_for("completion-",title)
	existing, found := topic_automation_by_key(topics,project,key)
	if !found {
		for topic in topics {
			if topic.project_id == project && !topic.locked && topic.template_id == "" &&
			   topic_similarity(title,topic.header.title) != .None { existing,found=topic,true; break }
		}
	}
	if found do return topic_origin_plan(existing,label,text,source,completed_at)
	if key == "completion" do return {}
	section := topic_section(label,text,source)
	section.last_updated = completed_at
	return {kind=.Create,project=project,key=key,title=recall_completion_clip(title,160),
		sections=slice.clone([]contracts.Topic_Section{section},context.temp_allocator)}
}

topic_automation_chat_plan :: proc(env: ^Topic_Automation, wire: Topic_Chat_Statement,
	topics: []contracts.Topic_View, seen: ^map[[2]string]bool = nil,
	key_allocator: runtime.Allocator = context.temp_allocator) -> Topic_Plan {
	statement := topic_chat_statement(wire,env.owner,env.project)
	if statement.subject == "" do return {}
	key := "about-the-user" if statement.personal else topic_key_for("project-",statement.subject)
	project := "" if statement.personal else env.project
	if seen != nil {
		canonical := strings.clone(strings.to_lower(statement.subject,context.temp_allocator),key_allocator)
		slot := [2]string{project,canonical}
		if seen^[slot] {
			crypto.zero_explicit(raw_data(canonical),len(canonical))
			return {}
		}
		// Own the normalized key. wire.text is wiped after each record.
		seen^[slot] = true
	}
	topic, found := topic_automation_by_key(topics,project,key)
	observed := bridge_format_rfc3339_utc_ms(wire.at_ns/1_000_000) if wire.at_ns > 0 else ""
	if found do return topic_origin_plan(topic,statement.subject,statement.value,statement.evidence.source,observed)
	title := "What should agents know about the user?" if statement.personal else statement.subject
	sections := slice.clone([]contracts.Topic_Section{topic_section(statement.subject,statement.value,
		statement.evidence.source)},context.temp_allocator)
	sections[0].last_updated = observed
	return {kind=.Create,project=project,key=key,title=title,sections=sections}
}

topic_automation_recent_work :: proc(env: ^Topic_Automation) -> []Topic_Evidence {
	state := &bridge_task_chain_search_state
	sync.rw_mutex_shared_lock(&state.mutex)
	defer sync.rw_mutex_shared_unlock(&state.mutex)
	if state.vault_locked || state.vault_generation != env.generation || !state.index.recall_ready do return nil
	sql: cstring = `SELECT d.kind,d.id,d.task_id,d.title,d.description,d.updated_at,
		d.event_id FROM task_chain_search_docs d
		LEFT JOIN task_chain_search_docs c ON c.kind='task-chain' AND c.id=d.chain_id
		WHERE d.owner_user_id=? AND COALESCE(NULLIF(c.project_id,''),d.project_id)=?
		AND d.kind IN ('task','hiccup') AND datetime(d.updated_at)>=datetime(?)
		ORDER BY d.updated_at DESC,d.rowid DESC;`
	stmt: Task_Chain_Search_Stmt
	if sqlite3_prepare_v2(state.index.db,sql,-1,&stmt,nil) != TASK_CHAIN_SEARCH_SQLITE_OK do return nil
	defer sqlite3_finalize(stmt)
	start := bridge_format_rfc3339_utc_ms(time.to_unix_nanoseconds(time.time_add(env.now,-TOPIC_QUERY_WINDOW))/1_000_000)
	if !task_chain_search_bind_text(stmt,1,env.owner) || !task_chain_search_bind_text(stmt,2,env.project) ||
	   !task_chain_search_bind_text(stmt,3,start) { return nil }
	out := make([dynamic]Topic_Evidence,context.temp_allocator)
	for sqlite3_step(stmt) == TASK_CHAIN_SEARCH_SQLITE_ROW {
		hiccup := recall_borrow_column(stmt,0) == "hiccup"
		id := recall_borrow_column(stmt,1)
		task := recall_borrow_column(stmt,2)
		if task == "" do task = id
		if task == "" do continue
		text := recall_borrow_column(stmt,3)
		detail := recall_borrow_column(stmt,4)
		if hiccup || text == "" do text = detail
		else if detail != "" do text = strings.concatenate({text," ",detail},context.temp_allocator)
		stamp := recall_borrow_column(stmt,5)
		at, parsed := time.rfc3339_to_time_utc(stamp)
		if parsed != len(stamp) || parsed == 0 || time.diff(at,env.now) > TOPIC_QUERY_WINDOW do continue
		if !prompt_recall_plain(text) || strings.trim_space(text) == "" do continue
		task_id := strings.clone(task,context.temp_allocator)
		append(&out,Topic_Evidence{project=env.project,task=task_id,
			text=strings.clone(recall_completion_clip(text,480),context.temp_allocator),
			source={"task",task_id},at_ns=time.to_unix_nanoseconds(at)})
	}
	return out[:]
}

topic_automation_embed :: proc(env: ^Topic_Automation, inputs: []string, vectors: []Recall_Query_Vector) {
	if len(inputs) == 0 || len(inputs) != len(vectors) do return
	dir := bridge_embedding_dir()
	cfg,model,_ := contracts.bridge_embedding_selection(bridge_embedding_config(dir))
	if model.id == "" || model.dims <= 0 || cfg.idle_only && !bridge_auto_update_quiet() do return
	if !sync.mutex_try_lock(&bridge_embedding_mu) do return
	defer sync.mutex_unlock(&bridge_embedding_mu)
	admission := bridge_embedding_admit(&bridge_embedding_vault_gate)
	if admission.epoch == 0 do return
	// Enrichment never starts a model download. The existing embedding
	// worker owns preparation. Fall back to lexical when it isn't ready.
	weights := bridge_app_join(dir,"/",model.sha256,".gguf")
	if bridge_embedding_runtime.model.id != model.id || !os.exists(weights) do return
	// Resolve (and, once per binary, handshake) outside the vault gate.
	backend := bridge_embedding_backend_path(dir)
	if backend == "" do return
	i := 0
	for i < len(inputs) {
		if !topic_automation_snapshot_ok(env) do return
		batch: Recall_Embedding_Batch
		defer crypto.zero_explicit(&batch.data,size_of(batch.data))
		start := i
		for i < len(inputs) && batch.count < recall_model_batch_rows(model) {
			if !recall_batch_push(&batch,i64(i),0,recall_completion_clip(inputs[i],RECALL_DOCUMENT_BYTES)) do break
			i += 1
		}
		if i == start do return
		if !bridge_embedding_background_enter(&bridge_embedding_vault_gate) do return
		if admission.generation != bridge_embedding_vault_gate.generation ||
		   cfg != bridge_embedding_config(dir) {
			sync.mutex_unlock(&bridge_embedding_vault_gate.mu)
			return
		}
		// Recurrence vectors are ephemeral. Do not retain a second cache of
		// query-derived data beyond the query log's retention boundary.
		result, embedded := bridge_embedding_run_batch(backend,weights,model,&batch)
		sync.mutex_unlock(&bridge_embedding_vault_gate.mu)
		defer if len(result) > 0 {
			crypto.zero_explicit(raw_data(result),len(result))
			delete(result)
		}
		if !embedded do return
		stride := 1+model.dims*size_of(f32)
		for row in batch.rows[:batch.count] {
			if row.encoded_at < 0 do continue
			offset := row.encoded_at*stride
			if result[offset] != 1 do continue
			vector := make([]f32,model.dims,context.temp_allocator)
			copy(transmute([]byte)vector,transmute([]byte)result[offset+1:offset+stride])
			vectors[int(row.rowid)] = {vector,model.sha256}
		}
	}
}

topic_automation_recurrence_vectors :: proc(env: ^Topic_Automation, rows: []Topic_Evidence, covers: []Topic_Coverage,
	embed: proc(^Topic_Automation,[]string,[]Recall_Query_Vector) = topic_automation_embed) -> []Recall_Query_Vector {
	inputs := make([]string,len(rows)+len(covers),context.temp_allocator)
	for row,i in rows do inputs[i] = row.text
	for entry,i in covers do inputs[len(rows)+i] = entry.text
	vectors := make([]Recall_Query_Vector,len(inputs),context.temp_allocator)
	embed(env,inputs,vectors)
	for &row,i in rows do row.vector = vectors[i]
	for &entry,i in covers do entry.vector = vectors[len(rows)+i]
	return vectors
}

topic_automation_sweep :: proc(env: ^Topic_Automation, after: ^i64) -> bool {
	topics, fetched := topic_automation_list(env)
	if !fetched do return false
	rows, log_ok := topic_query_log_scan(topic_query_log_dir(),env.now,env.kr,TOPIC_QUERY_RETENTION)
	defer topic_query_observations_wipe(rows)
	if !log_ok do return false
	work := topic_automation_recent_work(env)
	evidence := make([dynamic]Topic_Evidence,0,len(work)+len(rows),context.temp_allocator)
	append(&evidence,..work)
	append(&evidence,..topic_automation_chat(env,topics))
	usage := make(map[string]contracts.Topic_Health,context.temp_allocator)
	for row in rows {
		switch row.kind {
		case .Topic_Retrieved,.Topic_Cited:
			health := usage[row.query]
			health.retrieved |= row.kind == .Topic_Retrieved
			health.cited |= row.kind == .Topic_Cited
			usage[row.query] = health
		case .Recall,.Prior_Work,.Message_Time:
			item := topic_query_evidence(row,env.project)
			if topic_evidence_valid(item) && time.to_unix_nanoseconds(env.now)-item.at_ns <= i64(TOPIC_QUERY_WINDOW) do append(&evidence,item)
		}
	}
	for topic in topics {
		if !topic_automation_snapshot_ok(env) do return false
		health := topic.health
		observed := usage[topic.topic_id]
		health.retrieved |= observed.retrieved
		health.cited |= observed.cited
		health.retrieved_never_cited = health.retrieved && !health.cited
		stale, plan := topic_automation_file_plan(topic, env.root)
		health.possibly_stale = stale
		topic_automation_health(env,topic,health)
		if plan.kind != .None {
			_ = topic_automation_publish(env,plan)
		} else if !topic.locked && topic.project_id == env.project && topic.unreadable_sections == 0 && len(topic.sections) == 0 {
			if draft, found := topic_scoped_draft(env,topic.header.title); found {
				_ = topic_automation_publish(env,{kind=.Append,project=env.project,topic=topic,sections={draft}})
			}
		}
	}
	if !TOPIC_AUTO_CREATE do return true
	unique := topic_recurrence_unique(evidence[:])
	covers := topic_coverage_collect(topics)
	vectors := topic_automation_recurrence_vectors(env,unique,covers)
	defer for v in vectors do if len(v.values) != 0 do crypto.zero_explicit(raw_data(v.values),len(v.values)*size_of(f32))
	for plan in topic_recurrence(unique,covers,env.now) {
		if !topic_automation_snapshot_ok(env) do return false
		write := plan
		if draft, found := topic_scoped_draft(env,plan.title); found {
			write.sections = slice.clone([]contracts.Topic_Section{draft,plan.sections[0]},context.temp_allocator)
		}
		_ = topic_automation_publish(env,write)
	}
	topic_automation_seeds(env,topics)
	topic_automation_digests(env,topics,after)
	return true
}

// Runs from the serialized recall refresh. Retention still runs without a
// vault key. The project-specific sweep is throttled and has no live user I/O.
bridge_topic_automation_tick :: proc(kr: ^vault.Vault_Keyring = nil, generation: i64 = 0) {
	@(static) next_prune_ns, next_sweep_ns, after: i64
	now := time.now()
	ns := time.to_unix_nanoseconds(now)
	if (kr == nil && ns < next_prune_ns) || (kr != nil && ns < next_sweep_ns) do return
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil do return
	defer virtual.arena_destroy(&scratch)
	context.temp_allocator = virtual.arena_allocator(&scratch)
	if kr == nil {
		_, ok := topic_query_log_scan(topic_query_log_dir(),now)
		next_prune_ns = ns+i64(time.Hour if ok else time.Minute)
		return
	}
	next_sweep_ns = ns+i64(time.Hour)
	if !os.exists(TOPIC_AUTOMATION_ROOT) do return
	owner := bridge_enrolled_owner_user_id(bridge_config.daemon_id)
	credential := bridge_credential_snapshot()
	defer delete(credential)
	if owner == "" || credential == "" do return
	env := Topic_Automation{owner=owner,root=TOPIC_AUTOMATION_ROOT,credential=credential,
		generation=generation,now=now,kr=kr,fetch=bridge_hub_http_send}
	if !topic_automation_sweep(&env,&after) do next_sweep_ns = ns+i64(time.Minute)
}

topic_open_chat_source :: proc(row: contracts.Topic_Automation_Chat_Row, env: ^Topic_Automation) -> (Topic_Chat_Statement,bool) {
	eligible := (row.project_binding == "pilot" && row.project_id == env.project && env.project != "") ||
		(row.project_binding == "unbound" && row.project_id == "")
	if !eligible || row.owner_user_id != env.owner || row.direction != "user_to_agent" || row.conversation_id == "" ||
	   row.message_id == "" || len(row.body) > 8192 { return {},false }
	at, parsed := time.rfc3339_to_time_utc(row.created_at)
	if parsed == 0 || parsed != len(row.created_at) || time.diff(at,env.now) < 0 do return {},false
	clear, opened := vault.open(row.body,env.kr,context.temp_allocator)
	if opened != .Ok do return {},false
	return {owner=row.owner_user_id,project=row.project_id,conversation=row.conversation_id,
		message_id=row.message_id,text=clear,owner_authored=true,project_bound=row.project_id==env.project,
		at_ns=time.to_unix_nanoseconds(at)},true
}

topic_automation_chat :: proc(env: ^Topic_Automation, topics: []contracts.Topic_View) -> []Topic_Evidence {
	work_allocator := context.temp_allocator
	out := make([dynamic]Topic_Evidence,work_allocator)
	seen_subject := make(map[[2]string]bool,work_allocator)
	before_at,before_id := "",""
	defer for slot in seen_subject do crypto.zero_explicit(raw_data(slot[1]),len(slot[1]))
	// A logical sweep scans the whole 30-day window with bounded keyset
	// pages, preserving newest-first authority across page boundaries.
	for topic_automation_snapshot_ok(env) {
		scratch: virtual.Arena
		if virtual.arena_init_growing(&scratch) != nil do break
		defer virtual.arena_destroy(&scratch)
		context.temp_allocator = virtual.arena_allocator(&scratch)
		defer context.temp_allocator = work_allocator
		relay := topic_automation_http(env,{{"chat_sources","true"},{"before_at",before_at},{"before_id",before_id}})
		defer delete(relay.body)
		page: contracts.Topic_Automation_Chat_Page
		if !relay.ok || relay.status != 200 || !bridge_topic_decode(relay.body,&page) do break
		for row in page.rows {
			wire, opened := topic_open_chat_source(row,env)
			if !opened do continue
			statement := topic_chat_statement(wire,env.owner,env.project)
			if statement.subject == "" {
				crypto.zero_explicit(raw_data(wire.text),len(wire.text))
				continue
			}
			_ = topic_automation_publish(env,topic_automation_chat_plan(env,wire,topics,&seen_subject,key_allocator=work_allocator))
			if wire.project_bound && !statement.personal {
				e := statement.evidence
				e.text = strings.clone(e.text,work_allocator)
				e.source.id = strings.clone(e.source.id,work_allocator)
				e.conversation = strings.clone(e.conversation,work_allocator)
				e.project = env.project
				append(&out,e)
			}
			crypto.zero_explicit(raw_data(wire.text),len(wire.text))
		}
		if len(page.rows) < 64 do break
		last := page.rows[len(page.rows)-1]
		if last.created_at > before_at && before_at != "" || (last.created_at == before_at && last.message_id >= before_id) do break
		before_at,before_id = strings.clone(last.created_at,work_allocator),strings.clone(last.message_id,work_allocator)
	}
	return out[:]
}
