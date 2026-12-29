package vault

// One-entry cache of a successful directory_verify, for a worker that checks the
// same directory snapshot on every job (the bridge's MCP transforms, REQ-NMU-3).
//
// directory_verify is deterministic: the same input gives the same result, so a
// hit cannot widen trust. The key is the digest of the WHOLE input (log, devices,
// pins) plus its head hash, version and current epoch, plus a caller binding (the
// bridge's keystore generation, which changes on every lock, unlock and key
// rotation). Any new head, epoch or binding misses and re-verifies in full. Only
// successes are kept; a failing input is verified again on every call. The result
// is public directory metadata, never key material. The keyring check
// (directory_verify_keyring) is NOT cached: callers still run it on every job.
import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"

Directory_Verify_Cache :: struct {
	mu: sync.Mutex,
	set: bool,
	key: string,
	head_hash: string,
	version, current_epoch: i64,
	binding: u64,
	verified: Verified_Directory,
	hits, misses: u64,
}

@(private = "file")
directory_cache_key :: proc(input: Directory_Verification_Input, binding: u64) -> (string, bool) {
	encoded, err := json.marshal(input, allocator = context.temp_allocator)
	if err != nil do return "", false
	return sha256_hex(fmt.tprintf("heimdall-directory-verify-cache/v1\n%d\n%s\n%d\n%d\n%s", binding, input.head_hash, input.version, input.current_epoch, string(encoded))), true
}

// verified_directory_clone deep-copies v into allocator.
verified_directory_clone :: proc(v: Verified_Directory, allocator: runtime.Allocator) -> Verified_Directory {
	clone_device :: proc(d: Verified_Directory_Device, allocator: runtime.Allocator) -> Verified_Directory_Device {
		return {
			id = strings.clone(d.id, allocator), kind = strings.clone(d.kind, allocator), sign_alg = strings.clone(d.sign_alg, allocator),
			wrap_alg = strings.clone(d.wrap_alg, allocator), sign_public_key = strings.clone(d.sign_public_key, allocator),
			ecdh_public_key = strings.clone(d.ecdh_public_key, allocator), approval_seq = d.approval_seq,
		}
	}
	out := Verified_Directory{
		owner = strings.clone(v.owner, allocator), root_device_id = strings.clone(v.root_device_id, allocator),
		root_public_key = strings.clone(v.root_public_key, allocator), head_hash = strings.clone(v.head_hash, allocator),
		vault_id = v.vault_id, version = v.version, current_epoch = v.current_epoch,
		trusted = make(map[string]Verified_Directory_Device, len(v.trusted), allocator),
		ever_approved = make(map[string]Verified_Directory_Device, len(v.ever_approved), allocator),
		epochs = make(map[u32]Verified_Directory_Epoch, len(v.epochs), allocator),
		log_hashes = make([]string, len(v.log_hashes), allocator),
	}
	for id, d in v.trusted do out.trusted[strings.clone(id, allocator)] = clone_device(d, allocator)
	for id, d in v.ever_approved do out.ever_approved[strings.clone(id, allocator)] = clone_device(d, allocator)
	for ep, e in v.epochs do out.epochs[ep] = {strings.clone(e.commit, allocator), e.start_seq}
	for h, i in v.log_hashes do out.log_hashes[i] = strings.clone(h, allocator)
	return out
}

// verified_directory_free releases a clone made by verified_directory_clone.
verified_directory_free :: proc(v: ^Verified_Directory, allocator: runtime.Allocator) {
	free_device :: proc(d: Verified_Directory_Device, allocator: runtime.Allocator) {
		delete(d.id, allocator); delete(d.kind, allocator); delete(d.sign_alg, allocator)
		delete(d.wrap_alg, allocator); delete(d.sign_public_key, allocator); delete(d.ecdh_public_key, allocator)
	}
	delete(v.owner, allocator); delete(v.root_device_id, allocator); delete(v.root_public_key, allocator); delete(v.head_hash, allocator)
	for id, d in v.trusted { delete(id, allocator); free_device(d, allocator) }
	for id, d in v.ever_approved { delete(id, allocator); free_device(d, allocator) }
	for _, e in v.epochs do delete(e.commit, allocator)
	for h in v.log_hashes do delete(h, allocator)
	delete(v.trusted); delete(v.ever_approved); delete(v.epochs); delete(v.log_hashes, allocator)
	v^ = {}
}

// directory_cache_reset drops the cached entry (counters are kept).
directory_cache_reset :: proc(cache: ^Directory_Verify_Cache) {
	sync.mutex_lock(&cache.mu)
	defer sync.mutex_unlock(&cache.mu)
	directory_cache_drop_locked(cache)
}

@(private = "file")
directory_cache_drop_locked :: proc(cache: ^Directory_Verify_Cache) {
	if !cache.set do return
	heap := runtime.heap_allocator()
	verified_directory_free(&cache.verified, heap)
	delete(cache.key, heap)
	delete(cache.head_hash, heap)
	cache.key, cache.head_hash = "", ""
	cache.version, cache.current_epoch, cache.binding = 0, 0, 0
	cache.set = false
}

// directory_verify_cached is directory_verify with a one-entry cache. The result
// lives in the caller's temp arena, like directory_verify's, so concurrent callers
// never share a view that a later miss could free.
directory_verify_cached :: proc(cache: ^Directory_Verify_Cache, input: Directory_Verification_Input, binding: u64) -> (Verified_Directory, bool) {
	verified, ok, _ := directory_verify_cached_hit(cache, input, binding)
	return verified, ok
}

// directory_verify_cached_hit is directory_verify_cached that also reports
// whether the result came from the cache (hit implies ok). A caller that took a
// snapshot before verifying can skip its freshness recheck on a hit, because no
// verification time passed (the Hub's MCP access checks, P2d).
directory_verify_cached_hit :: proc(cache: ^Directory_Verify_Cache, input: Directory_Verification_Input, binding: u64) -> (Verified_Directory, bool, bool) {
	if cache == nil {
		verified, ok := directory_verify(input)
		return verified, ok, false
	}
	key, key_ok := directory_cache_key(input, binding)
	if !key_ok do return {}, false, false
	sync.mutex_lock(&cache.mu)
	if cache.set && cache.key == key && cache.binding == binding && cache.head_hash == input.head_hash && cache.version == input.version && cache.current_epoch == input.current_epoch {
		cache.hits += 1
		out := verified_directory_clone(cache.verified, context.temp_allocator)
		sync.mutex_unlock(&cache.mu)
		return out, true, true
	}
	cache.misses += 1
	sync.mutex_unlock(&cache.mu)

	// Verify outside the lock: it is the expensive part, and parallel workers
	// with the same snapshot may both miss once before the entry is filled.
	verified, ok := directory_verify(input)
	if !ok do return {}, false, false
	heap := runtime.heap_allocator()
	sync.mutex_lock(&cache.mu)
	defer sync.mutex_unlock(&cache.mu)
	directory_cache_drop_locked(cache)
	cache.verified = verified_directory_clone(verified, heap)
	cache.key = strings.clone(key, heap)
	cache.head_hash = strings.clone(input.head_hash, heap)
	cache.version, cache.current_epoch, cache.binding = input.version, input.current_epoch, binding
	cache.set = true
	return verified, true, false
}

// directory_cache_stats reports cumulative hits and misses (tests, diagnostics).
directory_cache_stats :: proc(cache: ^Directory_Verify_Cache) -> (hits, misses: u64) {
	sync.mutex_lock(&cache.mu)
	defer sync.mutex_unlock(&cache.mu)
	return cache.hits, cache.misses
}
