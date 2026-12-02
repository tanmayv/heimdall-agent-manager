package apps

import "base:runtime"
import "core:strings"
import "core:sync"

// Serialize app deletion with this owner's sealed grant and volume mutations. Waiters
// hold references so an owner lock is freed only after the last request leaves.
@(private)
Owner_Mutation :: struct {
	mu: sync.Mutex,
	owner: string,
	refs: int,
}

@(private)
owner_mutation_lock :: proc(svc: ^Service, owner: string) -> ^Owner_Mutation {
	sync.mutex_lock(&svc.owner_mutations_mu)
	heap := runtime.heap_allocator()
	if svc.owner_mutations == nil do svc.owner_mutations = make(map[string]^Owner_Mutation, heap)
	lock := svc.owner_mutations[owner]
	if lock == nil {
		lock = new(Owner_Mutation, heap)
		lock.owner = strings.clone(owner, heap)
		svc.owner_mutations[lock.owner] = lock
	}
	lock.refs += 1
	sync.mutex_unlock(&svc.owner_mutations_mu)

	sync.mutex_lock(&lock.mu)
	return lock
}

@(private)
owner_mutation_unlock :: proc(svc: ^Service, lock: ^Owner_Mutation) {
	sync.mutex_unlock(&lock.mu)
	sync.mutex_guard(&svc.owner_mutations_mu)
	lock.refs -= 1
	if lock.refs == 0 {
		heap := runtime.heap_allocator()
		delete_key(&svc.owner_mutations, lock.owner)
		delete(lock.owner, heap)
		free(lock, heap)
	}
}
