#+build !windows
package main

import "core:testing"

// M2.2 (spec §5.12): the box forwarder's service list from the bridge; any
// malformed entry is skipped (the bridge decides what a name reaches).
@(test)
test_sandbox_forward_services_parse :: proc(t: ^testing.T) {
	got := sandbox_forward_services("db=5432, cache=6379,Bad=1,x=0,y=70000,=5,z,web-1=8080")
	testing.expect_value(t, len(got), 3)
	if len(got) == 3 {
		testing.expect(t, got[0].name == "db" && got[0].port == 5432, "db")
		testing.expect(t, got[1].name == "cache" && got[1].port == 6379, "cache")
		testing.expect(t, got[2].name == "web-1" && got[2].port == 8080, "web-1")
	}
	testing.expect_value(t, len(sandbox_forward_services("")), 0)
}
