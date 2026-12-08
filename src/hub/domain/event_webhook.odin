package domain

Event_Webhook :: struct {
 webhook_id, owner_user_id, name: string,
 dedupe_header: string,
 token_hash: string `json:"-"`,
 // Optional HMAC-SHA256 body signing: required when set. Shown once at issue.
 signing_secret: string `json:"-"`,
 signing_required: bool,
 enabled: bool,
 created_at, updated_at, last_received_at: string,
}
event_webhook_destroy :: proc(row: ^Event_Webhook) {
 delete(row.webhook_id); delete(row.owner_user_id); delete(row.name); delete(row.token_hash);delete(row.signing_secret)
 delete(row.dedupe_header);delete(row.created_at); delete(row.updated_at); delete(row.last_received_at)
 row^={}
}
event_webhooks_destroy :: proc(rows: []Event_Webhook) {
 for &row in rows do event_webhook_destroy(&row)
 delete(rows)
}
