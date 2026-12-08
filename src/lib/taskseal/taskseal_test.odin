package taskseal

import "core:encoding/json"
import "core:strings"
import "core:testing"
import vault "odin_test:lib/vault"

@(test)
test_task_prose_seals_all_write_shapes_and_preserves_metadata :: proc(t: ^testing.T) {
	key: [32]byte
	key[0] = 1
	kr, key_ok := vault.keyring_from_single_key("owner", vault.Vault_Id{1,2,3,4,5,6,7,8}, 1, key[:])
	defer vault.keyring_wipe(&kr)
	if !testing.expect(t, key_ok) do return
	wire, parsed := object(`{"summary":"private handoff","handoff":{"decisions":["private choice"],"dead_ends":"private pitfall","next_steps":["private follow-up"],"metadata":{"status":"keep"}}}`)
	if !testing.expect(t, parsed) do return
	testing.expect(t, !lease(&wire, nil), "Hub must reject legacy plaintext on new writes")
	testing.expect(t, lease(&wire, &kr) && lease(&wire, nil))
	raw, err := json.marshal(wire, allocator=context.temp_allocator)
	testing.expect(t, err == nil && !strings.contains(string(raw), "private ") && strings.contains(string(raw), "keep"))
	summary, _ := wire["summary"].(json.String)
	plain, status := vault.open(string(summary), &kr, context.temp_allocator)
	testing.expect(t, status == .Ok && plain == "private handoff")

	raw_value, _ := json.parse_string(`[{"title":"title only","goal":null},{"title":"different title","goal":"top-level private","acceptance":["another private"],"brief":{"goal":"nested private","acceptance":["item private"]}}]`, allocator=context.temp_allocator)
	testing.expect(t, !proposal(raw_value, nil))
	testing.expect(t, proposal(raw_value, &kr) && proposal(raw_value, nil))
	body, marshal_err := json.marshal(raw_value, allocator=context.temp_allocator)
	testing.expect(t, marshal_err == nil && !strings.contains(string(body), " private"))
	items, _ := raw_value.(json.Array)
	first, _ := items[0].(json.Object)
	goal, _ := first["goal"].(json.String)
	read, opened := vault.open(string(goal), &kr, context.temp_allocator)
	testing.expect(t, opened == .Ok && read == "title only")
}

// F6: a proposal's description is sealed with the brief and refused in plain
// text by a validator; the title is sealed when a keyring is available.
@(test)
test_proposal_seals_description_and_title :: proc(t: ^testing.T) {
	key: [32]byte
	key[0] = 2
	kr, key_ok := vault.keyring_from_single_key("owner", vault.Vault_Id{1,2,3,4,5,6,7,8}, 1, key[:])
	defer vault.keyring_wipe(&kr)
	if !testing.expect(t, key_ok) do return

	plain_desc, _ := json.parse_string(`[{"title":"Visible title","goal":"g","description":"private description"}]`, allocator=context.temp_allocator)
	testing.expect(t, !proposal(plain_desc, nil), "validator refuses a plain description")
	testing.expect(t, proposal(plain_desc, &kr) && proposal(plain_desc, nil))
	items, _ := plain_desc.(json.Array)
	first, _ := items[0].(json.Object)
	desc, _ := first["description"].(json.String)
	title, _ := first["title"].(json.String)
	opened, status := vault.open(string(desc), &kr, context.temp_allocator)
	testing.expect(t, status == .Ok && opened == "private description")
	opened_title, title_status := vault.open(string(title), &kr, context.temp_allocator)
	testing.expect(t, title_status == .Ok && opened_title == "Visible title")

	// A plain title alone (sealed goal, no description) is still accepted.
	goal_token, _ := vault.seal_string("g", &kr, context.temp_allocator)
	no_desc, _ := json.parse_string(strings.concatenate({`[{"title":"Plain title","goal":"`, goal_token, `","description":null}]`}, context.temp_allocator), allocator=context.temp_allocator)
	testing.expect(t, proposal(no_desc, nil))
}

// F11: re-sealing proposals covers the description and title, so the bridge's
// reseal command can migrate them and the Hub accepts the sealed patch.
@(test)
test_proposal_projection_includes_description_and_title :: proc(t: ^testing.T) {
	key: [32]byte
	key[0] = 3
	kr, key_ok := vault.keyring_from_single_key("owner", vault.Vault_Id{1,2,3,4,5,6,7,8}, 1, key[:])
	defer vault.keyring_wipe(&kr)
	if !testing.expect(t, key_ok) do return
	row, parsed := object(`{"proposal":{"tasks":[{"title":"Legacy title","goal":"legacy goal","description":"legacy description","priority":"p1"}]},"other":"keep"}`)
	if !testing.expect(t, parsed) do return
	projected := project(row, .Proposal)
	patch := projected
	n, ok := transform(&patch, .Proposal, &kr)
	testing.expect(t, ok && n == 3, "goal, description and title are sealed")
	testing.expect(t, replacement_ok(project(row, .Proposal), patch), "Hub accepts the sealed patch")
	merged := merge_projection(row, patch)
	raw, _ := json.marshal(merged, allocator = context.temp_allocator)
	testing.expect(t, !strings.contains(string(raw), "legacy") && strings.contains(string(raw), `"priority":"p1"`) && strings.contains(string(raw), `"other":"keep"`), string(raw))
}
