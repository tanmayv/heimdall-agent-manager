package mcp

import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import sqlite "odin_test:hub/repository/sqlite"
import vd "odin_test:hub/service/vault_directory"
import vault "odin_test:lib/vault"

// P2d: MCP access and job checks read the owner's directory on a read snapshot
// WITHOUT the Hub's unit-of-work gate, verify it after the snapshot closed, and
// reuse a verified directory only for byte-identical input.

// Gate_Probe wraps a consent vector's fake directory reads and records, per
// read, whether this thread held the unit-of-work gate and whether it ran inside
// an MCP read snapshot.
Gate_Probe :: struct {
	vector:^Consent_Vector,
	reads,gated,outside_snapshot:int,
	// When set, the first log read swaps the directory AFTER returning the
	// current rows (a rotation committed between two snapshots).
	rotate_to:^Consent_Test_Directory,
}
@(private="file")
probe_note :: proc(p:^Gate_Probe) {
	p.reads+=1
	if sqlite.tx_gate_held_by_thread() do p.gated+=1
	if !sqlite.mcp_read_snapshot_active() do p.outside_snapshot+=1
}
@(private="file")
probe_directory :: proc(ctx:rawptr,owner:string)->(domain.Vault_Directory,bool,domain.Domain_Error) {
	p:=(^Gate_Probe)(ctx);probe_note(p)
	return consent_test_directory(p.vector,owner)
}
@(private="file")
probe_devices :: proc(ctx:rawptr,owner:string)->([]domain.Vault_Device,domain.Domain_Error) {
	p:=(^Gate_Probe)(ctx);probe_note(p)
	return consent_test_devices(p.vector,owner)
}
@(private="file")
probe_log :: proc(ctx:rawptr,owner:string)->([]domain.Vault_Log_Entry,domain.Domain_Error) {
	p:=(^Gate_Probe)(ctx);probe_note(p)
	rows,err:=consent_test_log(p.vector,owner)
	if p.rotate_to!=nil {p.vector.directory=p.rotate_to^;p.rotate_to=nil}
	return rows,err
}
@(private="file")
probe_service :: proc(p:^Gate_Probe,repo:^iface.Vault_Directory_Repository,clock:^platform.Clock)->vd.Service {
	repo^={ctx=p,get_directory=probe_directory,list_devices=probe_devices,list_log=probe_log}
	return vd.Service{repo=repo,clock=clock}
}
// A device-mode grant from the browser consent vector, redeemed to an access token.
@(private="file")
device_access :: proc(t:^testing.T,f:^Delegation_Fixture,v:^Consent_Vector,directory:^vd.Service)->string {
	f.service.issuer="https://hub.example";f.service.resource=v.request.resource
	seed:=Consent_Seed{v}
	testing.expect(t,iface.mcp_transaction(&f.repo,seed_consent_request,&seed).code==.None)
	code,_,_,err:=delegation_consent(&f.service,directory,v.request.owner,v.directory.root_device_id,v.device,v.now_ms)
	testing.expectf(t,err.code==.None,"device consent: %s",err.message)
	tokens:=delegation_test_tokens(t,delegation_redeem(&f.service,code,"code",v.request.client,v.request.redirect,"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",v.now_ms))
	return tokens.access_token
}
@(private="file")
view_job :: proc(f:^Delegation_Fixture,view:Access_View)->vault.Control_Job {
	return {owner=view.owner,resource=f.service.resource,grant=view.grant,revision=view.revision,head=view.head,epoch=view.epoch,consent=view.consent,signature=view.signature,operation="read"}
}

@(test)
test_mcp_access_and_job_checks_read_the_directory_without_the_uow_gate :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	f:Delegation_Fixture
	if !delegation_fixture(t,&f) do return
	defer sqlite.close(&f.impl.conn)
	cache:Grant_Directory_Cache
	defer grant_directory_cache_destroy(&cache)
	f.service.verify_cache=&cache
	v:=consent_vector(t)
	clock:=platform.Clock{now=consent_test_now};f.service.clock=&clock
	probe:=Gate_Probe{vector=&v}
	repo:iface.Vault_Directory_Repository
	directory:=probe_service(&probe,&repo,&clock)
	access:=device_access(t,&f,&v,&directory)
	if access=="" do return

	probe.reads,probe.gated,probe.outside_snapshot=0,0,0
	view,ok:=access_view(&f.service,&directory,access)
	testing.expect(t,ok && view.mode=="device" && view.head==v.directory.head_hash,"device access check passes")
	testing.expect(t,probe.reads>0 && probe.gated==0 && probe.outside_snapshot==0,"access_view reads the directory inside a read snapshot, never under the UoW gate")

	probe.reads,probe.gated,probe.outside_snapshot=0,0,0
	testing.expect(t,public_job_live(&f.service,&directory,view_job(&f,view)),"a job bound to the live grant passes")
	testing.expect(t,probe.reads>0 && probe.gated==0 && probe.outside_snapshot==0,"public_job_live reads the directory inside a read snapshot, never under the UoW gate")
	stale:=view_job(&f,view);stale.head="0000000000000000000000000000000000000000000000000000000000000000"
	testing.expect(t,!public_job_live(&f.service,&directory,stale),"a job bound to another head is refused")

	// The probe does see the gate: the in-transaction path (native write tools)
	// still checks under it, as it must for an atomic check-and-write.
	probe.reads,probe.gated=0,0
	c,opened:=credential_open(f.service.keys,access,"access")
	defer credential_claims_wipe(&c)
	testing.expect(t,opened)
	op:=Access_Check{service=&f.service,directory=&directory,raw=access,claims=c}
	testing.expect(t,iface.mcp_transaction(&f.repo,access_transaction,&op).code==.None && op.ok)
	testing.expect(t,probe.reads>0 && probe.gated==probe.reads,"probe control: the write-transaction path holds the gate")
}

@(test)
test_mcp_hosted_check_reads_the_directory_without_the_uow_gate :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	f:Delegation_Fixture
	if !delegation_fixture(t,&f) do return
	defer sqlite.close(&f.impl.conn)
	cache:Grant_Directory_Cache
	defer grant_directory_cache_destroy(&cache)
	f.service.verify_cache=&cache
	v:=hosted_vectors(t).alice
	clock:=platform.Clock{now=hosted_test_now};f.service.clock=&clock
	probe:=Gate_Probe{vector=&v.initial}
	repo:iface.Vault_Directory_Repository
	directory:=probe_service(&probe,&repo,&clock)
	access:=hosted_test_authorize(t,&f,&v.initial,&directory)
	probe.reads,probe.gated,probe.outside_snapshot=0,0,0
	for _ in 0..<2 {
		op:=Hosted_Test_Transform{record=v.content}
		result:=hosted_with_access(&f.service,&directory,access,"client-fixture",hosted_test_transform,&op)
		testing.expectf(t,result.error=="" && op.calls==1,"hosted transform: %s",result.error)
		delegation_response_wipe(&result)
	}
	testing.expect(t,probe.reads>0 && probe.gated==0 && probe.outside_snapshot==0,"hosted checks read the directory inside a read snapshot, never under the UoW gate")
	hits,_:=grant_directory_cache_stats(&cache)
	testing.expect(t,hits>=2,"repeated hosted checks reuse the verified directory")
}

@(test)
test_mcp_grant_directory_cache_invalidates_on_head_epoch_and_keys :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	f:Delegation_Fixture
	if !delegation_fixture(t,&f) do return
	defer sqlite.close(&f.impl.conn)
	cache:Grant_Directory_Cache
	defer grant_directory_cache_destroy(&cache)
	f.service.verify_cache=&cache
	vectors:=hosted_vectors(t)
	v:=vectors.alice
	clock:=platform.Clock{now=hosted_test_now};f.service.clock=&clock
	probe:=Gate_Probe{vector=&v.initial}
	repo:iface.Vault_Directory_Repository
	directory:=probe_service(&probe,&repo,&clock)
	access:=hosted_test_authorize(t,&f,&v.initial,&directory)
	initial:=v.initial.directory
	base_hits,base_misses:=grant_directory_cache_stats(&cache)

	// First check: a miss (real verification), then the post-verification
	// snapshot is a hit. Second check: one snapshot, a hit.
	view,ok:=access_view(&f.service,&directory,access)
	testing.expect(t,ok && view.head==initial.head_hash)
	hits,misses:=grant_directory_cache_stats(&cache)
	testing.expect(t,misses==base_misses+1 && hits==base_hits+1,"miss, then the recheck snapshot hits")
	_,ok=access_view(&f.service,&directory,access)
	hits2,misses2:=grant_directory_cache_stats(&cache)
	testing.expect(t,ok && hits2==hits+1 && misses2==misses,"an unchanged directory is a hit")

	// New head + version + epoch (a signed rotation): verified in full again and
	// the new head is what the check returns.
	v.initial.directory=v.rotated_directory
	view,ok=access_view(&f.service,&directory,access)
	_,misses3:=grant_directory_cache_stats(&cache)
	testing.expect(t,ok && view.head==v.rotated_directory.head_hash && view.head!=initial.head_hash && i64(view.epoch)==v.rotated_directory.current_epoch && misses3==misses2+1,"a new head and epoch miss and re-verify")

	// Epoch moved without a signed log entry: a miss, verified for real, refused.
	v.initial.directory=initial
	v.initial.directory.current_epoch+=1
	_,ok=access_view(&f.service,&directory,access)
	_,misses4:=grant_directory_cache_stats(&cache)
	testing.expect(t,!ok && misses4==misses3+1,"an unsigned epoch change is never served from the cache")

	// A device key swapped under the same head: a miss, refused.
	v.initial.directory=initial
	devices:=make([]type_of(initial.devices[0]),len(initial.devices))
	copy(devices,initial.devices)
	devices[0].sign_public_key="BAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
	v.initial.directory.devices=devices
	_,ok=access_view(&f.service,&directory,access)
	_,misses5:=grant_directory_cache_stats(&cache)
	testing.expect(t,!ok && misses5==misses4+1,"a changed device key under the same head is never served from the cache")

	// The approver revoked in the device rows: a miss, refused.
	v.initial.directory=initial
	v.initial.revoked=true
	_,ok=access_view(&f.service,&directory,access)
	testing.expect(t,!ok,"a revoked approving device is refused after a cached verification")
	v.initial.revoked=false

	// Back to the verified snapshot: served again (failures were not cached).
	_,ok=access_view(&f.service,&directory,access)
	testing.expect(t,ok,"the verified snapshot still passes")

	// Revocation is checked on every call, also on a cache hit.
	testing.expect(t,delegation_revoke(&f.service,v.initial.request.owner,v.initial.request.grant).code==.None)
	before_hits,_:=grant_directory_cache_stats(&cache)
	_,ok=access_view(&f.service,&directory,access)
	after_hits,_:=grant_directory_cache_stats(&cache)
	testing.expect(t,!ok && after_hits==before_hits,"a revoked grant is refused before any cached verification is used")
}

// Liveness that changes while the directory is being verified (a miss) is seen
// by the post-verification snapshot.
Flip_Authority :: struct {calls,deny_from:int}
@(private="file")
flip_authority :: proc(ctx:rawptr,g:domain.MCP_Record)->(bool,domain.Domain_Error) {
	a:=(^Flip_Authority)(ctx)
	a.calls+=1
	return a.deny_from==0 || a.calls<a.deny_from,{}
}

@(test)
test_mcp_access_rechecks_liveness_and_directory_after_verifying :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	f:Delegation_Fixture
	if !delegation_fixture(t,&f) do return
	defer sqlite.close(&f.impl.conn)
	cache:Grant_Directory_Cache
	defer grant_directory_cache_destroy(&cache)
	f.service.verify_cache=&cache
	v:=hosted_vectors(t).alice
	clock:=platform.Clock{now=hosted_test_now};f.service.clock=&clock
	probe:=Gate_Probe{vector=&v.initial}
	repo:iface.Vault_Directory_Repository
	directory:=probe_service(&probe,&repo,&clock)
	access:=hosted_test_authorize(t,&f,&v.initial,&directory)
	initial:=v.initial.directory

	// Account/vault authority lost between the snapshot and its recheck: refused.
	authority:=Flip_Authority{deny_from=2}
	f.service.authority_ctx=&authority;f.service.authority=flip_authority
	_,ok:=access_view(&f.service,&directory,access)
	testing.expect(t,!ok && authority.calls==2,"authority lost during verification is refused by the recheck")

	// A rotation committed between the snapshot and its recheck: the stale
	// directory is never returned; the check re-runs on the new one.
	grant_directory_cache_destroy(&cache)
	authority=Flip_Authority{}
	rotated:=v.rotated_directory
	probe.rotate_to=&rotated
	view,ok2:=access_view(&f.service,&directory,access)
	testing.expect(t,ok2 && view.head==rotated.head_hash && view.head!=initial.head_hash,"a rotation during verification yields the new head, never the stale one")
}
