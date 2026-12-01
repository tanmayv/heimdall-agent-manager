package domain

import "core:crypto/sha2"
import "core:encoding/hex"
import "core:strings"

// Secret links (docs/app-links.md). A visitor who has the token may open one published environment and
// nothing else. Only the token's hash is stored.

App_Link_ID :: distinct string

APP_LINK_TOKEN_PREFIX :: "applink_"
APP_LINK_TOKEN_BYTES :: 32
APP_LINKS_PER_ENV :: 20 // active ones
APP_LINK_HOURS_MAX :: 366 * 24

App_Link :: struct {
	link_id:        App_Link_ID,
	app_id:         App_ID,
	env_id:         App_Env_ID,
	owner_user_id:  User_ID,
	token_hash:     string,
	created_by:     App_Actor,
	created_at:     string,
	expires_at:     string, // "" is until revoked
	revoked_at:     string,
	last_opened_at: string,
}

App_Link_State :: enum {Active, Expired, Revoked}
@(rodata) APP_LINK_STATE_NAMES := [App_Link_State]string{.Active = "active", .Expired = "expired", .Revoked = "revoked"}

App_Link_Action :: enum {Created, Revoked, Opened, Refused}
@(rodata) APP_LINK_ACTION_NAMES := [App_Link_Action]string{.Created = "created", .Revoked = "revoked", .Opened = "opened", .Refused = "refused"}

// App_Link_Event is one audit entry. actor_kind is an App_Actor_Kind's name, or "visitor", who has no id.
App_Link_Event :: struct {
	link_id:              App_Link_ID,
	owner_user_id:        User_ID,
	action:               App_Link_Action,
	actor_kind, actor_id: string,
	client_ip:            string, // of a visitor
	at:                   string,
}

APP_LINK_VISITOR :: "visitor"

// app_link_state compares the Hub's timestamps, which all have one form and so sort as text.
app_link_state :: proc(link: App_Link, now: string) -> App_Link_State {
	if link.revoked_at != "" do return .Revoked
	if link.expires_at != "" && (now == "" || now >= link.expires_at) do return .Expired
	return .Active
}

app_link_token_valid :: proc(token: string) -> bool {
	if !strings.has_prefix(token, APP_LINK_TOKEN_PREFIX) || len(token) != len(APP_LINK_TOKEN_PREFIX) + 2 * APP_LINK_TOKEN_BYTES do return false
	for c in transmute([]byte)token[len(APP_LINK_TOKEN_PREFIX):] do if !(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'f') do return false
	return true
}

app_link_token_hash :: proc(token: string, allocator := context.temp_allocator) -> string {
	h: sha2.Context_256
	digest: [32]byte
	sha2.init_256(&h)
	sha2.update(&h, transmute([]byte)token)
	sha2.final(&h, digest[:])
	text, _ := hex.encode(digest[:], allocator)
	return string(text)
}

app_link_destroy :: proc(row: ^App_Link) {
	delete(string(row.link_id)); delete(string(row.app_id)); delete(string(row.env_id)); delete(string(row.owner_user_id))
	delete(row.token_hash); delete(row.created_by.id); delete(row.created_at); delete(row.expires_at); delete(row.revoked_at); delete(row.last_opened_at)
	row^ = {}
}

app_link_event_destroy :: proc(row: ^App_Link_Event) {
	delete(string(row.link_id)); delete(string(row.owner_user_id)); delete(row.actor_kind); delete(row.actor_id); delete(row.client_ip); delete(row.at)
	row^ = {}
}
