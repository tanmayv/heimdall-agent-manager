package sqlite

import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// Threads that mention me (REQ-AML-1..3): instance mentions on any artifact,
// agent mentions only on artifacts of the caller's chain (or project when the
// artifact has no chain), owner isolation, live artifacts only, status filter,
// newest-first keyset paging, comment counts without bodies.

@(private = "file")
amt_open :: proc(t: ^testing.T) -> (Conn, bool) {
	conn, opened, _ := open(":memory:")
	if !testing.expect(t, opened) do return conn, false
	migrated, err := run_migrations(&conn)
	if !testing.expect(t, migrated, err.message) {
		close(&conn)
		return conn, false
	}
	testing.expect(t, exec(&conn, `INSERT INTO users VALUES ('alice', 'alice', 'Alice', '', 'active', 't', 't');
		INSERT INTO users VALUES ('bob', 'bob', 'Bob', '', 'active', 't', 't');`))
	return conn, true
}

@(private = "file")
amt_artifact :: proc(t: ^testing.T, repo: ^iface.Content_Repository, id, owner, chain, project: string) {
	a := domain.Artifact{artifact_id = id, owner_user_id = domain.User_ID(owner), kind = "file", name = id,
		content_type = "text/markdown", mime = "text/markdown", size_bytes = 2, content = "v1",
		chain_id = chain, project_id = domain.Project_ID(project),
		created_at = "2026-12-26T00:00:00Z", updated_at = "2026-12-26T00:00:00Z", current_version = 1, version_count = 1}
	_, saved, err := iface.content_save_artifact(repo, a)
	testing.expect(t, saved, err.message)
}

// amt_thread saves one thread on artifact whose first comment (at) carries
// mention; reply_at > "" adds a second comment without a mention.
@(private = "file")
amt_thread :: proc(t: ^testing.T, repo: ^iface.Content_Repository, owner, artifact, tid, at: string, mention: domain.Artifact_Mention, reply_at := "") {
	comments := make([]domain.Artifact_Comment, 1, context.temp_allocator)
	mentions := make([]domain.Artifact_Mention, 1, context.temp_allocator)
	mentions[0] = mention
	comments[0] = {comment_id = strings.concatenate({"acmt_", tid}, context.temp_allocator), thread_id = tid, artifact_id = artifact, owner_user_id = domain.User_ID(owner), artifact_version = 1,
		body = "vault:v2:sealed", author_kind = "user", author_id = owner, mentions = mentions, created_at = at, updated_at = at}
	th := []domain.Artifact_Comment_Thread{{thread_id = tid, artifact_id = artifact, owner_user_id = domain.User_ID(owner), artifact_version = 1,
		status = "open", anchor_kind = "general", anchor_json = "{}", created_by_kind = "user", created_by_id = owner,
		created_at = at, updated_at = at, comments = comments}}
	testing.expect_value(t, iface.content_save_artifact_comments(repo, artifact, domain.User_ID(owner), th, nil).code, domain.Error_Code.None)
	if reply_at != "" {
		reply := []domain.Artifact_Comment{{comment_id = strings.concatenate({"acmt_r_", tid}, context.temp_allocator), thread_id = tid, artifact_id = artifact, owner_user_id = domain.User_ID(owner),
			artifact_version = 1, body = "vault:v2:reply", author_kind = "agent", author_id = "agt_me", created_at = reply_at, updated_at = reply_at}}
		testing.expect_value(t, iface.content_save_artifact_comments(repo, artifact, domain.User_ID(owner), nil, reply).code, domain.Error_Code.None)
	}
}

@(private = "file")
amt_ids :: proc(rows: []domain.Artifact_Mention_Thread) -> []string {
	out := make([]string, len(rows), context.temp_allocator)
	for r, i in rows do out[i] = r.thread.thread_id
	return out
}

@(private = "file")
amt_expect_ids :: proc(t: ^testing.T, rows: []domain.Artifact_Mention_Thread, want: []string, loc := #caller_location) {
	got := amt_ids(rows)
	if !testing.expect_value(t, len(got), len(want), loc = loc) do return
	for w, i in want do testing.expect_value(t, got[i], w, loc = loc)
}

@(test)
test_artifact_mention_threads_scope_isolation_and_paging :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, ok := amt_open(t)
	if !ok do return
	defer close(&conn)
	impl: Content_Repo_SQLite
	repo := new_content_repository(&impl, &conn)

	amt_artifact(t, &repo, "art_mine", "alice", "chain_me", "proj_p")    // my chain
	amt_artifact(t, &repo, "art_proj", "alice", "", "proj_p")            // my project, no chain
	amt_artifact(t, &repo, "art_other", "alice", "chain_other", "proj_p") // a sibling chain
	amt_artifact(t, &repo, "art_bob", "bob", "chain_me", "proj_p")       // another owner
	amt_artifact(t, &repo, "art_gone", "alice", "chain_me", "proj_p")    // soft-deleted below

	me := domain.Artifact_Mention{kind = "instance", id = "inst_me"}
	my_agent := domain.Artifact_Mention{kind = "agent", id = "agt_me"}
	amt_thread(t, &repo, "alice", "art_mine", "ath_inst", "2026-12-26T01:00:00Z", me, reply_at = "2026-12-26T01:30:00Z")
	amt_thread(t, &repo, "alice", "art_mine", "ath_agent", "2026-12-26T02:00:00Z", my_agent)
	amt_thread(t, &repo, "alice", "art_proj", "ath_proj", "2026-12-26T03:00:00Z", my_agent)
	amt_thread(t, &repo, "alice", "art_other", "ath_sibling", "2026-12-26T04:00:00Z", my_agent)   // not mine: other chain
	amt_thread(t, &repo, "alice", "art_other", "ath_inst_other", "2026-12-26T05:00:00Z", me)      // instance mentions span chains
	amt_thread(t, &repo, "alice", "art_mine", "ath_someone", "2026-12-26T06:00:00Z", {kind = "instance", id = "inst_x"})
	amt_thread(t, &repo, "alice", "art_mine", "ath_user", "2026-12-26T07:00:00Z", {kind = "user", id = "inst_me"})
	amt_thread(t, &repo, "bob", "art_bob", "ath_bob", "2026-12-26T08:00:00Z", me)
	amt_thread(t, &repo, "alice", "art_gone", "ath_gone", "2026-12-26T09:00:00Z", me)
	testing.expect(t, exec(&conn, "UPDATE artifacts SET deleted_at = '2026-12-26T10:00:00Z' WHERE artifact_id = 'art_gone';"))

	base := domain.Artifact_Mention_Thread_Filter{instance_id = "inst_me", agent_id = "agt_me", chain_id = "chain_me", project_id = "proj_p", status = "open"}
	rows, err := iface.content_list_artifact_mention_threads(&repo, "alice", base)
	if !testing.expect_value(t, err.code, domain.Error_Code.None) do return
	amt_expect_ids(t, rows, {"ath_inst_other", "ath_proj", "ath_agent", "ath_inst"})
	for r in rows {
		switch r.thread.thread_id {
		case "ath_inst", "ath_inst_other": testing.expect_value(t, r.mentioned_as, "instance")
		case: testing.expect_value(t, r.mentioned_as, "agent")
		}
		testing.expect(t, len(r.thread.comments) == 0, "no comment bodies unless asked")
		testing.expect_value(t, len(r.mentioning_comment_ids), 1)
	}
	testing.expect_value(t, rows[3].thread.comment_count, 2) // ath_inst has a reply
	testing.expect_value(t, rows[3].last_mentioned_at, "2026-12-26T01:00:00Z")

	// Without an agent id only instance mentions match.
	inst_only := base
	inst_only.agent_id = ""
	rows, _ = iface.content_list_artifact_mention_threads(&repo, "alice", inst_only)
	amt_expect_ids(t, rows, {"ath_inst_other", "ath_inst"})

	// Another owner sees only its own thread.
	rows, _ = iface.content_list_artifact_mention_threads(&repo, "bob", base)
	amt_expect_ids(t, rows, {"ath_bob"})

	// Status: resolve ath_proj; open drops it, resolved and any (status "") keep it.
	testing.expect_value(t, iface.content_set_artifact_thread_status(&repo, {thread_id = "ath_proj", artifact_id = "art_proj", owner_user_id = "alice",
		status = "resolved", resolved_by = "agt_me", at = "2026-12-26T11:00:00Z"}).code, domain.Error_Code.None)
	rows, _ = iface.content_list_artifact_mention_threads(&repo, "alice", base)
	amt_expect_ids(t, rows, {"ath_inst_other", "ath_agent", "ath_inst"})
	resolved := base
	resolved.status = "resolved"
	rows, _ = iface.content_list_artifact_mention_threads(&repo, "alice", resolved)
	amt_expect_ids(t, rows, {"ath_proj"})
	any_status := base
	any_status.status = ""
	rows, _ = iface.content_list_artifact_mention_threads(&repo, "alice", any_status)
	amt_expect_ids(t, rows, {"ath_inst_other", "ath_proj", "ath_agent", "ath_inst"})

	// since compares against the latest matching mention.
	since := any_status
	since.since = "2026-12-26T02:00:00Z"
	rows, _ = iface.content_list_artifact_mention_threads(&repo, "alice", since)
	amt_expect_ids(t, rows, {"ath_inst_other", "ath_proj", "ath_agent"})

	// Keyset paging: two pages of two, then nothing.
	page := any_status
	page.limit = 2
	rows, _ = iface.content_list_artifact_mention_threads(&repo, "alice", page)
	amt_expect_ids(t, rows, {"ath_inst_other", "ath_proj"})
	page.cursor_at = rows[1].last_mentioned_at
	page.cursor_thread_id = rows[1].thread.thread_id
	rows, _ = iface.content_list_artifact_mention_threads(&repo, "alice", page)
	amt_expect_ids(t, rows, {"ath_agent", "ath_inst"})
	page.cursor_at = rows[1].last_mentioned_at
	page.cursor_thread_id = rows[1].thread.thread_id
	rows, _ = iface.content_list_artifact_mention_threads(&repo, "alice", page)
	amt_expect_ids(t, rows, {})

	// include_comments loads the sealed comments with their mentions.
	with := base
	with.include_comments = true
	rows, _ = iface.content_list_artifact_mention_threads(&repo, "alice", with)
	amt_expect_ids(t, rows, {"ath_inst_other", "ath_agent", "ath_inst"})
	testing.expect_value(t, len(rows[2].thread.comments), 2)
	testing.expect_value(t, rows[2].thread.comments[0].body, "vault:v2:sealed")
	testing.expect_value(t, len(rows[2].thread.comments[0].mentions), 1)

	// An instance id is required.
	_, missing := iface.content_list_artifact_mention_threads(&repo, "alice", {})
	testing.expect_value(t, missing.code, domain.Error_Code.Validation_Failed)
}
