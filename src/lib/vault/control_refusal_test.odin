package vault

import "core:crypto/ecdsa"
import "core:strings"
import "core:testing"

// REQ-NMU-5/6: a bridge refusal is a signed fixed word bound to one job. The hub
// accepts only the vocabulary, only for its own job and device, and the statement
// can never pass for a result.
@(test)
test_nmu5_refusal_is_signed_fixed_vocabulary_bound_to_the_job :: proc(t:^testing.T) {
	priv:ecdsa.Private_Key
	defer ecdsa.private_key_clear(&priv)
	testing.expect(t,p256_private_key_generate(&priv))
	raw:[P256_PUBLIC_KEY_BYTES]byte
	ecdsa.private_key_public_bytes(&priv,raw[:])
	pub:=hex_encode_lower(raw[:],context.temp_allocator)
	device,valid:=device_id_from_sign_pub(pub,context.temp_allocator)
	testing.expect(t,valid)
	job:=Control_Job{request_id="req_a",generation="gen_a",owner="usr_a",resource="https://hub.example/api/v1/mcp",grant="grt_a",head="h",digest="d",revision=3,deadline_ms=1000,operation="read"}
	sign :: proc(priv:^ecdsa.Private_Key,statement:string)->string {
		sig,_:=sign_p256(priv,transmute([]byte)statement)
		text,_:=signature_object(&sig,context.temp_allocator)
		return text
	}
	for word,reason in CONTROL_REFUSAL_REASON_TEXT {
		parsed,known:=control_refusal_reason(word)
		testing.expect(t,known && parsed==reason)
		r:=Control_Refusal{request_id=job.request_id,generation=job.generation,digest=job.digest,device_id=device,deadline_ms=job.deadline_ms,reason=word,signature=sign(&priv,control_refusal_statement(job,device,reason))}
		got,ok:=control_refusal_verify(job,r,device,SIGN_ALG_ECDSA_P256_SHA256,pub)
		testing.expectf(t,ok && got==reason,"%s verifies",word)
	}
	good:=Control_Refusal{request_id=job.request_id,generation=job.generation,digest=job.digest,device_id=device,deadline_ms=job.deadline_ms,reason="vault_locked",signature=sign(&priv,control_refusal_statement(job,device,.Vault_Locked))}
	// Another word under the same signature, a free-text word, another job or device.
	bad:=good;bad.reason="not_verified";_,ok:=control_refusal_verify(job,bad,device,SIGN_ALG_ECDSA_P256_SHA256,pub);testing.expect(t,!ok)
	bad=good;bad.reason="vault locked: /Users/me/secret";_,ok=control_refusal_verify(job,bad,device,SIGN_ALG_ECDSA_P256_SHA256,pub);testing.expect(t,!ok)
	_,known:=control_refusal_reason("bridge_identity");testing.expect(t,!known)
	other:=job;other.request_id="req_b";_,ok=control_refusal_verify(other,good,device,SIGN_ALG_ECDSA_P256_SHA256,pub);testing.expect(t,!ok)
	other=job;other.deadline_ms=2000;_,ok=control_refusal_verify(other,good,device,SIGN_ALG_ECDSA_P256_SHA256,pub);testing.expect(t,!ok)
	other=job;other.grant="grt_b";_,ok=control_refusal_verify(other,good,device,SIGN_ALG_ECDSA_P256_SHA256,pub);testing.expect(t,!ok)
	_,ok=control_refusal_verify(job,good,"dev_other",SIGN_ALG_ECDSA_P256_SHA256,pub);testing.expect(t,!ok)
	bad=good;bad.signature="";_,ok=control_refusal_verify(job,bad,device,SIGN_ALG_ECDSA_P256_SHA256,pub);testing.expect(t,!ok)
	// Domain separation: a refusal statement is never a result statement.
	statement:=control_refusal_statement(job,device,.Vault_Locked)
	testing.expect(t,strings.has_prefix(statement,CONTROL_REFUSAL_DOMAIN) && !strings.has_prefix(statement,"heimdall-mcp-worker-result/v1\n"))
	testing.expect(t,!verify(SIGN_ALG_ECDSA_P256_SHA256,pub,transmute([]byte)control_reply_statement(job,device,""),good.signature))
}
