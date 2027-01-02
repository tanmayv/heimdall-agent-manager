package main

import "core:slice"
import "core:testing"

@(test)
test_chat_option_labels_keep_commas :: proc(t: ^testing.T) {
	check :: proc(t: ^testing.T, args, want: []string, loc := #caller_location) {
		got := collect_option_labels(args)
		defer delete(got)
		testing.expectf(t, slice.equal(got[:], want), "%v -> %v", args, got[:], loc = loc)
	}
	check(t, {"--options", "Staging,Production"}, {"Staging", "Production"})
	check(t, {"--options", "Yes, No"}, {"Yes", "No"})
	check(t, {"--options", "Yes, share it,Not now"}, {"Yes, share it", "Not now"})
	check(t, {"--option", "Yes, share it", "--option", "No,thanks"}, {"Yes, share it", "No,thanks"})
	check(t, {"--options", "Yes, share it", "--options", "No"}, {"Yes, share it", "No"})
	check(t, {"--options", `["Yes, share it","No"]`}, {"Yes, share it", "No"})
	check(t, {"--options", " , "}, {})
}
