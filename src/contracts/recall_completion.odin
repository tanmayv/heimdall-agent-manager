package contracts

Recall_Completion_Path :: "/api/v1/bridge/recall/completions"
Recall_Completion_Index_Path :: "/api/v1/bridge/recall/completions/indexed"
Recall_Completion_Index_Batch :: 500

Recall_Completion_Index_Receipt :: struct {
	completion_ids: []i64,
}

Recall_Completion_Batch :: 16
Recall_Completion_Max_Proposals :: 4
Recall_Completion_Memory_Page_Size :: 64
Recall_Completion_Max_Plain_Digest :: 12000

Recall_Completion_Source :: struct {
	completion_id, recall_revision, memory_revision: i64,
	chain_id, project_id, outcome: string,
	commits: []Recall_Completion_Commit,
	outcome_fallbacks: []string,
}
Recall_Completion_Commit :: struct {
	head, base, directory: string,
}

Recall_Completion_Memory :: struct {
	id, body: string,
	active: bool,
}

Recall_Completion_Memory_Page :: struct {
	memories: []Recall_Completion_Memory,
	next_after: string,
}

Recall_Completion_Write :: struct {
	completion_id: i64,
	project_id: string,
	memory_revision: i64,
	digest: string,
	proposals: []Recall_Completion_Proposal,
}
Recall_Completion_Proposal :: struct {
	title, body, evidence, supersedes: string,
}

recall_completion_git_oid :: proc(oid: string) -> bool {
	if len(oid) != 40 && len(oid) != 64 do return false
	for c in transmute([]byte)oid {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') do return false
	}
	return true
}
