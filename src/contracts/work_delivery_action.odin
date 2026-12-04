package contracts

// Internal Hub-to-bridge contract. Root and branch come from a scoped Hub
// lookup. The browser supplies only a confirmed target and a commit message.
Work_Delivery_Git_Command :: struct {
	type: string,
	command_id: string,
	root: string,
	branch: string,
	destination: string,
	action: string,
	target: string,
	message: string,
	preview: bool,
}

Work_Delivery_Git_Result :: struct {
	type: string,
	command_id: string,
	ok: bool,
	code: string,
	target: string,
}
