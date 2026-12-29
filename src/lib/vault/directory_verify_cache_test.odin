package vault

import "core:encoding/json"
import "core:testing"

// REQ-NMU-3: a verified directory snapshot is reused, and any new head hash,
// epoch, binding (keystore change: lock, unlock, rotation) or other byte of the
// snapshot verifies in full again.
@(test)
test_directory_verify_cache_hits_and_invalidates :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	v:struct {now_ms:i64,keyring_hex,device_id,bridge_device_id:string,job:Control_Job}
	if !testing.expect(t,json.unmarshal_string(#load("../../../tests/fixtures/mcp_worker_v2.json",string),&v,.JSON)==nil) do return
	raw:=make([]byte,len(v.keyring_hex)/2)
	testing.expect(t,hex_decode_into(raw,v.keyring_hex))
	kr,parsed:=keyring_parse(raw,v.job.owner)
	defer keyring_wipe(&kr)
	if !testing.expect(t,parsed) do return
	cache:Directory_Verify_Cache
	defer directory_cache_reset(&cache)
	d:=v.job.directory

	want,want_ok:=directory_verify(d)
	if !testing.expect(t,want_ok) do return
	got,ok:=directory_verify_cached(&cache,d,7)
	testing.expect(t,ok && got.vault_id==want.vault_id && got.root_public_key==want.root_public_key && len(got.trusted)==len(want.trusted) && len(got.epochs)==len(want.epochs))
	hit,hit_ok:=directory_verify_cached(&cache,d,7)
	testing.expect(t,hit_ok && hit.vault_id==want.vault_id && hit.head_hash==want.head_hash && len(hit.trusted)==len(want.trusted) && len(hit.log_hashes)==len(want.log_hashes))
	for id,dev in want.trusted {
		c,found:=hit.trusted[id]
		testing.expectf(t,found && c==dev,"trusted %s survives the cache",id)
	}
	hits,misses:=directory_cache_stats(&cache)
	testing.expect(t,hits==1 && misses==1,"the second identical snapshot is a hit")

	// The full job check uses the cache and still passes; keyring check runs each time.
	testing.expect(t,control_job_verify(v.job,v.job.owner,v.job.resource,v.bridge_device_id,&kr,v.now_ms,nil,&cache,7))
	hits,_=directory_cache_stats(&cache)
	testing.expect_value(t,hits,u64(2))
	other_kr:=kr;other_kr.current_epoch+=1
	defer keyring_wipe(&other_kr)
	testing.expect(t,!control_job_verify(v.job,v.job.owner,v.job.resource,v.bridge_device_id,&other_kr,v.now_ms,nil,&cache,7),"a cache hit does not skip the keyring check")

	// Lock / unlock / rotation: a new binding re-verifies.
	_,ok=directory_verify_cached(&cache,d,8)
	_,misses=directory_cache_stats(&cache)
	testing.expect(t,ok && misses==2,"a new keystore generation misses")

	// A new head hash, a new epoch, or any other change to the snapshot misses and
	// is verified for real (these forged snapshots fail).
	new_head:=d;new_head.head_hash="0000000000000000000000000000000000000000000000000000000000000000"
	_,ok=directory_verify_cached(&cache,new_head,8)
	testing.expect(t,!ok,"new head re-verifies")
	new_epoch:=d;new_epoch.current_epoch+=1
	_,ok=directory_verify_cached(&cache,new_epoch,8)
	testing.expect(t,!ok,"new epoch re-verifies")
	if len(d.log)>0 {
		forged:=d
		forged.log=make([]Directory_Log_Item,len(d.log))
		copy(forged.log,d.log)
		forged.log[len(d.log)-1].signature="AAAA"
		_,ok=directory_verify_cached(&cache,forged,8)
		testing.expect(t,!ok,"a changed signature under the same head re-verifies")
	}
	hits,misses=directory_cache_stats(&cache)
	testing.expect_value(t,misses,u64(5))

	// Failures are never cached: the good snapshot is still a hit.
	_,ok=directory_verify_cached(&cache,d,8)
	hits2,misses2:=directory_cache_stats(&cache)
	testing.expect(t,ok && hits2==hits+1 && misses2==misses,"a failed snapshot does not evict or replace the verified one")

	// Without a cache it is plain directory_verify.
	_,ok=directory_verify_cached(nil,d,8)
	testing.expect(t,ok)

	// The _hit variant reports where the result came from: never a hit without a
	// cache, a hit for the verified snapshot, and a miss (no hit) for a failure.
	was_hit:bool
	_,ok,was_hit=directory_verify_cached_hit(nil,d,8)
	testing.expect(t,ok && !was_hit,"no cache: verified, not a hit")
	_,ok,was_hit=directory_verify_cached_hit(&cache,d,8)
	testing.expect(t,ok && was_hit,"the verified snapshot is a hit")
	_,ok,was_hit=directory_verify_cached_hit(&cache,new_epoch,8)
	testing.expect(t,!ok && !was_hit,"a failing snapshot is neither ok nor a hit")
}
