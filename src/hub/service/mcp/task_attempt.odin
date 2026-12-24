package mcp

import "core:encoding/json"
import "core:strings"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

control_task_attempt :: proc(s:^Control_Service,task:domain.Task,row:^json.Object)->string {
	attempts,err:=iface.taskchain_list_attempts_by_task(s.chains.repo,task.task_id,task.owner_user_id)
	if err.code!=.None do return "request_failed"
	latest:=domain.Task_Attempt{attempt_no=-1}
	for attempt in attempts do if attempt.attempt_no>latest.attempt_no do latest=attempt
	if latest.attempt_no<0 do return ""
	row["latest_attempt_no"]=json.Integer(latest.attempt_no)
	row["latest_attempt_holder_instance_id"]=json.String(latest.holder_instance_id)
	row["latest_attempt_outcome"]=json.String(latest.outcome)
	row["latest_attempt_started_at"]=json.String(latest.started_at)
	row["latest_attempt_ended_at"]=json.String(latest.ended_at)
	facets,ferr:=iface.taskchain_list_facets_by_task(s.chains.repo,task.task_id,task.owner_user_id)
	if ferr.code!=.None do return "request_failed"
	// The newest earlier attempt with a report: once rework is claimed the
	// latest attempt has none yet, and the session needs what it submitted.
	previous:=-1;previous_summary:json.String
	for facet in facets do if facet.kind=="handoff" {
		latest_facet:=facet.attempt_no==latest.attempt_no
		// Only the latest attempt's report, or an earlier one newer than the best so far.
		if !latest_facet && (facet.attempt_no>latest.attempt_no || facet.attempt_no<=previous) do continue
		value,perr:=json.parse_string(facet.body_json,parse_integers=true,allocator=context.temp_allocator)
		obj,typed:=value.(json.Object)
		if perr!=nil || !typed {
			if latest_facet do return "request_failed"
			continue // an old malformed report never fails the read
		}
		summary,has:=obj["summary"].(json.String)
		if !has do continue
		if facet.attempt_no==latest.attempt_no {
			if len(summary)>256*1024 {row["latest_attempt_summary_error"]=json.String("summary_too_large")} else {row["latest_attempt_summary"]=summary}
		} else if facet.attempt_no<latest.attempt_no && facet.attempt_no>previous {
			previous=facet.attempt_no;previous_summary=summary
		}
	}
	if previous>=0 {
		row["previous_attempt_no"]=json.Integer(previous)
		if len(previous_summary)>256*1024 {row["previous_attempt_summary_error"]=json.String("summary_too_large")} else {row["previous_attempt_summary"]=previous_summary}
	}
	// Rework (docs/plans/external-agents.md 12.7 R5): while the rework for the
	// last review that asked for changes is open, what that review said, so an
	// external session reads it in the same fetch. A later submit, withdrawal,
	// reopen or cancel, or a later review, ends it.
	events,eerr:=iface.taskchain_list_events_by_task(s.chains.repo,task.task_id,task.owner_user_id)
	if eerr.code!=.None do return "request_failed"
	// The gate's changes_requested event opens the rework; it names the attempt
	// whose reviews asked for it (any request_changes on it wins, also one
	// posted while the task was held, so later approves are skipped).
	// It names the reviewer too; a reviewer's later verdict replaces their row,
	// so only that reviewer's request is read. Legacy reviews without attempt_no
	// never match, and then nothing shows.
	requested:=-1;by_agent,by_instance:string
	#reverse for e in events {
		if e.kind=="submitted" || e.kind=="submission_withdrawn" || e.kind=="reopened" || e.kind=="cancelled" || e.kind=="approved" do break
		if requested<0 {
			if e.kind!="changes_requested" do continue
			value,perr:=json.parse_string(e.payload_json,parse_integers=true,allocator=context.temp_allocator)
			obj,typed:=value.(json.Object)
			if perr!=nil || !typed do return "request_failed"
			attempt,has:=obj["attempt_no"].(json.Integer);if !has do break
			agent_id,_:=obj["reviewer_agent_id"].(json.String);instance_id,_:=obj["reviewer_instance_id"].(json.String)
			requested=int(attempt);by_agent=string(agent_id);by_instance=string(instance_id);continue
		}
		if e.kind!="review_posted" do continue
		value,perr:=json.parse_string(e.payload_json,parse_integers=true,allocator=context.temp_allocator)
		obj,typed:=value.(json.Object)
		if perr!=nil || !typed do return "request_failed"
		verdict,_:=obj["verdict"].(json.String)
		attempt,_:=obj["attempt_no"].(json.Integer)
		agent_id,_:=obj["reviewer_agent_id"].(json.String);instance_id,_:=obj["reviewer_instance_id"].(json.String)
		if int(attempt)!=requested || string(agent_id)!=by_agent || string(instance_id)!=by_instance do continue
		if verdict!="request_changes" do break // that reviewer took it back
		// "user" for the user (and reviews on their behalf), else the reviewing
		// agent's agt_ id or the coordinator's inst_ id.
		reviewer,_:=obj["reviewer"].(json.String)
		row["changes_requested_by"]=json.String(string(reviewer))
		row["changes_requested_attempt_no"]=json.Integer(requested)
		if summary,has:=obj["summary"].(json.String);has {
			if len(summary)>256*1024 {row["changes_requested_summary_error"]=json.String("summary_too_large")} else {row["changes_requested_summary"]=summary}
		}
		// The review's findings as posted (capped when stored), also when it
		// has no summary: otherwise a session would have nothing to act on.
		// Findings are free-form and may hold sealed text the reader cannot
		// open in place; those are named, not passed on.
		if findings,listed:=obj["findings"].(json.Array);listed && len(findings)>0 {
			encoded,merr:=json.marshal(findings,allocator=context.temp_allocator)
			if merr!=nil || strings.contains(string(encoded),"vault:") {row["changes_requested_findings_error"]=json.String("findings_sealed")} else {row["changes_requested_findings"]=findings}
		}
		break
	}
	return ""
}
