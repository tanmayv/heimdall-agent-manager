package fairlock

import "core:sync"

Class :: enum u8 { System, Anonymous, Owner }
Key :: struct { class: Class, owner: string }

SYSTEM_BURST :: 4

// Zero-initialized, nonrecursive gate. The queue mutex is a leaf: no
// allocations, callbacks, DB work, or sleeping for a grant under it.
Fair_Lock :: struct {
	state: u32, // atomic: free, held, or held with slow-path unlock required
	queue_mu: sync.Mutex,
	system, owners: Queue,
	system_grants: int,
}

FREE :: u32(0)
HELD :: u32(1)
QUEUED :: u32(2)

@(private)
Waiter :: struct {
	wake: sync.Sema,
	key: Key,
	next: ^Waiter,
	// Each owner FIFO's first waiter is also its node in the owner ring.
	owner_next: ^Waiter,
	owner_tail: ^Waiter,
}

@(private)
Queue :: struct { head, tail: ^Waiter }

// A pending handoff is still held. A probe or new arrival cannot steal it.
try_lock :: proc "contextless" (l: ^Fair_Lock) -> bool {
	_, ok := sync.atomic_compare_exchange_strong(&l.state, FREE, HELD)
	return ok
}

lock :: proc "contextless" (l: ^Fair_Lock, key: Key) {
	if try_lock(l) do return
	lock_contended(l, key)
}

// Called after a failed probe. The former holder might already have released
// it, so retry the idle acquisition before entering the queue.
lock_contended :: proc "contextless" (l: ^Fair_Lock, key: Key) {
	waiter := Waiter{key = key}
	sync.mutex_lock(&l.queue_mu)
	for {
		state := sync.atomic_load(&l.state)
		if state == QUEUED do break
		if state == FREE {
			if try_lock(l) {
				sync.mutex_unlock(&l.queue_mu)
				return
			}
		} else {
			// Race with the fast unlock. Either we publish the queue first, or
			// that unlock frees the gate and the loop retries.
			if _, marked := sync.atomic_compare_exchange_strong(&l.state, HELD, QUEUED); marked do break
		}
	}
	enqueue(l, &waiter)
	sync.mutex_unlock(&l.queue_mu)
	sync.sema_wait(&waiter.wake)
	// The waker can still be inside sema_post (e.g. futex_wake). Synchronize
	// with the post before returning and letting the stack node expire.
	sync.mutex_lock(&l.queue_mu)
	sync.mutex_unlock(&l.queue_mu)
}

unlock :: proc "contextless" (l: ^Fair_Lock) {
	if _, released := sync.atomic_compare_exchange_strong(&l.state, HELD, FREE); released do return
	sync.mutex_lock(&l.queue_mu)
	if next := pick(l); next != nil {
		// Keep QUEUED even when this is the last waiter. The next holder
		// inherits the gate, including responsibility for a slow unlock.
		sync.sema_post(&next.wake)
	} else {
		l.system_grants = 0
		sync.atomic_store(&l.state, FREE)
	}
	sync.mutex_unlock(&l.queue_mu)
}

@(private)
append_owner :: proc "contextless" (l: ^Fair_Lock, w: ^Waiter) {
	if l.owners.tail != nil do l.owners.tail.owner_next = w
	else do l.owners.head = w
	l.owners.tail = w
}

@(private)
enqueue :: proc "contextless" (l: ^Fair_Lock, w: ^Waiter) {
	if w.key.class == .System {
		if l.system.tail != nil do l.system.tail.next = w
		else do l.system.head = w
		l.system.tail = w
		return
	}
	for head := l.owners.head; head != nil; head = head.owner_next {
		if head.key == w.key {
			head.owner_tail.next = w
			head.owner_tail = w
			return
		}
	}
	w.owner_tail = w
	append_owner(l, w)
}

@(private)
pick :: proc "contextless" (l: ^Fair_Lock) -> ^Waiter {
	if l.system.head != nil && (l.owners.head == nil || l.system_grants < SYSTEM_BURST) {
		w := l.system.head
		l.system.head = w.next
		if l.system.head == nil do l.system.tail = nil
		// No competing owner means this grant does not spend burst credit.
		if l.owners.head != nil do l.system_grants += 1
		return w
	}
	w := l.owners.head
	if w == nil do return nil
	l.system_grants = 0
	l.owners.head = w.owner_next
	if l.owners.head == nil do l.owners.tail = nil
	if successor := w.next; successor != nil {
		successor.owner_tail = w.owner_tail
		append_owner(l, successor)
	}
	return w
}
