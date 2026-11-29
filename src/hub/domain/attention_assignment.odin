package domain

// A request receipt is scoped to its owner and never reused for new work.
// Source IDs are routing metadata, not grant credentials.
Attention_Assignment :: struct {
	owner: User_ID,
	request_id, request_payload: string,
	card_id: Card_ID,
	source_marker, decision_targets_json: string,
	source_task_id, work_task_id: Task_ID,
	chain_id: Task_Chain_ID,
	agent_id, instance_id, agent_name: string,
	previous_assignee, previous_block: string,
	fix: bool,
	status: string, // assigned | returned | taken_back | stopped | cancelled
	attempt_no: int,
}

Attention_Assignment_Key :: enum {
	Request, Card, Source_Task, Work_Task, Instance, Agent,
}

Attention_Assignment_Target :: struct { kind, id: string, review: bool }
