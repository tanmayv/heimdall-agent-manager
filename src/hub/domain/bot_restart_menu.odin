package domain

// Temporary control metadata, not a conversation message. Scope hashes the
// active pairing, account, sender, activation and runtime configuration.
Bot_Restart_Menu :: struct {
	binding_id, code, scope, choices_json, provider_message_id: string,
	expires_at_ms: i64,
	consumed: bool,
}
