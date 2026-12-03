package contracts

// agent.lease.withdraw / POST /api/v1/agent-actions/lease/withdraw.
// The response has the lease-next shape (granted, with the replacement work pack).
Lease_Withdraw_Input :: struct {
	task_id: string `json:"task_id"`,
	reason:  string `json:"reason"`,
}
