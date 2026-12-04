package eventinbox

import "base:runtime"
import retry "odin_test:hub/service/pipelineretry"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import nats "odin_test:lib/nats"

Runtime :: struct {
	diagnostics: retry.State,
	service:         ^Service,
	worker:          ^thread.Thread,
	stopping:        i32,
	connection:      ^nats.Connection,
	advisory:        ^nats.Pull,
 advisory_signals: ^nats.Core_Subscription,
 advisory_worker: ^thread.Thread,
 advisory_stopping: i32,
 advisory_failed: i32, // 0, or the advisory signal worker's failing natsStatus
	// advisory_retry: after a failed advisory bind, no new attempt before this tick.
	advisory_retry: time.Tick,
	provisioned:     map[string]Provisioned_Consumer,
	cache_allocator: mem.Allocator,
	last_prune:      time.Tick,
	notifications: map[string]Notification_State,
	notice_reconcile: time.Tick,
 subscriptions_ready: bool,
 subscription_cache_changed: bool,
 subscription_revision: i64,
 subscription_reconcile: time.Tick,
 subscription_cache: map[string]Cached_Chain,
 subscription_rows: []domain.Event_Subscription, // Borrowed strings; owned outer cache array.
	// pass_failed is set by any failure in the current pass, fatal or degraded.
	pass_failed: bool,
	metrics: ^Reconcile_Metrics, // nil disables metrics (tests); start uses the Hub's.
}
Provisioned_Consumer :: struct {
	key, fingerprint: string,
}
ADVISORY_STREAM :: "HEIM_EVENT_ADVISORIES"
ADVISORY_CONSUMER :: "hub_event_dlq"
ADVISORY_SUBJECT :: "$JS.EVENT.ADVISORY.CONSUMER.MAX_DELIVERIES.HEIM_EVENTS.>"
start :: proc(r: ^Runtime, s: ^Service) {
	if r.worker != nil do return
	context.allocator = runtime.heap_allocator()
	r.service = s
	if r.metrics == nil do r.metrics = &reconcile_metrics
	clear_provisioned(r)
	r.cache_allocator = runtime.heap_allocator()
	// Runtime and HTTP use independent connections. Service config is immutable.
	s.options.url = strings.clone(s.options.url)
	s.options.creds_file = strings.clone(s.options.creds_file)
	s.options.ca_file = strings.clone(s.options.ca_file)
	r.stopping = 0
	r.worker = thread.create_and_start_with_data(r, runtime_entry, init_context = context)
}
stop :: proc(r: ^Runtime) {
	if r.worker == nil do return
	sync.atomic_store(&r.stopping, 1)
 wake(r.service)
	thread.join(r.worker); thread.destroy(r.worker); r.worker = nil
	context.allocator = runtime.heap_allocator()
	delete(r.service.options.url); delete(r.service.options.creds_file); delete(r.service.options.ca_file)
	r.service.options = {}
}
runtime_disconnect :: proc(r: ^Runtime) {
	sync.atomic_store(&r.advisory_stopping,1)
 if r.advisory_signals!=nil do _ = nats.core_unsubscribe(r.advisory_signals)
 if r.advisory_worker!=nil {
  thread.join(r.advisory_worker); thread.destroy(r.advisory_worker); r.advisory_worker=nil
 }
 nats.core_destroy(r.advisory_signals); r.advisory_signals=nil
 nats.pull_destroy(r.advisory); r.advisory = nil
	nats.destroy(r.connection); r.connection = nil
	clear_provisioned(r)
	r.notice_reconcile = {}
 clear_subscription_cache(r)
}
runtime_entry :: proc(data: rawptr) {
	r := (^Runtime)(data)
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil do return
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	defer runtime_disconnect(r)
	defer clear_notifications(r)
	defer clear_notice_dirty(r.service)

 backoff := time.Second
 for sync.atomic_load(&r.stopping) == 0 {
  consume_wake(r.service)
  ok := reconcile(r)
  if !ok {runtime_disconnect(r)} else {backoff=time.Second}
  free_all(context.allocator)
  delay := runtime_wait_delay(r, time.tick_now())
  if !ok {
   delay=retry.jitter(backoff,u64(time.tick_now()._nsec))
   backoff=min(backoff*2,5*time.Second)
  }
  wait_for_wake(r, delay)
 }

}
// nats_detail formats the client's error for a log line. Call it right after
// the failing call: the description is the thread's last client error.
nats_detail :: proc(err: nats.Error, where_: string) -> string {
	return fmt.tprintf("%s error=%q", where_, nats_error_text(err))
}
// Persist advisories in their own stream before any pull consumer is created.
// A core subscription alone could lose max-delivery notices across hub restarts.
// Only the connection, the advisory stream and the advisory signal
// subscription are required. The advisory consumer is degraded when it fails:
// the pass continues without draining dead letters and retries it next pass.
runtime_connect :: proc(r: ^Runtime) -> bool {
	if r.connection != nil {
		if failed := sync.atomic_load(&r.advisory_failed); failed != 0 {
			// The worker's thread-local nats.c text is not readable here.
			return inbox_failed(r, .Bind, failed, 0, fmt.tprintf("subject=%s advisory signal subscription failed error=%q", ADVISORY_SUBJECT, nats.error_text({status = failed})))
		}
		if r.advisory == nil {
			// A broken advisory durable costs one request per reconcile
			// interval, not one per wake; the pass still counts as degraded.
			if time.tick_now()._nsec >= r.advisory_retry._nsec {bind_advisory_consumer(r)} else {r.pass_failed = true}
		}
		return true
	}
	conn, err := nats.connect(r.service.options)
	if err.status != 0 do return inbox_failed(r, .Connect, err.status, err.jetstream, nats_detail(err, "connect"))
	r.connection = conn
	if serr := prepare_advisories(conn); serr.status != 0 do return inbox_failed(r, .Stream, serr.status, serr.jetstream, nats_detail(serr, "stream=" + ADVISORY_STREAM))
	hints, herr := nats.core_subscribe(conn, ADVISORY_SUBJECT)
	if herr.status != 0 do return inbox_failed(r, .Bind, herr.status, herr.jetstream, nats_detail(herr, "subject=" + ADVISORY_SUBJECT))
	r.advisory_signals = hints
	sync.atomic_store(&r.advisory_stopping, 0)
	sync.atomic_store(&r.advisory_failed, 0)
	{
		// The Thread record and inherited context must outlive the runtime pass arena.
		context.allocator = runtime.heap_allocator()
		context.temp_allocator = context.allocator
		r.advisory_worker = thread.create_and_start_with_data(r, advisory_signal_entry, init_context = context)
	}
	bind_advisory_consumer(r)
	return true
}
bind_advisory_consumer :: proc(r: ^Runtime) {
	where_ :: "stream=" + ADVISORY_STREAM + " consumer=" + ADVISORY_CONSUMER
	err := nats.consumer_add(
		r.connection,
		{
			stream = ADVISORY_STREAM,
			durable = ADVISORY_CONSUMER,
			ack_wait_ns = i64(time.Second),
			max_deliver = 0x7fffffffffffffff,
		},
	)
	if err.status == 0 {
		pull, perr := nats.pull_bind(r.connection, ADVISORY_STREAM, ADVISORY_CONSUMER)
		if perr.status == 0 {r.advisory = pull; return}
		err = perr
	}
	_ = inbox_failed(r, .Advisory_Consumer, err.status, err.jetstream, nats_detail(err, where_))
	r.advisory_retry = time.tick_now()
	r.advisory_retry._nsec += i64(reconcile_interval(r.service))
}
// drop_advisory releases the advisory pull after a drain failure; the next
// pass binds it again. Unacked advisories are redelivered by the server.
drop_advisory :: proc(r: ^Runtime) {
	nats.pull_destroy(r.advisory); r.advisory = nil
}

// Cache allocations outlive the per-pass scratch arena. Entries are removed
// when subscriptions disappear and all cache memory is freed on disconnect.
clear_provisioned :: proc(r: ^Runtime) {
	if r.provisioned == nil do return
	context.allocator = r.cache_allocator
	for _, entry in r.provisioned {delete(entry.key); delete(entry.fingerprint)}
	delete(r.provisioned)
	r.provisioned = nil
}

cache_provisioned :: proc(r: ^Runtime, name, fingerprint: string) {
	if r.cache_allocator.procedure == nil do r.cache_allocator = context.allocator
	context.allocator = r.cache_allocator
	if r.provisioned == nil do r.provisioned = make(map[string]Provisioned_Consumer)
	if old, found := r.provisioned[name]; found {
		delete(old.fingerprint)
		r.provisioned[name] = Provisioned_Consumer{old.key, strings.clone(fingerprint)}
	} else {
		key := strings.clone(name)
		r.provisioned[key] = Provisioned_Consumer{key, strings.clone(fingerprint)}
	}
}
forget_provisioned :: proc(r: ^Runtime, name: string) {
	context.allocator = r.cache_allocator
	if entry, found := r.provisioned[name]; found {
		delete_key(&r.provisioned, name)
		delete(entry.key); delete(entry.fingerprint)
	}
}
// reconcile runs one pass. While connected, notify_pending always runs:
// a row's provisioning, a queued deletion or the advisory consumer failing is
// logged with its NATS error, counted, and skipped (degraded), never a reason
// to disconnect. Only connection, database and notification failures end the
// pass early; the caller then reconnects with backoff.
reconcile :: proc(r: ^Runtime) -> bool {
	r.pass_failed = false
	if r.cache_allocator.procedure == nil do r.cache_allocator = runtime.heap_allocator()
	if !runtime_connect(r) do return false
	s := r.service
	uow, began, _ := iface.unit_of_work_begin(s.factory)
	if !began do return inbox_failed(r, .Read)
	repo := uow.repos.event_subscriptions
	prune_due := r.last_prune._nsec == 0 || time.tick_since(r.last_prune) >= time.Minute
	if prune_due {
		before := platform.format_rfc3339_utc(time.time_add(time.now(), -14 * 24 * time.Hour))
		if perr := repo.prune(repo.ctx, before); perr.code != .None {iface.unit_of_work_rollback(&uow); return inbox_failed(r, .Read, i32(perr.code), 0, "prune")}
	}
	if !refresh_subscription_cache(r, repo, time.tick_now()) {
		iface.unit_of_work_rollback(&uow); return inbox_failed(r, .Read, 0, 0, "subscriptions")
	}
	rows := cached_subscription_rows(r)
	deleted, derr := repo.deletions(repo.ctx)
	if derr.code != .None {iface.unit_of_work_rollback(&uow); return inbox_failed(r, .Read, i32(derr.code), 0, "deletions")}
	committed, _ := iface.unit_of_work_commit(&uow)
	defer {for name in deleted do delete(name); delete(deleted)}
	if !committed do return inbox_failed(r, .Commit)
	if prune_due do r.last_prune = time.tick_now()
	if r.subscription_cache_changed {
		active := make(map[string]bool)
		defer delete(active)
		// No JetStream API request for an unchanged row on a healthy connection.
		for row in rows {
			active[row.consumer_name] = true
			fingerprint := consumer_fingerprint(s, row)
			if prior, found := r.provisioned[row.consumer_name]; found && prior.fingerprint == fingerprint do continue
			live, provision_err, failure := provision_consumer(s, r.connection, row)
			if provision_err.code != .None {
				// Not cached: retried at the next change or full reconcile. A
				// conflicting durable that exists is still scanned by notify_pending,
				// while HTTP events next answers unavailable for it until fixed.
				stage := retry.Stage.Fence if failure.step == .Fence else retry.Stage.Consumer
				_ = inbox_failed(r, stage, failure.err.status, failure.err.jetstream, provision_detail(row, failure))
				continue
			}
			if live {
				cache_provisioned(r, row.consumer_name, fingerprint)
				// Share it with HTTP pulls, which then never provision this consumer.
				remember_consumer(s, row.consumer_name, fingerprint)
			}
		}
		forgotten := make([dynamic]string)
		defer delete(forgotten)
		for name in r.provisioned do if !active[name] do append(&forgotten, name)
		for name in forgotten {
			forget_consumer(s, name)
			forget_provisioned(r, name)
		}
	}
	// A deletion that fails stays queued for the next pass.
	for name in deleted {
		nerr := nats.consumer_delete(r.connection, "HEIM_EVENTS", name)
		if nerr.status != 0 && nerr.jetstream != JS_CONSUMER_NOT_FOUND {
			_ = inbox_failed(r, .Delete, nerr.status, nerr.jetstream, nats_detail(nerr, fmt.tprintf("stream=HEIM_EVENTS consumer=%s", name)))
			continue
		}
		forget_consumer(s, name)
		forget_provisioned(r, name)
		mark, began_mark, _ := iface.unit_of_work_begin(s.factory)
		if !began_mark {_ = inbox_failed(r, .Delete, 0, 0, fmt.tprintf("consumer=%s begin", name)); continue}
		mark_repo := mark.repos.event_subscriptions
		if merr := mark_repo.deleted(mark_repo.ctx, name); merr.code != .None {
			iface.unit_of_work_rollback(&mark)
			_ = inbox_failed(r, .Delete, i32(merr.code), 0, fmt.tprintf("consumer=%s mark", name))
			continue
		}
		if marked, _ := iface.unit_of_work_commit(&mark); !marked do _ = inbox_failed(r, .Delete, 0, 0, fmt.tprintf("consumer=%s commit", name))
	}
	// notify_pending has already logged and counted its failure.
	if !notify_pending(r, rows, time.tick_now(), true) do return false
	if r.advisory != nil && !drain_advisories(r) do drop_advisory(r)
	if !r.pass_failed do record_pass_success(r)
	return true
}
drain_advisories :: proc(r: ^Runtime) -> bool {
	batch, err := nats.fetch(r.advisory, 20, 10)
	if err.status == 26 do return true
	if err.status != 0 do return inbox_failed(r,.Advisory,err.status,err.jetstream,nats_detail(err,"stream=" + ADVISORY_STREAM + " consumer=" + ADVISORY_CONSUMER))
	defer nats.batch_destroy(batch)
 // A bounded batch must not strand the rest until the safety timer.
 if nats.batch_count(batch)==20 do wake(r.service)
 for i in 0 ..< nats.batch_count(batch) {
		advisory := nats.batch_message(batch, i)
		input: struct {
			stream, consumer: string,
			stream_seq:       u64,
		}
		decode_err := json.unmarshal(nats.message_data(advisory), &input)
		defer {delete(input.stream); delete(input.consumer)}
		if decode_err != nil || input.stream != "HEIM_EVENTS" || input.stream_seq == 0 {
			fmt.eprintln("events: discarded malformed max-delivery advisory")
			if ae:=nats.ack(advisory);ae.status!=0 do return inbox_failed(r,.Advisory,ae.status,ae.jetstream,nats_detail(ae,"ack stream=" + ADVISORY_STREAM))
			continue
		}
		msg, get_err := nats.stream_get(r.connection, input.stream, input.stream_seq)
		if get_err.status != 0 {
			// A rolled-up state or expired original no longer needs a dead letter.
			if get_err.jetstream == 10037 {
				if ae:=nats.ack(advisory);ae.status!=0 do return inbox_failed(r,.Advisory,ae.status,ae.jetstream,nats_detail(ae,"ack stream=" + ADVISORY_STREAM))
				continue
			}
			return inbox_failed(r,.Read,get_err.status,get_err.jetstream,nats_detail(get_err,fmt.tprintf("stream=%s seq=%d",input.stream,input.stream_seq)))
		}
		subject := nats.message_subject(msg)
		if !strings.has_prefix(subject, "ev.") || strings.has_prefix(subject, "ev.dlq.") {
			nats.message_destroy(msg)
			fmt.eprintln("events: discarded max-delivery advisory with invalid original subject")
			if ae:=nats.ack(advisory);ae.status!=0 do return inbox_failed(r,.Advisory,ae.status,ae.jetstream,nats_detail(ae,"ack stream=" + ADVISORY_STREAM))
			continue
		}
		destination := fmt.tprintf("ev.dlq.%s", strings.trim_prefix(subject, "ev."))
		id := fmt.tprintf("dlq:%s:%d", input.consumer, input.stream_seq)
		_, pub_err := nats.publish(
			r.connection,
			destination,
			nats.message_data(msg),
			id,
			[]nats.Header{{"Heimdall-Consumer", input.consumer}, {"Heimdall-Original-Subject", subject}},
		)
		nats.message_destroy(msg)
		if pub_err.status != 0 do return inbox_failed(r,.Publish,pub_err.status,pub_err.jetstream,nats_detail(pub_err,fmt.tprintf("subject=%s",destination)))
		published(r.service, destination)
		if ae:=nats.ack(advisory);ae.status!=0 do return inbox_failed(r,.Advisory,ae.status,ae.jetstream,nats_detail(ae,"ack stream=" + ADVISORY_STREAM))
	}
	return true
}

// Capturing advisory publication durably must precede every consumer's first
// fetch, including an HTTP request arriving before the background pass.
prepare_advisories :: proc(conn: ^nats.Connection) -> nats.Error {
	cfg := nats.Stream_Config {
		name                = ADVISORY_STREAM,
		subjects            = []string{ADVISORY_SUBJECT},
		max_age_ns          = i64(14 * 24 * time.Hour),
		duplicate_window_ns = i64(2 * time.Minute),
		replicas            = 1,
	}
	_, err := nats.stream_add(conn, cfg)
	if err.status != 0 do _, err = nats.stream_update(conn, cfg)
	return err
}

// A coalesced condition prevents lost wakeups between reconcile and waiting.
// Callbacks perform no database/NATS work and run only after commit/publication.
wake :: proc(s: ^Service) {
 if s == nil do return
 sync.mutex_lock(&s.wake_mutex)
 s.wake_pending = true
 sync.cond_signal(&s.wake_cond)
 sync.mutex_unlock(&s.wake_mutex)
}
consume_wake :: proc(s: ^Service) {
 sync.mutex_lock(&s.wake_mutex)
 s.wake_pending = false
 sync.mutex_unlock(&s.wake_mutex)
}
wait_for_wake :: proc(r: ^Runtime, delay: time.Duration) {
 s := r.service
 started := time.tick_now()
 sync.mutex_lock(&s.wake_mutex); defer sync.mutex_unlock(&s.wake_mutex)
 for !s.wake_pending && sync.atomic_load(&r.stopping)==0 {
  left := delay-time.tick_since(started)
  if left <= 0 do return
  _ = sync.cond_wait_with_timeout(&s.wake_cond,&s.wake_mutex,left)
 }
}
reconcile_interval :: proc(s: ^Service) -> time.Duration {
 return s.reconcile_interval if s.reconcile_interval > 0 else NOTICE_RECONCILE_INTERVAL
}
runtime_wait_delay :: proc(r: ^Runtime, now: time.Tick) -> time.Duration {
 interval := reconcile_interval(r.service)
 deadline := r.subscription_reconcile._nsec+i64(interval)
 if deadline <= now._nsec do return 0
 // Ignore deadlines on ineligible targets: their committed activity change
 // wakes us. Pending eligible work waits for its cooldown/ack deadline.
 for _, chain in r.subscription_cache {
  for row in chain.rows {
   target:=chain.snapshot_by_id[row.subscription_id].target
   if target.instance_id=="" || target.stopped_by!="" do continue
   schedule, found := r.notifications[fmt.tprintf("schedule:%s",row.consumer_name)]
   if !found do continue
   due := schedule.next_check._nsec
   if schedule.dirty do due=now._nsec
   prior := r.notifications[fmt.tprintf("instance:%s/%s",row.owner_user_id,row.subscriber_instance_id)]
   due=max(due,prior.last_sent._nsec+i64(30*time.Second),prior.last_rejected._nsec+i64(5*time.Second))
   if due > 0 do deadline=min(deadline,due)
  }
 }
 return time.Duration(max(0,deadline-now._nsec))
}


advisory_signal_entry :: proc(data:rawptr) {
 r:=(^Runtime)(data)
 // No scratch arena is shared with the runtime thread. The hint's C-owned
 // message is always freed here; durable payloads are read by drain_advisories.
 for sync.atomic_load(&r.advisory_stopping)==0 {
  msg,err:=nats.core_next(r.advisory_signals,60_000)
  nats.message_destroy(msg)
  if sync.atomic_load(&r.advisory_stopping)!=0 do return
  if err.status==NATS_TIMEOUT do continue
  if err.status!=0 {
   sync.atomic_store(&r.advisory_failed,err.status)
   wake(r.service)
   return
  }
  wake(r.service)
 }
}
