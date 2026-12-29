package mcp

import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import auth "odin_test:hub/service/auth"
import platform "odin_test:hub/platform"
import vd "odin_test:hub/service/vault_directory"
import vault "odin_test:lib/vault"

// A request-local public snapshot. No credential/private capability is retained.
Access_View :: struct {owner,client,grant,family,mode,head,vault_id,scope:string,revision,version,expires_ms:i64,epoch:u32,consent,signature:string}
Access_Check :: struct {
	service:^Delegation_Service,directory:^vd.Service,raw:string,claims:Credential_Claims,view:Access_View,ok:bool,
	// Filled by access_read_transaction: the live grant row and the owner's
	// directory, from one snapshot. read=false means refused (or error).
	read:bool,grant:domain.MCP_Record,directory_view:vd.Directory_View,
}
// access_read_transaction is the SQL half of an access check: token binding,
// grant/family/client liveness and account authority, the grant row and the
// owner's directory. It does no directory verification.
access_read_transaction :: proc(tx:iface.MCP_Transaction,ctx:rawptr)->domain.Domain_Error {
	op:=(^Access_Check)(ctx)
	op.read=false;op.ok=false
	c:=op.claims
	now,clock_ok:=platform.rfc3339_to_unix_ms(platform.clock_now(op.service.clock))
	if !clock_ok || !delegation_claims_ok(op.service,c,c.client,now) || c.kind!="access" || c.expires_ms<=now do return {}
	row,found,err:=tx.get(tx.ctx,"access",auth.sha256_hex(op.raw))
	if err.code!=.None do return err
	if !found || row.expires_ms!=c.expires_ms || !delegation_binding(c,row) do return {}
	live,lerr:=delegation_live(op.service,tx,c)
	if lerr.code!=.None do return lerr
	if !live do return {}
	g,_,gerr:=tx.get(tx.ctx,"grant",c.grant)
	if gerr.code!=.None do return gerr
	view,readable,verr:=grant_directory_read(op.directory,g)
	if verr.code!=.None do return verr
	if !readable do return {}
	op.grant=g;op.directory_view=view;op.read=true
	return {}
}
// access_finish is the CPU half (no lock, no I/O): the cached directory
// verification and the consent checks, then the public view.
@(private="file")
access_finish :: proc(op:^Access_Check)->(hit:bool) {
	op.ok=false
	if !op.read do return false
	c:=op.claims;g:=op.grant
	dir,verified,h:=grant_directory_check(op.service.verify_cache,g,op.directory_view)
	if !verified do return false
	op.view={owner=c.owner,client=c.client,grant=c.grant,family=c.family,mode=g.mode,scope=c.scope,head=dir.head_hash,vault_id=c.vault_id,revision=c.revision,version=dir.version,expires_ms=c.expires_ms,epoch=dir.current_epoch,consent=g.consent,signature=g.signature}
	op.ok=true
	return h
}
// access_transaction runs the whole check inside the caller's transaction (the
// native write tools, which must check and write atomically).
access_transaction :: proc(tx:iface.MCP_Transaction,ctx:rawptr)->domain.Domain_Error {
	op:=(^Access_Check)(ctx)
	if err:=access_read_transaction(tx,ctx);err.code!=.None do return err
	_=access_finish(op)
	return {}
}
// access_view checks an access token on a read snapshot WITHOUT the Hub's
// unit-of-work gate and verifies the directory after the snapshot closed (P2d).
// When that verification was not a cache hit, a second snapshot must show the
// same grant row and directory head/version/epoch, so revocation or rotation
// during verification is still refused; GRANT_SNAPSHOT_ATTEMPTS changing rounds
// fail closed.
access_view :: proc(s:^Delegation_Service,directory:^vd.Service,raw:string)->(Access_View,bool) {
	if s==nil || s.clock==nil || directory==nil do return {},false
	c,opened:=credential_open(s.keys,raw,"access")
	defer credential_claims_wipe(&c)
	if !opened do return {},false
	for _ in 0..<GRANT_SNAPSHOT_ATTEMPTS {
		first:=Access_Check{service=s,directory=directory,raw=raw,claims=c}
		if err:=iface.mcp_read(s.repo,access_read_transaction,&first);err.code!=.None || !first.read do return {},false
		hit:=access_finish(&first)
		if !first.ok do return {},false
		if hit do return first.view,true
		again:=Access_Check{service=s,directory=directory,raw=raw,claims=c}
		if err:=iface.mcp_read(s.repo,access_read_transaction,&again);err.code!=.None || !again.read do return {},false
		_=access_finish(&again)
		if !again.ok do return {},false
		if access_same(first.view,again.view) && first.view.version==again.view.version && mcp_record_same(first.grant,again.grant) do return again.view,true
	}
	return {},false
}
access_same :: proc(a,b:Access_View)->bool {
	return a.owner==b.owner && a.client==b.client && a.grant==b.grant && a.family==b.family && a.revision==b.revision && a.mode==b.mode && a.scope==b.scope && a.head==b.head && a.epoch==b.epoch
}

Public_Job_Check :: struct {
	service:^Delegation_Service,directory:^vd.Service,job:vault.Control_Job,ok:bool,
	read:bool,grant:domain.MCP_Record,directory_view:vd.Directory_View,
}
// public_job_read_transaction is the SQL half of public_job_live.
public_job_read_transaction :: proc(tx:iface.MCP_Transaction,ctx:rawptr)->domain.Domain_Error {
	op:=(^Public_Job_Check)(ctx);j:=op.job
	op.read=false;op.ok=false
	g,found,err:=tx.get(tx.ctx,"grant",j.grant)
	if err.code!=.None do return err
	if !found || g.revoked || g.mode!="device" || g.owner!=j.owner || g.resource!=j.resource || g.revision!=j.revision || g.consent!=j.consent || g.signature!=j.signature do return {}
	if !vault.control_job_scope_ok(g.scope,j.tool,j.operation) do return {}
	c:=Credential_Claims{owner=g.owner,client=g.client,resource=g.resource,scope=g.scope,grant=g.grant,family=g.family,vault_id=g.vault_id,recipient=g.recipient,revision=g.revision}
	live,lerr:=delegation_live(op.service,tx,c)
	if lerr.code!=.None do return lerr
	if !live do return {}
	view,readable,verr:=grant_directory_read(op.directory,g)
	if verr.code!=.None do return verr
	if !readable do return {}
	op.grant=g;op.directory_view=view;op.read=true
	return {}
}
@(private="file")
public_job_finish :: proc(op:^Public_Job_Check)->(head:string,epoch:u32,hit:bool) {
	op.ok=false
	if !op.read do return
	dir,verified,h:=grant_directory_check(op.service.verify_cache,op.grant,op.directory_view)
	op.ok=verified && dir.head_hash==op.job.head && dir.current_epoch==op.job.epoch
	return dir.head_hash,dir.current_epoch,h
}
// Recheck queued work without ever retaining the caller's OAuth credential in
// a worker broker. These are public grant bindings, not a new credential path.
// Same snapshot discipline as access_view: no unit-of-work gate, verification
// after the snapshot, a second snapshot when verification was not a cache hit.
public_job_live :: proc(s:^Delegation_Service,directory:^vd.Service,job:vault.Control_Job)->bool {
	if s==nil do return false
	for _ in 0..<GRANT_SNAPSHOT_ATTEMPTS {
		first:=Public_Job_Check{service=s,directory=directory,job=job}
		if err:=iface.mcp_read(s.repo,public_job_read_transaction,&first);err.code!=.None || !first.read do return false
		head,epoch,hit:=public_job_finish(&first)
		if !first.ok do return false
		if hit do return true
		again:=Public_Job_Check{service=s,directory=directory,job=job}
		if err:=iface.mcp_read(s.repo,public_job_read_transaction,&again);err.code!=.None || !again.read do return false
		again_head,again_epoch,_:=public_job_finish(&again)
		if !again.ok do return false
		if head==again_head && epoch==again_epoch && first.directory_view.directory.version==again.directory_view.directory.version && mcp_record_same(first.grant,again.grant) do return true
	}
	return false
}
