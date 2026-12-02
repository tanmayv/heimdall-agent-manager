package sqlite

import "core:sync"
import "core:testing"
import fairlock "odin_test:lib/fairlock"

@(test)
test_tx_gate_modes :: proc(t: ^testing.T) {
	modes := []string{"", "fair", "mutex"}
	for value in modes {
		use_mutex, ok := parse_db_lock(value)
		testing.expect(t, ok)
		testing.expect_value(t, use_mutex, value == "mutex")
		gate := Tx_Gate{use_mutex = use_mutex}
		token := tx_gate_lock(&gate)
		// The active gate is held. The unused alternative is still free.
		testing.expect(t, !tx_gate_probe(&gate))
		if use_mutex {
			free := fairlock.try_lock(&gate.fair)
			testing.expect(t, free)
			if free do fairlock.unlock(&gate.fair)
		} else {
			free := sync.mutex_try_lock(&gate.mutex)
			testing.expect(t, free)
			if free do sync.mutex_unlock(&gate.mutex)
		}
		tx_gate_unlock(&gate, token)
		testing.expect(t, tx_gate_probe(&gate))
	}
	_, ok := parse_db_lock("typo")
	testing.expect(t, !ok, "invalid configuration must not silently change the scheduler")
}
