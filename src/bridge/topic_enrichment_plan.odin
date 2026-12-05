package main

import "core:math"
import "core:slice"
import "core:strings"
import "core:time"
import contracts "odin_test:contracts"

TOPIC_RECURRENCE_MIN :: 3
TOPIC_LEXICAL_THRESHOLD :: 0.64
TOPIC_SEMANTIC_THRESHOLD :: 0.81
TOPIC_AUTOMATION_ROOT :: contracts.Topic_Automation_Root
TOPIC_SEED_DOCS :: [?]string{"README.md", "DESIGN.md", "docs/architecture.md", "AGENTS.md"}

Topic_Evidence :: struct {
	project, task, conversation, text: string,
	source: contracts.Topic_Source,
	at_ns: i64,
	vector: Recall_Query_Vector,
}

Topic_Similarity :: enum { None, Lexical, Semantic }
Topic_Plan_Kind :: enum { None, Create, Append, Replace }
Topic_Plan :: struct {
	kind: Topic_Plan_Kind,
	project, key, title: string,
	topic: contracts.Topic_View,
	sections: []contracts.Topic_Section,
	verified: bool,
}

topic_words :: proc(text: string) -> map[string]bool {
	out := make(map[string]bool, context.temp_allocator)
	start := -1
	for i in 0..=len(text) {
		ch: u8
		if i < len(text) do ch = text[i]
		if ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z' || ch >= '0' && ch <= '9' {
			if start == -1 do start = i
			continue
		}
		if start < 0 do continue
		word := strings.to_lower(text[start:i], context.temp_allocator)
		start = -1
		switch word {
		case "a", "an", "am", "are", "as", "at", "be", "can", "do", "does", "for", "how", "i", "in",
		     "is", "it", "of", "on", "our", "please", "should", "that", "the", "to", "we", "what",
		     "when", "where", "which", "with", "you", "your": continue
		case "deployment", "deploying", "deployed", "deployments": word = "deploy"
		case "running", "runs": word = "run"
		}
		if len(word) > 4 && strings.has_suffix(word, "s") && !strings.has_suffix(word, "ss") do word = word[:len(word)-1]
		out[word] = true
	}
	return out
}

topic_similarity :: proc(a, b: string, av: Recall_Query_Vector = {}, bv: Recall_Query_Vector = {}) -> Topic_Similarity {
	return topic_similarity_prepared(a,b,av,bv,topic_words(a),topic_words(b))
}

topic_similarity_prepared :: proc(a,b: string, av,bv: Recall_Query_Vector, x,y: map[string]bool) -> Topic_Similarity {
	if av.fingerprint != "" && av.fingerprint == bv.fingerprint && len(av.values) == len(bv.values) {
		ab, aa, bb: f64
		for x, i in av.values {
			p, q := f64(x), f64(bv.values[i])
			ab += p*q
			aa += p*p
			bb += q*q
		}
		if aa > 0 && bb > 0 && ab / math.sqrt(aa*bb) >= TOPIC_SEMANTIC_THRESHOLD do return .Semantic
	}
	if strings.equal_fold(strings.trim_space(a), strings.trim_space(b)) && strings.trim_space(a) != "" do return .Lexical
	common := 0
	for term in x do if y[term] do common += 1
	if common >= 2 && f64(common) / f64(len(x)+len(y)-common) >= TOPIC_LEXICAL_THRESHOLD do return .Lexical
	return .None
}

topic_key_for :: proc(prefix, title: string) -> string {
	b := strings.builder_make(0, 80, context.temp_allocator)
	strings.write_string(&b, prefix)
	separator := false
	for original in title {
		c := original
		if len(b.buf) >= 72 do break
		switch c {
		case 'A'..='Z': c += 'a'-'A'
		case 'a'..='z', '0'..='9':
		case: separator = true; continue
		}
		if separator && len(b.buf) > 0 && b.buf[len(b.buf)-1] != '-' do strings.write_byte(&b, '-')
		separator = false
		strings.write_rune(&b, c)
	}
	return strings.trim_right(strings.to_string(b), "-")
}

topic_evidence_valid :: proc(e: Topic_Evidence) -> bool {
	return e.source.kind != "" && e.source.id != "" && strings.trim_space(e.text) != "" && prompt_recall_plain(e.text)
}

topic_evidence_less :: proc(a,b: Topic_Evidence) -> bool {
	if a.at_ns != b.at_ns do return a.at_ns < b.at_ns
	if a.source.kind != b.source.kind do return a.source.kind < b.source.kind
	if a.source.id != b.source.id do return a.source.id < b.source.id
	return a.text < b.text
}

Topic_Coverage :: struct {
	project,text: string,
	vector: Recall_Query_Vector,
	words: map[string]bool,
}

topic_coverage_add :: proc(covers: ^[dynamic]Topic_Coverage, project,text: string, vector: Recall_Query_Vector) {
	if strings.trim_space(text) == "" || !prompt_recall_plain(text) do return
	append(covers,Topic_Coverage{project,text,vector,topic_words(text)})
}

topic_bucket_add :: proc(buckets: ^map[[2]string][dynamic]int, key: [2]string, i: int) {
	bucket, found := buckets^[key]
	if !found do bucket = make([dynamic]int,0,4,context.temp_allocator)
	append(&bucket,i)
	buckets^[key] = bucket
}

topic_add_neighbors :: proc(out: ^[dynamic]int, marks: []int, anchor: int, rows: []int) {
	for i in rows {
		if i < anchor || marks[i] == anchor+1 do continue
		marks[i] = anchor+1
		append(out,i)
	}
}

topic_recurrence :: proc(rows: []Topic_Evidence, topics: []contracts.Topic_View, now: time.Time, topic_vectors: []Recall_Query_Vector = nil) -> []Topic_Plan {
	// Fixed representatives avoid merging unrelated A and C through B.
	ordered := slice.clone(rows, context.temp_allocator)
	slice.sort_by(ordered, topic_evidence_less)
	used := make([]bool, len(ordered), context.temp_allocator)
	words := make([]map[string]bool,len(ordered),context.temp_allocator)
	inverted := make(map[[2]string][dynamic]int,context.temp_allocator)
	exact := make(map[[2]string][dynamic]int,context.temp_allocator)
	models := make(map[[2]string][dynamic]int,context.temp_allocator)
	exact_keys := make([]string,len(ordered),context.temp_allocator)
	for row,i in ordered {
		if !topic_evidence_valid(row) do continue
		words[i] = topic_words(row.text)
		canonical := strings.to_lower(strings.trim_space(row.text),context.temp_allocator)
		exact_keys[i] = canonical
		topic_bucket_add(&exact,{row.project,canonical},i)
		for word in words[i] do topic_bucket_add(&inverted,{row.project,word},i)
		if row.vector.fingerprint != "" && len(row.vector.values)>0 do topic_bucket_add(&models,{row.project,row.vector.fingerprint},i)
	}
	neighbors := make([dynamic]int,0,128,context.temp_allocator)
	marks := make([]int,len(ordered),context.temp_allocator)
	covers := make([dynamic]Topic_Coverage,context.temp_allocator)
	for topic,i in topics {
		if topic.locked || topic.template_id != "" do continue
		vector := topic_vectors[i] if i < len(topic_vectors) else {}
		topic_coverage_add(&covers,topic.project_id,topic.header.title,vector)
		for section in topic.sections {
			topic_coverage_add(&covers,topic.project_id,section.title,{})
			for claim in section.claims do topic_coverage_add(&covers,topic.project_id,claim.text,{})
		}
	}
	plans := make([dynamic]Topic_Plan, context.temp_allocator)
	now_ns := time.to_unix_nanoseconds(now)
	for e,i in ordered {
		if used[i] || !topic_evidence_valid(e) || e.project == "" || e.at_ns > now_ns ||
		   e.at_ns < now_ns-i64(TOPIC_QUERY_WINDOW) || (e.task == "" && e.conversation == "") { continue }
		covered := false
		for cover in covers {
			if cover.project != "" && cover.project != e.project do continue
			if topic_similarity_prepared(e.text,cover.text,e.vector,cover.vector,words[i],cover.words) != .None {
				covered = true
				break
			}
		}
		if covered do continue
		contexts := make(map[[2]string]bool, context.temp_allocator)
		claims := make([dynamic]contracts.Topic_Claim, context.temp_allocator)
		clear(&neighbors)
		topic_add_neighbors(&neighbors,marks,i,exact[{e.project,exact_keys[i]}][:])
		for word in words[i] do topic_add_neighbors(&neighbors,marks,i,inverted[{e.project,word}][:])
		if e.vector.fingerprint != "" do topic_add_neighbors(&neighbors,marks,i,models[{e.project,e.vector.fingerprint}][:])
		slice.sort(neighbors[:])
		for j in neighbors {
			other := ordered[j]
			if used[j] || other.at_ns > now_ns ||
			   topic_similarity_prepared(e.text,other.text,e.vector,other.vector,words[i],words[j]) == .None { continue }
			origin := [2]string{"task",other.task} if other.task != "" else [2]string{"conversation",other.conversation}
			if origin[1] == "" || contexts[origin] do continue
			contexts[origin] = true
			append(&claims, topic_claim(recall_completion_clip(other.text, 320), other.source))
			if len(claims) == 8 do break
		}
		if len(claims) < TOPIC_RECURRENCE_MIN do continue
		title := recall_completion_clip(strings.trim_space(e.text), 140)
		key := topic_key_for("recurring-", title)
		if !contracts.topic_key_valid(key) || key == "recurring" do continue
		for j in neighbors {
			other := ordered[j]
			if topic_similarity_prepared(e.text,other.text,e.vector,other.vector,words[i],words[j]) != .None do used[j] = true
		}
		append(&plans, Topic_Plan{kind=.Create, project=e.project, key=key, title=title,
			sections=slice.clone([]contracts.Topic_Section{{title="Recurring evidence", claims=claims[:]}}, context.temp_allocator)})
	}
	return plans[:]
}

topic_origin_plan :: proc(topic: contracts.Topic_View, title, text: string, source: contracts.Topic_Source, observed_at := "") -> Topic_Plan {
	if topic.locked || !topic_evidence_valid({text=text,source=source}) do return {}
	incoming := topic_section(title, text, source)
	incoming.last_updated = observed_at
	for current in topic.sections {
		for claim in current.claims {
			if claim.text == text && current.title == title do return {}
			for ref in claim.sources do if ref == source do return {}
		}
	}
	for current,i in topic.sections {
		if !strings.equal_fold(current.title, title) do continue
		if topic.unreadable_sections != 0 do return {}
		if observed_at != "" {
			at, n := time.rfc3339_to_time_utc(observed_at)
			if n == len(observed_at) && !topic_needs_refresh(current.last_updated,at) do return {}
		}
		copy_of_sections := slice.clone(topic.sections, context.temp_allocator)
		copy_of_sections[i] = incoming
		return {kind=.Replace, project=topic.project_id, topic=topic, sections=copy_of_sections}
	}
	if topic.unreadable_sections != 0 do return {}
	return {kind=.Append, project=topic.project_id, topic=topic, sections=slice.clone([]contracts.Topic_Section{incoming}, context.temp_allocator)}
}

// K2 passes durable authenticated provenance, never inferred scope from prose.
Topic_Chat_Statement :: struct {
	owner, project, conversation, message_id, text: string,
	owner_authored, project_bound: bool,
	at_ns: i64,
}
Topic_Chat_Selection :: struct {
	evidence: Topic_Evidence,
	subject, value: string,
	personal: bool,
}

topic_chat_statement :: proc(wire: Topic_Chat_Statement, owner, project: string) -> Topic_Chat_Selection {
	if (wire.project != "" && (!wire.project_bound || wire.project != project)) ||
	   owner == "" || owner != wire.owner || !wire.owner_authored || wire.message_id == "" ||
	   wire.conversation == "" || !prompt_recall_plain(wire.text) { return {} }
	line := strings.trim_space(wire.text)
	if len(line) > 640 || strings.contains(line, "\n") || strings.has_suffix(line, "?") do return {}
	lower := strings.to_lower(line, context.temp_allocator)
	personal := strings.has_prefix(lower, "i prefer ") || strings.has_prefix(lower, "my preference:") || strings.has_prefix(lower, "my preference for ")
	if !personal && (!wire.project_bound || wire.project != project || project == "") do return {}
	colon := strings.index_byte(line, ':')
	subject := ""
	if colon > 0 {
		subject = strings.trim_space(line[:colon])
		if strings.trim_space(line[colon+1:]) == "" do return {}
	}
	if personal {
		if strings.has_prefix(lower,"my preference for ") && colon > len("my preference for ") {
			subject = strings.trim_space(line[len("my preference for "):colon])
		} else {
			// Unnamed preferences can coexist. Only a named dimension or a
			// replayed claim competes with existing content.
			subject = recall_completion_clip(line,96)
		}
	} else {
		matched := false
		for prefix in ([?]string{"project rule","project decision","project convention"}) {
			if len(lower) <= len(prefix) || !strings.has_prefix(lower,prefix) do continue
			if lower[len(prefix)] == ' ' && colon > len(prefix) {
				subject = strings.trim_space(line[len(prefix):colon])
				matched = true
				break
			}
			if lower[len(prefix)] == ':' {
				subject = recall_completion_clip(strings.trim_space(line[colon+1:]),96)
				matched = true
				break
			}
		}
		if !matched do return {}
	}
	if subject == "" || len(subject) > 96 do return {}
	return {{project=wire.project if wire.project_bound && wire.project == project else "",
		conversation=wire.conversation, text=line, source={"chat_message",wire.message_id}, at_ns=wire.at_ns},
		subject,line,personal}
}

topic_needs_refresh :: proc(last_verified: string, observed: time.Time) -> bool {
	if time.to_unix_nanoseconds(observed) <= 0 do return false
	verified,n := time.rfc3339_to_time_utc(last_verified)
	return (n == 0 || n != len(last_verified)) || time.diff(verified, observed) > 0
}

topic_query_evidence :: proc(row: Topic_Query_Observation, project: string) -> Topic_Evidence {
	if project == "" || row.project_id != project do return {}
	source := contracts.Topic_Source{"task",row.task_id}
	if row.task_id == "" do source = {"conversation",row.conversation_id}
	return {project,row.task_id,row.conversation_id,row.query,source,row.at_ns,{}}
}

topic_claim :: proc(text: string, source: contracts.Topic_Source) -> contracts.Topic_Claim {
	return {text=text, sources=slice.clone([]contracts.Topic_Source{source}, context.temp_allocator)}
}

topic_section :: proc(title, text: string, source: contracts.Topic_Source) -> contracts.Topic_Section {
	claim := topic_claim(text, source)
	return {title=title, claims=slice.clone([]contracts.Topic_Claim{claim}, context.temp_allocator)}
}

topic_recurrence_unique :: proc(evidence: []Topic_Evidence) -> []Topic_Evidence {
	dedup := make(map[[4]string]int,context.temp_allocator)
	unique := make([dynamic]Topic_Evidence,0,len(evidence),context.temp_allocator)
	for row in evidence {
		key := [4]string{row.project,row.task,row.conversation,row.text}
		if i, found := dedup[key]; found {
			if topic_evidence_less(unique[i],row) do unique[i] = row
			continue
		}
		dedup[key] = len(unique)
		append(&unique,row)
	}
	return unique[:]
}
