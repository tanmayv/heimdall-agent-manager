package main

// REQ-NMU-3 (bridge half of U1): connector jobs get their own dispatch lane, an
// expired queued job is dropped without a worker, and verified keystore state is
// reused until the keystore changes.
//   odin test src/bridge -collection:odin_test=src -define:ODIN_TEST_NAMES=main.test_mcp_lane_...

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import vault "odin_test:lib/vault"

@(private = "file")
Mcp_Lane_Saved :: struct {
	queues: [8][dynamic]Bridge_Dispatch_Job,
	outputs: [dynamic]Bridge_Dispatch_Output,
	claims: [dynamic]Bridge_Dispatch_Claim,
	keys: [dynamic]string,
	metrics: Bridge_Dispatch_Metrics,
	owned, cost, outbox: int,
}

@(private = "file")
mcp_lane_queues :: proc() -> [8]^[dynamic]Bridge_Dispatch_Job {
	return {&bridge_dispatch_lifecycle, &bridge_dispatch_interactive, &bridge_dispatch_background, &bridge_dispatch_exclusive, &bridge_dispatch_general_io, &bridge_dispatch_shell, &bridge_dispatch_model_discovery, &bridge_dispatch_mcp}
}

// Swap every process-global dispatch table for an empty one (restored by
// mcp_lane_restore), so the test uses the production enqueue/take/finish paths
// without the permanent worker threads.
@(private = "file")
mcp_lane_isolate :: proc() -> Mcp_Lane_Saved {
	s: Mcp_Lane_Saved
	for q, i in mcp_lane_queues() { s.queues[i] = q^; q^ = make([dynamic]Bridge_Dispatch_Job, runtime.default_allocator()) }
	s.outputs, s.claims, s.keys, s.metrics = bridge_dispatch_outputs, bridge_dispatch_claims, bridge_dispatch_active_keys, bridge_dispatch_metrics
	s.owned, s.cost, s.outbox = bridge_dispatch_owned_bytes, bridge_dispatch_queued_cost, bridge_dispatch_outbox_bytes
	bridge_dispatch_outputs = make([dynamic]Bridge_Dispatch_Output, runtime.default_allocator())
	bridge_dispatch_claims = make([dynamic]Bridge_Dispatch_Claim, runtime.default_allocator())
	bridge_dispatch_active_keys = make([dynamic]string, runtime.default_allocator())
	bridge_dispatch_metrics = {}
	bridge_dispatch_owned_bytes, bridge_dispatch_queued_cost, bridge_dispatch_outbox_bytes = 0, 0, 0
	return s
}

@(private = "file")
mcp_lane_free_job :: proc(job: Bridge_Dispatch_Job) {
	delete(job.text, runtime.default_allocator()); delete(job.command_id, runtime.default_allocator())
	delete(job.command_type, runtime.default_allocator()); delete(job.ordering_key, runtime.default_allocator())
}

@(private = "file")
mcp_lane_restore :: proc(s: ^Mcp_Lane_Saved) {
	for q, i in mcp_lane_queues() {
		for job in q^ do mcp_lane_free_job(job)
		delete(q^)
		q^ = s.queues[i]
	}
	for o in bridge_dispatch_outputs do delete(o.text, runtime.default_allocator())
	for c in bridge_dispatch_claims { delete(c.command_id, runtime.default_allocator()); delete(c.result_json, runtime.default_allocator()) }
	for k in bridge_dispatch_active_keys do delete(k, runtime.default_allocator())
	delete(bridge_dispatch_outputs); delete(bridge_dispatch_claims); delete(bridge_dispatch_active_keys)
	bridge_dispatch_outputs, bridge_dispatch_claims, bridge_dispatch_active_keys, bridge_dispatch_metrics = s.outputs, s.claims, s.keys, s.metrics
	bridge_dispatch_owned_bytes, bridge_dispatch_queued_cost, bridge_dispatch_outbox_bytes = s.owned, s.cost, s.outbox
}

// Queue a command the way bridge_command_dispatch admits it: its spec's class,
// cost and claim, charged to the shared budgets.
@(private = "file")
mcp_lane_enqueue :: proc(command_type, command_id: string, deadline_ns: i64, generation: i64 = 1) {
	spec, ok := bridge_command_spec(command_type)
	assert(ok && spec.queued)
	text := strings.concatenate({`{"type":"`, command_type, `","command_id":"`, command_id, `"}`}, runtime.default_allocator())
	job := Bridge_Dispatch_Job{
		text = text, command_id = strings.clone(command_id, runtime.default_allocator()),
		command_type = strings.clone(command_type, runtime.default_allocator()), ordering_key = "",
		class = spec.class, generation = generation, deadline_ns = deadline_ns,
		enqueued_ns = time.to_unix_nanoseconds(time.now()), owned_bytes = len(text) + len(command_id) + len(command_type), cost_units = spec.cost_units,
	}
	sync.mutex_lock(&bridge_dispatch_mu)
	defer sync.mutex_unlock(&bridge_dispatch_mu)
	bridge_command_dispatch_enqueue_locked(job)
	append(&bridge_dispatch_claims, Bridge_Dispatch_Claim{command_id = strings.clone(command_id, runtime.default_allocator()), state = .Queued})
	bridge_command_dispatch_account_job_locked(job, 1)
	bridge_dispatch_queued_cost += spec.cost_units
}

@(test)
test_mcp_lane_is_separate_from_interactive_and_has_four_workers :: proc(t: ^testing.T) {
	spec, ok := bridge_command_spec("mcp_transform")
	testing.expect(t, ok && spec.class == .MCP && spec.queued, "connector jobs run on the MCP lane")
	mcp_workers := 0
	for class in BRIDGE_DISPATCH_WORKER_CLASSES {
		if class == .MCP do mcp_workers += 1
	}
	testing.expect(t, mcp_workers >= 4, "one connector's four parallel reads start together")
	testing.expect_value(t, BRIDGE_DISPATCH_WORKER_CLASSES[len(BRIDGE_DISPATCH_WORKER_CLASSES) - 1], Bridge_Command_Class.Model_Discovery)
	// Nothing else shares the lane: every other queued command keeps its old class.
	for command_type in ([]string{"notify_task_nudge", "task_chain_search", "instance.probe", "acp_send_now_batch", "permission_decision", "bot_deliver"}) {
		other, other_ok := bridge_command_spec(command_type)
		testing.expectf(t, other_ok && other.class == .Interactive, "%s stays Interactive", command_type)
	}
	// A full Interactive queue does not refuse a connector job.
	testing.expect_value(t, bridge_command_dispatch_admission_scope(.Interactive, 48, BRIDGE_DISPATCH_INTERACTIVE_LIMIT, 0, 0, 64, queued_cost = 96, incoming_cost = 2), "interactive")
	testing.expect_value(t, bridge_command_dispatch_admission_scope(.MCP, 48, 0, 0, 0, 64, queued_cost = 96, incoming_cost = 2), "")
	testing.expect_value(t, bridge_command_dispatch_admission_scope(.MCP, 80, BRIDGE_DISPATCH_MCP_LIMIT, 0, 0, 64), "mcp")
}

// The U1 burst: four parallel connector reads arrive behind a flood of nudges and
// searches while both Interactive workers are stuck. All four must start at once
// on the MCP workers, far inside the hub's 1.5 s wait.
@(test)
test_mcp_lane_four_reads_start_under_a_flood_of_nudges :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, !bridge_dispatch_initialized, "no permanent worker threads in tests") do return
	saved := mcp_lane_isolate()
	defer mcp_lane_restore(&saved)

	far := time.to_unix_nanoseconds(time.now()) + i64(30 * time.Second)
	for i in 0 ..< 40 {
		command_type := "notify_task_nudge" if i % 2 == 0 else "task_chain_search"
		mcp_lane_enqueue(command_type, fmt.tprintf("cmd_flood_%d", i), far)
	}
	reads: [4]string = {"mcp_read_bridges", "mcp_read_projects", "mcp_read_agents", "mcp_read_chains"}
	for id in reads do mcp_lane_enqueue("mcp_transform", id, far)

	// No Interactive consumer runs (both stuck); only the four MCP workers.
	start := time.tick_now()
	fixtures: [4]Dispatch_Wait_Test
	threads: [4]^thread.Thread
	for i in 0 ..< 4 {
		fixtures[i].class = .MCP
		threads[i] = thread.create_and_start_with_data(&fixtures[i], dispatch_wait_test_worker)
	}
	complete := false
	for time.tick_since(start) < 1500 * time.Millisecond {
		complete = true
		for &f in fixtures do complete = complete && sync.atomic_load(&f.done)
		if complete do break
		time.sleep(time.Millisecond)
	}
	elapsed := time.tick_since(start)
	testing.expectf(t, complete, "all four connector reads started within 1.5 s (took %v)", elapsed)
	sync.mutex_lock(&bridge_dispatch_mu)
	for &ready in bridge_dispatch_ready do sync.cond_broadcast(&ready)
	interactive_left := len(bridge_dispatch_interactive)
	mcp_left := len(bridge_dispatch_mcp)
	sync.mutex_unlock(&bridge_dispatch_mu)
	for th in threads { thread.join(th); thread.destroy(th) }
	testing.expect_value(t, interactive_left, 40)
	testing.expect_value(t, mcp_left, 0)
}

@(test)
test_mcp_lane_drops_an_expired_job_without_a_worker :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, !bridge_dispatch_initialized, "no permanent worker threads in tests") do return
	saved := mcp_lane_isolate()
	defer mcp_lane_restore(&saved)

	now := time.to_unix_nanoseconds(time.now())
	mcp_lane_enqueue("mcp_transform", "mcp_expired_a", now - i64(time.Millisecond), generation = 5)
	mcp_lane_enqueue("mcp_transform", "mcp_live", now + i64(30 * time.Second), generation = 5)
	mcp_lane_enqueue("mcp_transform", "mcp_expired_b", now - i64(time.Second), generation = 5)
	sync.mutex_lock(&bridge_dispatch_mu)
	queued_bytes := bridge_dispatch_owned_bytes
	sync.mutex_unlock(&bridge_dispatch_mu)

	// One take: both expired jobs leave the queue and the live one is handed out.
	job, ok := bridge_command_dispatch_take(.MCP)
	if !testing.expect(t, ok, "the live job is taken") do return
	testing.expect_value(t, job.command_id, "mcp_live")
	sync.mutex_lock(&bridge_dispatch_mu)
	testing.expect_value(t, len(bridge_dispatch_mcp), 0)
	testing.expect_value(t, bridge_dispatch_metrics.deadline_expired, u64(2))
	testing.expect_value(t, bridge_dispatch_metrics.completed, u64(0))
	testing.expect_value(t, len(bridge_dispatch_outputs), 2)
	for out in bridge_dispatch_outputs {
		testing.expect(t, strings.contains(out.text, "deadline_exceeded") && out.generation == 5 && !out.sensitive, "the hub still gets the terminal deadline answer")
	}
	for claim in bridge_dispatch_claims {
		want := Bridge_Dispatch_Claim_State.Running if claim.command_id == "mcp_live" else Bridge_Dispatch_Claim_State.Completed
		testing.expectf(t, claim.state == want && claim.result_json == "", "%s claim is %v", claim.command_id, claim.state)
	}
	testing.expect(t, bridge_dispatch_owned_bytes < queued_bytes && bridge_dispatch_owned_bytes == job.owned_bytes, "dropped jobs release their bytes")
	testing.expect_value(t, bridge_dispatch_queued_cost, job.cost_units)
	sync.mutex_unlock(&bridge_dispatch_mu)
	worker: Bridge_Dispatch_Worker
	bridge_command_dispatch_finish(&worker, &job)

	// Expired only: nothing is handed to a worker at all.
	mcp_lane_enqueue("mcp_transform", "mcp_expired_c", now - i64(time.Millisecond))
	_, got := bridge_command_dispatch_take(.MCP)
	testing.expect(t, !got, "an expired job never reaches a worker")
	sync.mutex_lock(&bridge_dispatch_mu)
	testing.expect_value(t, len(bridge_dispatch_mcp), 0)
	testing.expect_value(t, bridge_dispatch_metrics.deadline_expired, u64(3))
	testing.expect_value(t, bridge_dispatch_owned_bytes, 0)
	testing.expect_value(t, bridge_dispatch_queued_cost, 0)
	sync.mutex_unlock(&bridge_dispatch_mu)
}

// The queue budget is the job's signed deadline when that comes first.
@(test)
test_mcp_lane_reads_the_signed_job_deadline :: proc(t: ^testing.T) {
	job := vault.Control_Job{request_id = "req_1", payload = `{"deadline_ms":999,"x":"\"deadline_ms\":7"}`, deadline_ms = 1793430004000, consent = `{"deadline_ms":5}`}
	frame, err := json.marshal(struct {type, command_id: string, job: vault.Control_Job}{"mcp_transform", "req_1", job}, allocator = context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	ns, found := bridge_mcp_signed_deadline_ns(string(frame))
	testing.expect(t, found)
	testing.expect_value(t, ns, i64(1793430004000) * i64(time.Millisecond))
	for bad in ([]string{`{"type":"mcp_transform"}`, `{"job":{"deadline_ms":-4}}`, `{"job":{"deadline_ms":"4"}}`, `{"job":{"deadline_ms":1234567890123456789}}`}) {
		_, ok := bridge_mcp_signed_deadline_ns(bad)
		testing.expectf(t, !ok, "%s has no usable deadline", bad)
	}
}

// The keystore generation moves on lock, unlock and floor writes, and the cached
// epoch floor is re-read exactly when it moves.
@(test)
test_mcp_lane_floor_cache_follows_the_keystore_generation :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&keystore_test_mutex)
	defer sync.mutex_unlock(&keystore_test_mutex)
	id, _ := keystore_test_bridge_ids()
	testing.expect(t, bridge_keystore_set_hub("https://hub.example"), "bind a hub scope")
	defer { keystore_lock_and_purge(id); _ = keystore_delete_identity_key(id); _ = bridge_keystore_set_hub("") }

	first := Epoch_Floor{floor_epoch = 1}
	if !testing.expect(t, keystore_store_epoch_floor(id, &first), "store a floor") do return
	cache: Bridge_Mcp_Floor_Cache
	g := keystore_generation()
	a, st := bridge_mcp_read_epoch_floor(&cache, id, g)
	testing.expect(t, st == .Found && a.floor_epoch == 1)
	b, st2 := bridge_mcp_read_epoch_floor(&cache, id, keystore_generation())
	testing.expect(t, st2 == .Found && b.floor_epoch == 1)
	testing.expect(t, cache.hits == 1 && cache.misses == 1, "an unchanged keystore is read once")

	// Rotation / unseal rewrites the floor: the next job re-reads it.
	second := Epoch_Floor{floor_epoch = 2}
	testing.expect(t, keystore_store_epoch_floor(id, &second))
	testing.expect(t, keystore_generation() != g, "a floor write moves the generation")
	c, _ := bridge_mcp_read_epoch_floor(&cache, id, keystore_generation())
	testing.expect_value(t, c.floor_epoch, u32(2))
	testing.expect_value(t, cache.misses, u64(2))

	// Lock (and the wipe of the memory keyring) moves it too.
	before_lock := keystore_generation()
	keystore_lock_and_purge(id)
	testing.expect(t, keystore_generation() != before_lock, "lock moves the generation")
	before_wipe := keystore_generation()
	keystore_wipe_in_memory_vault_key()
	testing.expect(t, keystore_generation() != before_wipe, "wiping the memory keyring moves the generation")
	_, _ = bridge_mcp_read_epoch_floor(&cache, id, keystore_generation())
	testing.expect_value(t, cache.misses, u64(3))
}
