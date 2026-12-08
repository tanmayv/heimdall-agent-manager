package contracts

// A Hub command that runs, writes, deletes or approves something on a bridge carries
// SEALED_OP_FIELD: an opaque vault-sealed document from the user's unlocked device
// (src/bridge/sealed_op.odin opens it; src/ui/api/sealedOp.ts makes it). The Hub only
// relays it, bounded by SEALED_OP_MAX_BYTES.
SEALED_OP_FIELD :: "sealed_op"
SEALED_OP_MAX_BYTES :: 1024 * 1024

// sealed_op_relayable reports whether a client-supplied sealed_op may be relayed:
// empty (the bridge then refuses) or a bounded single-line vault token.
sealed_op_relayable :: proc(sealed: string) -> bool {
	if len(sealed) > SEALED_OP_MAX_BYTES do return false
	for i in 0 ..< len(sealed) {
		c := sealed[i]
		if c < 0x21 || c > 0x7e || c == '"' || c == '\\' do return false
	}
	return true
}
