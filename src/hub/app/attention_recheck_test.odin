package app

import "core:testing"
import "core:time"

@(test)
test_attention_recheck_is_full_at_startup_and_daily :: proc(t: ^testing.T) {
	start := time.tick_now()
	at :: proc(start: time.Tick, d: time.Duration) -> time.Tick { return time.tick_add(start, d) }
	daily := at(start, ATTENTION_FULL_CHECK_INTERVAL)

	testing.expect_value(t, attention_recheck_due(start, {}, {}), Attention_Recheck.Full)
	testing.expect_value(t, attention_recheck_due(at(start, 9 * time.Minute), start, daily), Attention_Recheck.None)
	testing.expect_value(t, attention_recheck_due(at(start, 10 * time.Minute), start, daily), Attention_Recheck.Changed)
	last := at(start, 24 * time.Hour - 10 * time.Minute)
	testing.expect_value(t, attention_recheck_due(at(start, 24 * time.Hour - time.Second), last, daily), Attention_Recheck.None)
	testing.expect_value(t, attention_recheck_due(at(start, 24 * time.Hour), last, daily), Attention_Recheck.Full)
	// After a failed full check the next passes stay cheap until the retry.
	retry := at(start, ATTENTION_FULL_CHECK_RETRY)
	testing.expect_value(t, attention_recheck_due(at(start, 20 * time.Minute), at(start, 10 * time.Minute), retry), Attention_Recheck.Changed)
	testing.expect_value(t, attention_recheck_due(at(start, time.Hour), at(start, 50 * time.Minute), retry), Attention_Recheck.Full)
}
