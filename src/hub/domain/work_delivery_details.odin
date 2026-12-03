package domain

WORK_DETAILS_REF_LIMIT :: 50
WORK_DETAILS_ORPHAN_LIMIT :: 100
WORK_DETAILS_FILE_LIMIT :: 200

Work_Detail_Diffstat :: struct {
	files, insertions, deletions: int,
	truncated: bool,
}

Work_Detail_Cross_Copy :: struct {
	state: string,
	other_clone_ids: []string,
}

Work_Detail_Ref :: struct {
	clone_id, bridge_id, branch, head_sha: string,
	ahead, behind, dirty_files: Maybe(int),
	diffstat: Maybe(Work_Detail_Diffstat),
	landed_evidence: Maybe(string),
	cross_copy: Maybe(Work_Detail_Cross_Copy),
	as_of: Maybe(string),
}

Work_Detail_Orphan :: struct {
	clone_id, bridge_id, kind, name, head_sha: string,
	path: Maybe(string),
	ahead: Maybe(int),
	as_of: string,
}

// Bridge reply before the Hub joins saved identities and peer heads.
Work_Detail_Cache_Reply :: struct {
	command_id, type, status: string,
	unavailable_reason, as_of: Maybe(string),
	refs: []Work_Detail_Ref,
	orphans: []Work_Detail_Orphan,
}

Work_Detail_Saved_Ref :: struct {
	branch, head_sha, reported_at: string,
	cross_copy: Maybe(Work_Detail_Cross_Copy),
}

Work_Detail_Saved :: struct {
	clone_id: string,
	refs: []Work_Detail_Saved_Ref,
}
