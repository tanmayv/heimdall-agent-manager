package contracts

import "core:testing"

// Send now's needs are runtime data: every valid transport declares them, and
// an unknown transport supports nothing.
@(test)
runtime_transport_capabilities_declare_send_now :: proc(t: ^testing.T) {
	testing.expect(t, runtime_transport_capabilities("acp").send_now == .Members, "ACP delivers bodies: explicit members")
	testing.expect(t, runtime_transport_capabilities("pty").send_now == .Notice, "PTY reads its conversation: no members")
	testing.expect(t, runtime_transport_capabilities("tmux").send_now == .Unsupported)
	testing.expect(t, runtime_transport_capabilities("").send_now == .Unsupported)
	for name in ([]string{"pty", "acp"}) {
		testing.expect(t, runtime_transport_valid(name) && runtime_transport_capabilities(name).send_now != .Unsupported, name)
	}
	testing.expect_value(t, RUNTIME_SEND_NOW_WIRE[.Members], "members")
	testing.expect_value(t, RUNTIME_SEND_NOW_WIRE[.Notice], "notice")
}

// The per-behaviour capabilities that replaced transport compares in shared
// Hub and Bridge code (G9). Pinned per transport: ACP has every one but
// sandbox_launch, PTY only sandbox_launch (M1.2: sandbox launches are PTY only),
// and an unknown or unrecorded transport none, so it keeps the legacy (PTY)
// path at each site.
@(test)
runtime_transport_capabilities_pin_each_behaviour :: proc(t: ^testing.T) {
	acp := runtime_transport_capabilities("acp")
	acp_expected := Runtime_Transport_Capabilities{
		send_now = .Members, requires_recipe = true, explicit_launch_epoch = true, owns_activity = true,
		session_ready_gate = true, protocol_startup = true, pipe_hosted = true, delivers_inputs = true,
		streams_assistant_segments = true, skips_extension_hooks = true, supports_live_voice = true,
	}
	testing.expect_value(t, acp, acp_expected)
	testing.expect_value(t, runtime_transport_capabilities("pty"), Runtime_Transport_Capabilities{send_now = .Notice, sandbox_launch = true})
	testing.expect_value(t, runtime_transport_capabilities(""), Runtime_Transport_Capabilities{})
	testing.expect_value(t, runtime_transport_capabilities("tmux"), Runtime_Transport_Capabilities{})
	// Absent legacy values are PTY.
	testing.expect_value(t, runtime_transport_capabilities(runtime_transport_or_pty("")), runtime_transport_capabilities("pty"))
}

// Every Send now outcome but Delivered has a cause the Hub maps back, and a
// batch error; Failed is the fallback for an unknown cause.
@(test)
runtime_send_now_outcomes_round_trip_through_their_cause :: proc(t: ^testing.T) {
	for o in Runtime_Send_Now_Outcome {
		if o == .Delivered do continue
		testing.expect(t, RUNTIME_SEND_NOW_CAUSE[o] != "" && RUNTIME_SEND_NOW_BATCH_ERROR[o] != "")
		testing.expect(t, runtime_send_now_outcome_from_cause(RUNTIME_SEND_NOW_CAUSE[o]) == o)
	}
	testing.expect(t, runtime_send_now_outcome_from_cause("something_else") == .Failed)
	testing.expect(t, runtime_send_now_outcome_from_cause("") == .Failed)
	testing.expect(t, runtime_send_now_outcome_queued(.Held))
	testing.expect(t, !runtime_send_now_outcome_queued(.Not_Running) && !runtime_send_now_outcome_queued(.Failed))
	testing.expect_value(t, RUNTIME_SEND_NOW_BATCH_ERROR[.Not_Running], "agent_stopped")
}

// The one spelling of the transport names: shared code parses with these
// instead of comparing literals (G9). The canonical value is the table's own
// static literal, so a caller may keep it without owning a copy.
@(test)
runtime_transport_canonical_is_the_only_parser :: proc(t: ^testing.T) {
	for name in ([]string{"pty", "acp"}) {
		got := runtime_transport_canonical(name)
		testing.expect_value(t, got, name)
		testing.expect(t, raw_data(got) == raw_data(runtime_transport_canonical(name)), "static literal")
		testing.expect(t, runtime_transport_valid(name))
	}
	for name in ([]string{"", "PTY", "acp ", "tmux"}) {
		testing.expect_value(t, runtime_transport_canonical(name), "")
		testing.expect(t, !runtime_transport_valid(name), name)
	}
}
