package contracts

// Owner-only POST /api/v1/attention/{card_id}/assign.
// A request_id binds the exact request to one result within the owner's scope.
// The path identifies the source; never accept client-supplied source details.
Attention_Assign_Input :: struct {
	request_id: string,
	agent_id: string,
	chain_id: string,
	new_instance: ^Attention_New_Instance,
}

Attention_New_Instance :: struct {
	bridge_id: string,
	provider: string,
	model: string,
	provider_profile: string,
}

// POST /api/v1/attention/{card_id}/take-back. Naming the assignment makes
// retries safe even if the user has since created another one.
Attention_Take_Back_Input :: struct {
	request_id: string,
}
