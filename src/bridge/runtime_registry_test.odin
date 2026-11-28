#+build !windows
package main

import "base:runtime"
import "core:sync"

// Bridge tests share the process-global launch-record registry. A test that
// leaves a record behind, or wipes the registry while another test runs, makes
// unrelated tests order-dependent (REQ-TF-4: auto-update quiet checks saw a
// leftover "startup_wake_failed_bootstrap" launch; the wake-nudge test lost
// its record to a concurrent registry reset). A test that creates or inspects
// launch records swaps in an empty registry and restores the caller's on exit:
//
//	sync.mutex_lock(&bridge_test_config_mutex)
//	defer sync.mutex_unlock(&bridge_test_config_mutex)
//	launches := bridge_runtime_test_isolate_launches()
//	defer bridge_runtime_test_restore_launches(launches)
//
// Hold bridge_test_config_mutex around the pair: every test that creates launch
// records holds it, so the swap never hides another test's record. Instances
// stay shared (many tests use them without that lock, each under its own id).
bridge_runtime_test_isolate_launches :: proc() -> [dynamic]Bridge_Runtime_Launch {
	sync.mutex_lock(&bridge_runtime_mutex)
	defer sync.mutex_unlock(&bridge_runtime_mutex)
	saved := bridge_runtime_launches
	bridge_runtime_launches = make([dynamic]Bridge_Runtime_Launch, runtime.heap_allocator())
	return saved
}

// Drops whatever the test recorded (same depth as bridge_runtime_test_reset)
// and reinstates the registry saved by bridge_runtime_test_isolate_launches.
bridge_runtime_test_restore_launches :: proc(saved: [dynamic]Bridge_Runtime_Launch) {
	sync.mutex_lock(&bridge_runtime_mutex)
	defer sync.mutex_unlock(&bridge_runtime_mutex)
	delete(bridge_runtime_launches)
	bridge_runtime_launches = saved
}
