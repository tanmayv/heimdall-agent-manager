package domain

Work_Action_Placement :: struct {
	bridge, root, branch, destination: string,
}

Work_Action_Receipt :: struct {
	task, owner, request_id, action, fingerprint: string,
	bridge, branch, target: string,
	requested_at: i64,
	result: Maybe(string), // nil: execution reserved but result unknown
}
