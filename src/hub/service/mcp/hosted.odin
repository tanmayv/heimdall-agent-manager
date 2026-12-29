package mcp

import "core:crypto"
import "core:crypto/ecdh"
import "core:encoding/json"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import auth "odin_test:hub/service/auth"
import vd "odin_test:hub/service/vault_directory"
import vault "odin_test:lib/vault"

// Verified grant directories (P2d). Each slot is a one-entry
// vault.Directory_Verify_Cache; an owner always maps to the same slot, so the
// cache is bounded and nothing is ever freed under a concurrent reader (a
// collision only costs a miss). A hit needs the digest of the WHOLE verification
// input (every log statement and signature, every device row, the consent's
// root pin and vault id) plus head hash, version and epoch to match a snapshot
// that verified before: any new head, epoch, device key or pin re-verifies in
// full, and failures are never cached. The consent and wrap signatures, grant
// liveness, revocation and deadlines are checked on every call, not cached.
GRANT_DIRECTORY_CACHE_SLOTS :: 64
// Constant binding: the Hub holds no keyring; its trust anchors (root key in the
// genesis entry, pin, vault id) are all inside the digested input.
GRANT_DIRECTORY_CACHE_BINDING :: u64(0x6d63705f67726e74) // "mcp_grnt"
Grant_Directory_Cache :: struct {
	slots:[GRANT_DIRECTORY_CACHE_SLOTS]vault.Directory_Verify_Cache,
}
grant_directory_cache_slot :: proc(cache:^Grant_Directory_Cache,owner:string)->^vault.Directory_Verify_Cache {
	if cache==nil do return nil
	h:=u32(2166136261)
	for i in 0..<len(owner) {h~=u32(owner[i]);h*=16777619}
	return &cache.slots[h%GRANT_DIRECTORY_CACHE_SLOTS]
}
grant_directory_cache_destroy :: proc(cache:^Grant_Directory_Cache) {
	if cache==nil do return
	for &slot in cache.slots do vault.directory_cache_reset(&slot)
}
// grant_directory_cache_stats sums hits and misses over all slots (tests, diagnostics).
grant_directory_cache_stats :: proc(cache:^Grant_Directory_Cache)->(hits,misses:u64) {
	if cache==nil do return
	for &slot in cache.slots {h,m:=vault.directory_cache_stats(&slot);hits+=h;misses+=m}
	return
}

// grant_directory_verify is directory_verify through the owner's slot (the
// device job snapshot and reply checks verify the same input as the access
// check, so they hit). nil cache = verify in full.
grant_directory_verify :: proc(cache:^Grant_Directory_Cache,input:vault.Directory_Verification_Input)->(vault.Verified_Directory,bool) {
	verified,ok,_:=vault.directory_verify_cached_hit(grant_directory_cache_slot(cache,input.owner),input,GRANT_DIRECTORY_CACHE_BINDING)
	return verified,ok
}

// grant_consent_matches parses the grant's signed consent and checks that it
// binds exactly this grant row. Pure; no I/O.
@(private="file")
grant_consent_matches :: proc(g:domain.MCP_Record)->(Consent,bool) {
	if g.kind!="grant" || g.id!=g.grant do return {},false
	c:Consent
	if json.unmarshal_string(g.consent,&c,.JSON,context.temp_allocator)!=nil do return {},false
	canonical,enc_err:=json.marshal(c,allocator=context.temp_allocator)
	if enc_err!=nil || string(canonical)!=g.consent || c.v==0 || c.v!=consent_version(c.scope) || c.owner!=g.owner || c.vault_id!=g.vault_id || c.client!=g.client || c.resource!=g.resource || c.scope!=g.scope || c.grant!=g.grant || c.family!=g.family || c.revision!=g.revision || c.mode!=g.mode || c.recipient!=g.recipient || c.recipient_public_key!=g.recipient_public_key || c.approver!=g.approver || c.directory_version!=g.directory_version || c.directory_head!=g.directory_head || c.epoch!=g.epoch || g.revoked do return {},false
	return c,true
}

// grant_directory_read is the SQL half of verified_grant_directory: it reads the
// owner's directory (on the caller's snapshot) and does no signature work.
grant_directory_read :: proc(directory:^vd.Service,g:domain.MCP_Record)->(vd.Directory_View,bool,domain.Domain_Error) {
	if _,ok:=grant_consent_matches(g);!ok do return {},false,domain.Domain_Error{}
	view,err:=vd.get_directory(directory,g.owner)
	if err.code!=.None do return {},false,err
	return view,true,domain.Domain_Error{}
}

// Must be called on the same connection as the surrounding MCP transaction.
// In-transaction callers (native write tools, epoch delivery) use this; the
// read-only access checks read with grant_directory_read and verify after
// their snapshot closed (grant_directory_check).
verified_grant_directory :: proc(directory:^vd.Service,g:domain.MCP_Record,cache:^Grant_Directory_Cache=nil)->(vault.Verified_Directory,bool,domain.Domain_Error) {
	view,read,err:=grant_directory_read(directory,g)
	if err.code!=.None || !read do return {},false,err
	verified,ok,_:=grant_directory_check(cache,g,view)
	return verified,ok,domain.Domain_Error{}
}

// grant_directory_check is the CPU half: the deterministic directory
// verification (cached) plus the per-call consent signature, hosted wrap and
// epoch-at-pin checks. It takes no lock and does no I/O. hit reports that the
// directory verification came from the cache.
grant_directory_check :: proc(cache:^Grant_Directory_Cache,g:domain.MCP_Record,view:vd.Directory_View)->(verified:vault.Verified_Directory,ok,hit:bool) {
	c,matches:=grant_consent_matches(g)
	if !matches do return {},false,false
	logs:=make([]vault.Directory_Log_Item,len(view.log),context.temp_allocator)
	for entry,i in view.log do logs[i]={entry.seq,entry.statement,entry.signature}
	devices:=make([]vault.Directory_Device_Item,len(view.devices),context.temp_allocator)
	for device,i in view.devices do devices[i]={device.device_id,device.kind,device.sign_alg,device.wrap_alg,device.sign_public_key,device.ecdh_public_key,device.status==.Approved,device.status==.Pending}
	input:=vault.Directory_Verification_Input{owner=g.owner,root_device_id=view.directory.root_device_id,head_hash=view.directory.head_hash,version=view.directory.version,current_epoch=view.directory.current_epoch,log=logs,devices=devices,pin_seq=c.directory_version,pin_hash=c.directory_head,vault_id=c.vault_id}
	verified,ok,hit=vault.directory_verify_cached_hit(grant_directory_cache_slot(cache,g.owner),input,GRANT_DIRECTORY_CACHE_BINDING)
	if !ok do return {},false,false
	if !grant_verified_consent_ok(c,g,verified) do return {},false,false
	return verified,true,hit
}

@(private="file")
grant_verified_consent_ok :: proc(c:Consent,g:domain.MCP_Record,verified:vault.Verified_Directory)->bool {
	approver,trusted:=verified.trusted[c.approver]
	if !trusted || approver.approval_seq>c.directory_version || !vault.kind_policy(vault.device_kind_from_id(approver.kind)).can_approve || !vault.verify(approver.sign_alg,approver.sign_public_key,transmute([]byte)consent_message(g.consent),g.signature) do return false
	if c.mode=="hosted" {
		initial_value,parse_err:=json.parse_string(g.wrap_json,parse_integers=true,allocator=context.temp_allocator)
		if parse_err!=nil do return false
		initial,signature,parsed:=vault.wrap_from_value_for_recipient(initial_value,c.recipient,context.temp_allocator)
		digest:[32]byte
		if !parsed || i64(initial.directory_version)!=c.directory_version || i64(initial.current_epoch)!=c.epoch || initial.wrapped_by_device_id!=c.approver || !vault.wrap_sha256(&initial,digest[:]) || vault.hex_encode_lower(digest[:],context.temp_allocator)!=c.wrap_sha256 do return false
		statement,statement_ok:=vault.wrap_statement(&initial,c.owner,context.temp_allocator)
		if !statement_ok || !vault.verify(approver.sign_alg,approver.sign_public_key,transmute([]byte)statement,signature) do return false
	}
	epoch_at_pin:u32
	for epoch,proof in verified.epochs do if proof.start_seq<=c.directory_version && epoch>epoch_at_pin do epoch_at_pin=epoch
	return i64(epoch_at_pin)==c.epoch
}

// mcp_record_same reports whether two reads of one row are identical (every
// field, through the canonical encoding).
mcp_record_same :: proc(a,b:domain.MCP_Record)->bool {
	ea,aerr:=json.marshal(a,allocator=context.temp_allocator)
	eb,berr:=json.marshal(b,allocator=context.temp_allocator)
	return aerr==nil && berr==nil && string(ea)==string(eb)
}

// Snapshot rounds before a check fails closed when the grant or directory keeps
// changing between a snapshot and its post-verification recheck.
GRANT_SNAPSHOT_ATTEMPTS :: 3

Hosted_Operation :: struct {
	service:^Delegation_Service,
	directory:^vd.Service,
	raw:string,
	claims:Credential_Claims,
	keyring:^vault.Vault_Keyring,
	head:string,
	epoch:u32,
	final_check:bool,
	ok:bool,
	error:string,
	// Filled by hosted_read_transaction (one read snapshot, no UoW gate).
	read:bool,
	grant,wrap:domain.MCP_Record,
	has_wrap:bool,
	wrap_error:domain.Domain_Error,
	view:vd.Directory_View,
}
// hosted_read_transaction does the SQL half of a hosted check: credential and
// grant liveness, the grant row, the owner's directory and the delivered wrap,
// all from one snapshot. No signature work happens here.
hosted_read_transaction :: proc(tx:iface.MCP_Transaction,ctx:rawptr)->domain.Domain_Error {
	op:=(^Hosted_Operation)(ctx)
	op.ok=false;op.read=false;op.error="invalid_token"
	now,clock_ok:=platform.rfc3339_to_unix_ms(platform.clock_now(op.service.clock))
	if !clock_ok do return domain.domain_error(.Internal_Error,"MCP clock unavailable")
	c:=op.claims
	if !delegation_claims_ok(op.service,c,c.client,now) || c.kind!="access" || c.expires_ms<=now do return {}
	access,found,err:=tx.get(tx.ctx,"access",auth.sha256_hex(op.raw))
	if err.code!=.None do return err
	if !found || access.expires_ms!=c.expires_ms || !delegation_binding(c,access) do return {}
	live,lerr:=delegation_live(op.service,tx,c)
	if lerr.code!=.None do return lerr
	if !live do return {}
	g,_,gerr:=tx.get(tx.ctx,"grant",c.grant)
	if gerr.code!=.None do return gerr
	if g.mode!="hosted" || c.private_capability=="" {op.error="decryption_unavailable";return {}}
	view,readable,verr:=grant_directory_read(op.directory,g)
	if verr.code!=.None do return verr
	if !readable {op.error="decryption_unavailable";return {}}
	op.grant=g;op.view=view
	op.wrap,op.has_wrap,op.wrap_error=tx.get(tx.ctx,"wrap",g.id)
	op.read=true
	return {}
}
// hosted_open is the CPU half, run with no lock held: the cached directory
// verification, then (unless final_check) the capability, wrap and keyring
// checks. verify_hit reports that the directory verification was a cache hit.
@(private="file")
hosted_open :: proc(op:^Hosted_Operation)->(verify_hit:bool,err:domain.Domain_Error) {
	op.ok=false;op.error="decryption_unavailable"
	c:=op.claims;g:=op.grant
	dir,verified,hit:=grant_directory_check(op.service.verify_cache,g,op.view)
	if !verified do return false,{}
	if op.final_check {
		if dir.head_hash!=op.head || dir.current_epoch!=op.epoch do return hit,{}
		op.ok=true;op.error="";return hit,{}
	}
	op.error="invalid_token"
	if !consent_capability_ok(c.private_capability,g.recipient_public_key) do return hit,{}
	wrap_text:=g.wrap_json
	row,has_wrap:=op.wrap,op.has_wrap
	if op.wrap_error.code!=.None do return hit,op.wrap_error
	if has_wrap {
		if !delegation_binding(c,row) || row.recipient_public_key!=g.recipient_public_key || row.epoch!=i64(dir.current_epoch) || row.directory_version<1 || row.directory_version>dir.version || dir.log_hashes[row.directory_version-1]!=row.directory_head {op.error="decryption_unavailable";return hit,{}}
		wrap_text=row.wrap_json
	}
	value,parse_err:=json.parse_string(wrap_text,parse_integers=true,allocator=context.temp_allocator)
	if parse_err!=nil {op.error="decryption_unavailable";return hit,{}}
	w,wrap_ok:=vault.directory_verify_wrap(&dir,g.recipient,value)
	if !wrap_ok {op.error="decryption_unavailable";return hit,{}}
	if has_wrap && (i64(w.directory_version)!=row.directory_version || i64(w.current_epoch)!=row.epoch) {op.error="decryption_unavailable";return hit,{}}
	if !has_wrap && i64(w.current_epoch)!=g.epoch {op.error="decryption_unavailable";return hit,{}}
	raw:[32]byte
	defer crypto.zero_explicit(&raw,size_of(raw))
	if !vault.hex_decode_into(raw[:],c.private_capability) do return hit,{}
	priv:ecdh.Private_Key
	defer ecdh.private_key_clear(&priv)
	if !ecdh.private_key_set_bytes(&priv,.SECP256R1,raw[:]) do return hit,{}
	kr,opened:=vault.wrap_open(&w,c.owner,&priv)
	defer vault.keyring_wipe(&kr)
	if !opened || !vault.directory_verify_keyring(&dir,&kr) {op.error="decryption_unavailable";return hit,{}}
	op.keyring^=kr
	op.head=dir.head_hash;op.epoch=dir.current_epoch;op.ok=true;op.error=""
	return hit,{}
}

// hosted_check runs one hosted check: read snapshot (no UoW gate), verify with
// no lock held, and when that verification was not a cache hit (so real time
// passed) a second snapshot that must show the same grant, wrap and directory.
// Fails closed after GRANT_SNAPSHOT_ATTEMPTS changing rounds.
@(private="file")
hosted_check :: proc(op:^Hosted_Operation)->domain.Domain_Error {
	for _ in 0..<GRANT_SNAPSHOT_ATTEMPTS {
		if err:=iface.mcp_read(op.service.repo,hosted_read_transaction,op);err.code!=.None do return err
		if !op.read do return {}
		hit,err:=hosted_open(op)
		if err.code!=.None || !op.ok || hit || op.final_check do return err
		first:=op^
		again:=Hosted_Operation{service=op.service,directory=op.directory,raw=op.raw,claims=op.claims}
		if rerr:=iface.mcp_read(op.service.repo,hosted_read_transaction,&again);rerr.code!=.None {vault.keyring_wipe(op.keyring);op.ok=false;return rerr}
		if again.read {
			dir,verified,_:=grant_directory_check(op.service.verify_cache,again.grant,again.view)
			if verified && dir.head_hash==first.head && dir.current_epoch==first.epoch && again.has_wrap==first.has_wrap && again.wrap_error.code==.None && mcp_record_same(again.grant,first.grant) && (!again.has_wrap || mcp_record_same(again.wrap,first.wrap)) do return {}
		}
		vault.keyring_wipe(op.keyring)
		op.ok=false;op.error="decryption_unavailable"
		if !again.read {op.error=again.error;return {}}
	}
	return {}
}

// The callback may only use the borrowed keyring synchronously; it must not
// retain it or log/cache results. No business/network work occurs under the DB
// lock. Revalidate revocation, expiry and directory freshness before returning.
Hosted_Transform_Proc :: proc(ctx:rawptr,kr:^vault.Vault_Keyring)->(string,bool)
hosted_with_access :: proc(s:^Delegation_Service,directory:^vd.Service,raw,client:string,run:Hosted_Transform_Proc,ctx:rawptr)->Delegation_Result {
	if s==nil || s.clock==nil || directory==nil || run==nil do return {error="decryption_unavailable"}
	c,opened:=credential_open(s.keys,raw,"access")
	defer credential_claims_wipe(&c)
	if !opened || c.client!=client do return {error="invalid_token"}
	kr:vault.Vault_Keyring
	defer vault.keyring_wipe(&kr)
	op:=Hosted_Operation{service=s,directory=directory,raw=raw,claims=c,keyring=&kr}
	if err:=hosted_check(&op);err.code!=.None do return {error="decryption_unavailable"}
	if !op.ok do return {error=op.error}
	response,transformed:=run(ctx,&kr)
	if !transformed {
		if response!="" do crypto.zero_explicit(raw_data(response),len(response))
		return {error="decryption_unavailable"}
	}
	op.final_check=true
	err:=hosted_check(&op)
	if err.code!=.None || !op.ok {
		if response!="" do crypto.zero_explicit(raw_data(response),len(response))
		if err.code==.None do return {error=op.error}
		return {error="decryption_unavailable"}
	}
	return {response=response}
}
