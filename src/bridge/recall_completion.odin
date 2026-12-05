package main

import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"
import jsonx "odin_test:lib/jsonx"
import vault "odin_test:lib/vault"

Recall_Completion_Evidence :: struct {
	kind, id, task_id, text: string,
	attempt: i64,
}

recall_completion_clip :: proc(text: string, max_bytes: int) -> string {
	if len(text) <= max_bytes do return text
	n := max_bytes
	for n > 0 && (text[n] & 0xc0) == 0x80 do n -= 1
	return text[:n]
}

recall_completion_evidence :: proc(index: ^Task_Chain_Search_Index, owner, chain: string) -> ([]Recall_Completion_Evidence, bool) {
	stmt: Task_Chain_Search_Stmt
	sql :: `SELECT kind,` + RECALL_PUBLIC_ID_SQL + `,task_id,attempt_no,title,description FROM (
		SELECT *, row_number() OVER (PARTITION BY kind ORDER BY updated_at DESC,id,attempt_no DESC,part) AS n
		FROM task_chain_search_docs WHERE owner_user_id=? AND chain_id=?
		AND kind IN ('decision','dead_end','hiccup','handoff')
	) d WHERE n <= CASE kind WHEN 'hiccup' THEN 4 WHEN 'handoff' THEN 2 ELSE 8 END
	ORDER BY CASE kind WHEN 'decision' THEN 0 WHEN 'dead_end' THEN 1 WHEN 'hiccup' THEN 2 ELSE 3 END,n;`
	if sqlite3_prepare_v2(index.db, cstring(sql), -1, &stmt, nil) != TASK_CHAIN_SEARCH_SQLITE_OK do return nil, false
	defer sqlite3_finalize(stmt)
	if !task_chain_search_bind_text(stmt, 1, owner) || !task_chain_search_bind_text(stmt, 2, chain) do return nil, false
	out := make([dynamic]Recall_Completion_Evidence, context.temp_allocator)
	for {
		rc := sqlite3_step(stmt)
		if rc == TASK_CHAIN_SEARCH_SQLITE_DONE do return out[:], true
		if rc != TASK_CHAIN_SEARCH_SQLITE_ROW do return out[:], false
		kind := recall_borrow_column(stmt,0)
		text := strings.trim_space(recall_borrow_column(stmt,5))
		title := recall_borrow_column(stmt,4)
		if kind == "hiccup" && title != "" && text == "" do text = title
		if text == "" || strings.contains(text,"vault:") do continue
		append(&out, Recall_Completion_Evidence{
			strings.clone(kind,context.temp_allocator),
			strings.clone(recall_borrow_column(stmt,1),context.temp_allocator),
			strings.clone(recall_borrow_column(stmt,2),context.temp_allocator),
			strings.clone(recall_completion_clip(text,1000), context.temp_allocator),
			sqlite3_column_int64(stmt,3),
		})
	}
}

recall_completion_compact_text :: proc(text: string) -> string {
	// Equality is case/space-insensitive, but preserve the original as evidence.
	fields := strings.fields(text, context.temp_allocator)
	out := strings.join(fields, " ", context.temp_allocator)
	defer if len(out) > 0 do crypto.zero_explicit(raw_data(out),len(out))
	return strings.to_lower(out, context.temp_allocator)
}


recall_completion_words :: proc(text: string) -> map[string]bool {
	words := make(map[string]bool,context.temp_allocator)
	start := 0
	for i in 0..=len(text) {
		if i < len(text) {
			b := text[i]
			if b >= 'a' && b <= 'z' || b >= '0' && b <= '9' || b >= 128 do continue
		}
		if i-start >= 3 do words[text[start:i]] = true
		start = i+1
	}
	return words
}

Recall_Completion_Hint :: struct {
	id: string,
	score: f64,
	duplicate, incomplete: bool,
}

recall_completion_hint :: proc(candidates: []contracts.Recall_Completion_Memory, normalized: string, kr: ^vault.Vault_Keyring) -> Recall_Completion_Hint {
	terms := recall_completion_words(normalized)
	hint := ""
	best := 0.0
	incomplete := false
	for candidate in candidates {
		body, ok := bridge_decrypt_vault_token(candidate.body,kr)
		if !ok {
			incomplete = true
			continue
		}
		defer recall_feed_destroy_plain(body)
		if strings.contains(body,"vault:") do continue
		other := recall_completion_compact_text(body)
		defer if len(other)>0 do crypto.zero_explicit(raw_data(other),len(other))
		if other == normalized do return {duplicate=true}
		if !candidate.active do continue
		words := recall_completion_words(other)
		shared := 0
		for word in words do if terms[word] do shared += 1
		if shared < 3 do continue
		score := f64(shared)/f64(len(words)+len(terms)-shared)
		if score >= 0.5 && (score > best || score == best && candidate.id < hint) {
			hint,best = candidate.id,score
		}
	}
	return {id=hint,score=best,incomplete=incomplete}
}

recall_completion_files :: proc(refs: []contracts.Recall_Completion_Commit, git := WD_Git{run=wd_git_exact_process}) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	seen := make(map[string]bool,context.temp_allocator)
	for ref in refs[:min(len(refs), 4)] {
		if ref.directory == "" || !contracts.recall_completion_git_oid(ref.head) do continue
		args := []string{"diff-tree","--root","--no-commit-id","--name-only","--no-ext-diff","-z","-r",ref.head,"--"}
		if contracts.recall_completion_git_oid(ref.base) {
			args = {"diff","--name-only","--no-ext-diff","--no-textconv","-z",ref.base,ref.head,"--"}
		}
		names, rc := wd_git_call(git,ref.directory,args, 2*time.Second)
		// The runner's output lives on context.temp_allocator (bridge_app_exec);
		// wipe it but never free it here.
		defer if len(names) > 0 do crypto.zero_explicit(raw_data(names), len(names))
		if rc != 0 || !strings.has_suffix(names,"\x00") do continue
		for name in strings.split(names,"\x00",context.temp_allocator) {
			if name == "" || seen[name] || strings.contains(name,"vault:") || len(name) > 400 do continue
			key := strings.clone(name, context.temp_allocator)
			seen[key] = true
			append(&out, key)
			if len(out) == 12 do return out[:]
		}
	}
	return out[:]
}

recall_completion_build :: proc(index: ^Task_Chain_Search_Index, owner: string,
	source: contracts.Recall_Completion_Source, files: []string, kr: ^vault.Vault_Keyring,
	matches: map[string]Recall_Completion_Hint = nil,
) -> (contracts.Recall_Completion_Write, bool) {
	if owner == "" || index.db == nil || !index.recall_ready || source.recall_revision > index.recall_revision do return {},false
	rows, ok := recall_completion_evidence(index,owner,source.chain_id)
	defer for row in rows {
		if len(row.text) > 0 do crypto.zero_explicit(raw_data(row.text), len(row.text))
	}
	if !ok do return {},false
	outcome := ""
	if source.outcome != "" {
		outcome, ok = bridge_decrypt_vault_token(source.outcome, kr)
		if !ok do return {},false
	}
	defer recall_feed_destroy_plain(outcome)
	builder := strings.builder_make(0, 2*contracts.Recall_Completion_Max_Plain_Digest)
	defer {
		plain := strings.to_string(builder)
		if len(plain) > 0 do crypto.zero_explicit(raw_data(plain),len(plain))
		strings.builder_destroy(&builder)
	}
	strings.write_string(&builder,"Outcome — completed")
	if outcome != "" && !strings.contains(outcome,"vault:") {
		strings.write_byte(&builder,'\n')
		strings.write_string(&builder,recall_completion_clip(outcome,1200))
	}
	if outcome == "" && len(source.outcome_fallbacks)>0 {
		found_fallback := false
		for token in source.outcome_fallbacks[:min(len(source.outcome_fallbacks),2)] {
			fallback, opened := bridge_decrypt_vault_token(token,kr)
			defer recall_feed_destroy_plain(fallback)
			if !opened || strings.trim_space(fallback)=="" || strings.contains(fallback,"vault:") do continue
			found_fallback = true
			strings.write_string(&builder,"\n- ")
			strings.write_string(&builder,recall_completion_clip(fallback,600))
		}
		// Do not consume this completion before recovering its only outcome evidence.
		if !found_fallback do return {},false
	}
	section := ""
	proposals := make([dynamic]contracts.Recall_Completion_Proposal, context.temp_allocator)
	seen := make(map[string]bool,context.temp_allocator)
	defer for key in seen do if len(key)>0 do crypto.zero_explicit(raw_data(key),len(key))
	for row in rows {
		cap := 320
		header := "Decisions"
		switch row.kind {
		case "dead_end": header = "Dead ends"
		case "hiccup": header = "Top hiccups"
		case "handoff": header, cap = "Outcome evidence",300
		}
		if row.kind == "handoff" && (outcome != "" || len(source.outcome_fallbacks)>0) do continue
		if section != header {
			fmt.sbprintf(&builder,"\n\n%s",header)
			section = header
		}
		strings.write_string(&builder,"\n- ")
		strings.write_string(&builder,recall_completion_clip(row.text,cap))
		fmt.sbprintf(&builder," [%s]",row.id)
		if source.project_id == "" || (row.kind != "decision" && row.kind != "dead_end") || len(proposals) >= contracts.Recall_Completion_Max_Proposals do continue
		key := recall_completion_compact_text(row.text)
		if len(key) == 0 do continue
		if seen[key] {
			crypto.zero_explicit(raw_data(key),len(key))
			continue
		}
		seen[key] = true
		hint := matches[row.id]
		if hint.duplicate do continue
		if hint.incomplete do return {},false
		title, a := bridge_encrypt_vault_text(recall_completion_clip(row.text,120),kr,context.temp_allocator)
		body, b := bridge_encrypt_vault_text(row.text,kr,context.temp_allocator)
		citation := fmt.tprintf("[%s](/api/v1/task-chains/%s/tasks/%s/attempts/%d/facets/handoff)",row.id,source.chain_id,row.task_id,row.attempt)
		evidence, c := bridge_encrypt_vault_text(citation,kr,context.temp_allocator)
		if !(a && b && c) do return {},false
		append(&proposals,contracts.Recall_Completion_Proposal{title,body,evidence,hint.id})
	}
	for name, i in files {
		if i == 0 do strings.write_string(&builder,"\n\nKey files")
		fmt.sbprintf(&builder,"\n- %q",recall_completion_clip(name,128))
	}
	heads := make(map[string]bool,context.temp_allocator)
	for ref in source.commits[:min(len(source.commits),12)] {
		if !contracts.recall_completion_git_oid(ref.head) || heads[ref.head] do continue
		if len(heads) == 0 do strings.write_string(&builder,"\n\nRecorded commits")
		heads[ref.head] = true
		fmt.sbprintf(&builder,"\n- %s",ref.head)
	}
	sealed, sealed_ok := bridge_encrypt_vault_text(recall_completion_clip(strings.to_string(builder),
		contracts.Recall_Completion_Max_Plain_Digest),kr,context.temp_allocator)
	return {completion_id=source.completion_id, memory_revision=source.memory_revision, project_id=source.project_id, digest=sealed, proposals=proposals[:]},sealed_ok
}

bridge_recall_completion_refresh :: proc(owner: string, kr: ^vault.Vault_Keyring, generation: i64) {
	admitted, unlocked := bridge_task_chain_search_admission()
	if !unlocked || generation != admitted do return
	credential := bridge_credential_snapshot()
	defer delete(credential)
	if credential == "" do return
	headers := [?]httpc.Header{httpc.bearer(credential)}
	path := []string{"api","v1","bridge","recall","completions"}
	// Refreshes are serialized by the chain search worker. Rotate past unreadable
	// completions, but revisit them on the next sweep or after a restart.
	@(static) after_completion: i64
	cursor_buf: [32]byte
	resp, err := bridge_http_request_retry({method=.GET,url=bridge_hub_url(),path=path,headers=headers[:],
		query={{"after_completion_id",strconv.write_int(cursor_buf[:],after_completion,10)}}})
	defer httpc.response_destroy(&resp)
	if err != .None || resp.status != 200 do return
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil do return
	defer virtual.arena_destroy(&scratch)
	context.temp_allocator = virtual.arena_allocator(&scratch)
	data, found := jsonx.extract_raw_object(httpc.text(resp),"data",true,context.temp_allocator)
	if !found do return
	page: struct{completions: []contracts.Recall_Completion_Source}
	if json.unmarshal_string(data,&page,allocator=context.temp_allocator) != nil do return
	after_completion = recall_completion_next_cursor(page.completions)
	for source in page.completions[:min(len(page.completions),contracts.Recall_Completion_Batch)] {
		state := &bridge_task_chain_search_state
		gen, open := bridge_task_chain_search_admission()
		if !open || gen != generation do return
		matches, matched := bridge_recall_completion_matches(owner,source,kr,generation,headers[:],path)
		if !matched do continue
		files := recall_completion_files(source.commits)
		defer for file in files do crypto.zero_explicit(raw_data(file),len(file))
		sync.rw_mutex_shared_lock(&state.mutex)
		input: contracts.Recall_Completion_Write
		ok := false
		if !state.vault_locked && state.vault_generation == generation {
			input, ok = recall_completion_build(&state.index,owner,source,files,kr,matches)
		}
		sync.rw_mutex_shared_unlock(&state.mutex)
		if !ok do continue
		gen, open = bridge_task_chain_search_admission()
		if !open || gen != generation do return
		write, write_err := bridge_http_request_retry({method=.POST,url=bridge_hub_url(),path=path,headers=headers[:],body=httpc.json_body(input)})
		httpc.response_destroy(&write)
		if write_err != .None do return
	}
}

recall_completion_next_cursor :: proc(rows: []contracts.Recall_Completion_Source) -> i64 {
	return rows[contracts.Recall_Completion_Batch-1].completion_id if len(rows)>=contracts.Recall_Completion_Batch else 0
}

bridge_recall_completion_matches :: proc(owner: string, source: contracts.Recall_Completion_Source,
	kr: ^vault.Vault_Keyring, generation: i64, headers: []httpc.Header, path: []string,
) -> (map[string]Recall_Completion_Hint,bool) {
	if source.project_id=="" do return nil,true
	matches := make(map[string]Recall_Completion_Hint,context.temp_allocator)
	after := ""
	id_buf, rev_buf: [32]byte
	id := strconv.write_int(id_buf[:],source.completion_id,10)
	revision := strconv.write_int(rev_buf[:],source.memory_revision,10)
	state := &bridge_task_chain_search_state
	for {
		gen, open := bridge_task_chain_search_admission()
		if !open || gen!=generation do return nil,false
		more := ""
		{
			scratch: virtual.Arena
			if virtual.arena_init_growing(&scratch)!=nil do return nil,false
			defer virtual.arena_destroy(&scratch)
			persist := context.temp_allocator
			context.temp_allocator=virtual.arena_allocator(&scratch)
			defer context.temp_allocator=persist
			resp, err := bridge_http_request_retry({method=.GET,url=bridge_hub_url(),path=path,headers=headers,
				query={{"completion_id",id},{"memory_revision",revision},{"after_memory_id",after}}})
			defer httpc.response_destroy(&resp)
			if err!=.None || resp.status!=200 do return nil,false
			raw, found := jsonx.extract_raw_object(httpc.text(resp),"data",true,context.temp_allocator)
			page: contracts.Recall_Completion_Memory_Page
			if !found || json.unmarshal_string(raw,&page,allocator=context.temp_allocator)!=nil do return nil,false

			sync.rw_mutex_shared_lock(&state.mutex)
			defer sync.rw_mutex_shared_unlock(&state.mutex)
			if state.vault_locked || state.vault_generation!=generation || state.index.db==nil ||
			   source.recall_revision>state.index.recall_revision { return nil,false }
			if !recall_completion_update_matches(&state.index,owner,source.chain_id,page.memories,kr,&matches,persist) do return nil,false
			more=strings.clone(page.next_after,persist)
		}
		if more=="" do return matches,true
		if more<=after do return nil,false
		after=more
	}
}

recall_completion_update_matches :: proc(index: ^Task_Chain_Search_Index, owner, chain: string,
	candidates: []contracts.Recall_Completion_Memory, kr: ^vault.Vault_Keyring,
	matches: ^map[string]Recall_Completion_Hint, persist: mem.Allocator,
) -> bool {
	rows, ok := recall_completion_evidence(index,owner,chain)
	defer for row in rows {
		if len(row.text)>0 do crypto.zero_explicit(raw_data(row.text),len(row.text))
	}
	if !ok do return false
	for row in rows {
		if row.kind!="decision" && row.kind!="dead_end" do continue
		prior := matches^[row.id]
		if prior.duplicate do continue
		term := recall_completion_compact_text(row.text)
		defer if len(term)>0 do crypto.zero_explicit(raw_data(term),len(term))
		candidate := recall_completion_hint(candidates,term,kr)
		// A readable exact match is conclusive. Otherwise, an unreadable
		// candidate on any page still leaves equality undecidable.
		replaces_hint := candidate.duplicate || candidate.score>prior.score ||
			(candidate.score>0 && candidate.score==prior.score && candidate.id<prior.id)
		incomplete := !candidate.duplicate && (prior.incomplete || candidate.incomplete)
		if replaces_hint {
			prior.id = strings.clone(candidate.id,persist)
			prior.score, prior.duplicate = candidate.score, candidate.duplicate
		}
		if replaces_hint || prior.incomplete != incomplete {
			prior.incomplete = incomplete
			// Do not retain a key slice from the page's scratch arena.
			matches^[strings.clone(row.id,persist)] = prior
		}
	}
	return true
}
