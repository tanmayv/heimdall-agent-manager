package app

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import sqlite "odin_test:hub/repository/sqlite"
import metrics "odin_test:lib/metrics"
import natstest "odin_test:lib/natstest"

@(test)
test_graph_failed_startup_closes_sqlite_before_reopen :: proc(t: ^testing.T) {
	// Other app tests use the process-wide collector and telemetry registries;
	// run this test in a single-threaded, focused invocation.
	path := fmt.tprintf("%s/ham-pool-failed-start-%d-%d.db", os.temp_dir(context.temp_allocator), os.get_pid(), time.tick_now()._nsec)
	defer {
		_ = os.remove(path)
		_ = os.remove(fmt.tprintf("%s-wal", path))
		_ = os.remove(fmt.tprintf("%s-shm", path))
	}
	config := Hub_Config{
		database_path = path,
		migrations_dir = "src/hub/repository/sqlite/migrations",
		nats_url = natstest.testing_url(t),
		paddle_environment = "sandbox",
	}
	check_failure :: proc(t: ^testing.T, config: Hub_Config) {
		failed := new(App_Graph)
		defer free(failed)
		ok, message := build_graph(failed, config)
		if !testing.expect(t, !ok) {
			shutdown_graph(failed)
			return
		}
		testing.expect(t, message != "")
		testing.expect(t, failed.db.db == nil && failed.read_pool.main == nil && failed.read_pool.checkpoint_db == nil,
			"failed graph must not retain a main or checkpoint handle")
		testing.expect(t, failed.sqlite_billing.conn.db == nil && failed.sqlite_billing.read_conn.db == nil,
			"failed graph must close both dedicated billing handles")
		testing.expect(t, failed.sqlite_bridge_commit.conn.db == nil && failed.sqlite_vault_directory_write.conn.db == nil,
			"late failure must close the dedicated bridge and vault writers")
		expo := strings.builder_make(context.temp_allocator)
		metrics.gather(metrics.init_global(), &expo)
		testing.expect(t, !strings.contains(strings.to_string(expo), "heimdall_users "),
			"failed graph must detach its database collector")
	}
	bad := config
	bad.paddle_environment = "not-a-paddle-environment"
	check_failure(t, bad)
	bad = config
	bad.budgets_json = "{" // fails after the dedicated billing handles opened
	check_failure(t, bad)
	bad = config
	bad.retention_modes = "invalid" // fails after the bridge-log writer started
	check_failure(t, bad)

	reopened := new(App_Graph)
	defer free(reopened)
	ok, message := build_graph(reopened, config)
	if !testing.expect(t, ok, message) do return
	defer shutdown_graph(reopened)
	stmt: sqlite.sqlite3_stmt
	rc := sqlite.sqlite3_prepare_v2(reopened.db.db, "SELECT 1;", -1, &stmt, nil)
	defer sqlite.sqlite3_finalize(stmt)
	testing.expect(t, rc == sqlite.SQLITE_OK && stmt != nil && sqlite.sqlite3_db_handle(stmt) != reopened.db.db,
		"same-process reopen must route to the new pool")
}
