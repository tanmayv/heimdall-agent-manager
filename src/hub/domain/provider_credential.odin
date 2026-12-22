package domain

// Sealed provider credential (C3.3, migration 398, REQ-CLD-9). envelope is a vault v2
// token the hub cannot open (src/lib/vault/provider_credential.odin); version is the
// ETag clients send back in If-None-Match.
Provider_Credential :: struct {
	owner_user_id: User_ID,
	provider:      string,
	kind:          string, // oauth_token | api_key
	envelope:      string,
	version:       i64,
	updated_at:    string,
	updated_by:    string, // bridge:<bridge_id> | user:<user_id>
}

// One audit row (provider_credential_writes, written by the migration's triggers).
// It never carries the envelope.
Provider_Credential_Write :: struct {
	owner_user_id: User_ID,
	provider:      string,
	action:        string, // stored | replaced | deleted
	kind:          string,
	version:       i64,
	actor:         string,
	at:            string,
}
