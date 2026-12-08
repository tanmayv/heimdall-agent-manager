package webhooks

import "core:crypto"
import "core:crypto/hmac"
import "core:crypto/sha2"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import events "odin_test:hub/service/events"

Limits :: struct { body_bytes, pre_auth_per_minute, per_webhook_per_minute, failed_auth_per_ip, per_owner: int }
DEFAULT_LIMITS :: Limits{65536,1200,60,20,50}
limits_valid :: proc(l:Limits)->bool {
 return l.body_bytes>=1 && l.body_bytes<=1048576 && l.pre_auth_per_minute>=1 && l.pre_auth_per_minute<=1000000 &&
 l.per_webhook_per_minute>=1 && l.per_webhook_per_minute<=1000000 && l.failed_auth_per_ip>=1 && l.failed_auth_per_ip<=1000000 && l.per_owner>=1 && l.per_owner<=10000
}
Service :: struct { factory:^iface.Unit_Of_Work_Factory, clock:^platform.Clock, limits:Limits, experiments:^iface.Experiment_Repository }
resolve_limits :: proc(l:Limits)->Limits {return DEFAULT_LIMITS if l==Limits{} else l}
effective_limits :: proc(s:^Service)->Limits {return resolve_limits(s.limits)}
DEFAULT_DEDUPE_HEADER :: "Idempotency-Key"
Input :: struct { name:Maybe(string), enabled:Maybe(bool), dedupe_header:Maybe(string), signing:Maybe(bool) }
// Optional body signing: a sender with the signing secret sends
// SIGNATURE_HEADER (or GitHub's X-Hub-Signature-256) as "sha256=" + the
// lowercase hex HMAC-SHA256 of the raw body under that secret.
SIGNATURE_HEADER :: "X-Heimdall-Signature-256"
SIGNATURE_HEADER_GITHUB :: "X-Hub-Signature-256"
new_signing_secret :: proc()->(string,domain.Domain_Error) {
 raw,ok:=platform.random_hex(32,context.temp_allocator)
 if !ok do return "",domain.domain_error(.Internal_Error,"could not generate webhook signing secret")
 return fmt.aprintf("whsig_%s",raw),{}
}
// sign returns "sha256=<hex>" for body under secret (temp allocator).
sign :: proc(secret,body:string)->string {
 tag:[32]byte
 hmac.sum(.SHA256,tag[:],transmute([]byte)body,transmute([]byte)secret)
 return strings.concatenate({"sha256=",platform.hex_encode(tag[:],context.temp_allocator)},context.temp_allocator)
}
signature_valid :: proc(secret,body,presented:string)->bool {
 want:=sign(secret,body)
 if len(presented)!=len(want) do return false
 return crypto.compare_constant_time(transmute([]byte)want,transmute([]byte)strings.to_lower(presented,context.temp_allocator))==1
}
dedupe_header_is_credential :: proc(name:string)->bool {
 for blocked in ([]string{"Authorization","Proxy-Authorization","Cookie","Set-Cookie","X-Api-Key"}) {
  if strings.equal_fold(name,blocked) do return true
 }
 return false
}
// RFC 7230 tchar; names are ASCII tokens, without surrounding whitespace.
dedupe_header_valid :: proc(name:string)->bool {
 if len(name)==0 || len(name)>64 || dedupe_header_is_credential(name) do return false
 for ch in transmute([]u8)name {
  if (ch>='a' && ch<='z') || (ch>='A' && ch<='Z') || (ch>='0' && ch<='9') do continue
  if strings.contains_rune("!#$%&'*+-.^_`|~",rune(ch)) do continue
  return false
 }
 return true
}
hash_token :: proc(token:string)->string {
 h:sha2.Context_256; digest:[32]byte
 sha2.init_256(&h);sha2.update(&h,transmute([]byte)token);sha2.final(&h,digest[:])
 return platform.hex_encode(digest[:],context.temp_allocator)
}
equal_hash :: proc(a,b:string)->bool {
 if len(a)!=64 || len(b)!=64 do return false
 diff:u8
 for i in 0..<64 do diff |= a[i]~b[i]
 return diff==0
}
new_token :: proc()->(string,domain.Domain_Error) {
 raw,ok:=platform.random_hex(32,context.temp_allocator)
 if !ok do return "",domain.domain_error(.Internal_Error,"could not generate webhook token")
 return fmt.aprintf("whsec_%s",raw),{}
}
owned :: proc(repo:^iface.Event_Webhook_Repository,owner,id:string)->(domain.Event_Webhook,domain.Domain_Error) {
 row,found,e:=repo.get(repo.ctx,id)
 if e.code!=.None {domain.event_webhook_destroy(&row);return {},e}
 if !found || owner=="" || row.owner_user_id!=owner {
  domain.event_webhook_destroy(&row)
  return {},domain.domain_error(.Not_Found,"webhook not found")
 }
 return row,{}
}
list :: proc(s:^Service,owner:string)->([]domain.Event_Webhook,domain.Domain_Error) {
 u,ok,e:=iface.unit_of_work_begin(s.factory)
 if !ok do return nil,e
 defer iface.unit_of_work_rollback(&u)
 return u.repos.webhooks.list(u.repos.webhooks.ctx,owner)
}
get :: proc(s:^Service,owner,id:string)->(domain.Event_Webhook,domain.Domain_Error) {
 u,ok,e:=iface.unit_of_work_begin(s.factory)
 if !ok do return {},e
 defer iface.unit_of_work_rollback(&u)
 return owned(&u.repos.webhooks,owner,id)
}
// Token is returned only by create/rotate; ordinary views omit token_hash.
// signing_secret is returned (allocated) only when one was issued: signing was
// turned on, or rotated together with the token while on.
mutate :: proc(s:^Service,owner,id,operation:string,input:Input={})->(domain.Event_Webhook,string,domain.Domain_Error,string) {
 row:domain.Event_Webhook
 token,signing_secret:string
 err:domain.Domain_Error
 if owner=="" do return {},"",domain.domain_error(.Unauthenticated,"authentication required"),""
 u,ok,e:=iface.unit_of_work_begin(s.factory)
 if !ok do return {},"",e,""
 defer if u.ctx!=nil do iface.unit_of_work_rollback(&u)
 repo:=&u.repos.webhooks
 success:=false
 defer if !success {domain.event_webhook_destroy(&row);delete(token);delete(signing_secret)}
 if operation=="create" {
  rows,le:=repo.list(repo.ctx,owner)
  count:=len(rows);domain.event_webhooks_destroy(rows)
  if le.code!=.None do return {},"",le,""
  if count>=effective_limits(s).per_owner do return {},"",domain.domain_error(.Conflict,"webhook limit reached"),""
  row={webhook_id=platform.time_id_generate(nil,"wh_"),owner_user_id=strings.clone(owner),dedupe_header=strings.clone(DEFAULT_DEDUPE_HEADER),enabled=true,created_at=strings.clone(platform.clock_now(s.clock))}
 } else {
  row,err=owned(repo,owner,id)
  if err.code!=.None do return {},"",err,""
 }
 if operation=="delete" {
  err=repo.remove(repo.ctx,id)
 } else {
  if name,present:=input.name.?;present {
   if len(name)>256 do return {},"",domain.domain_error(.Validation_Failed,"webhook name exceeds 256 bytes"),""
   delete(row.name);row.name=strings.clone(name)
  }
  if header,present:=input.dedupe_header.?;present {
   if dedupe_header_is_credential(header) do return {},"",domain.domain_error(.Validation_Failed,"dedupe_header cannot use credential headers (Authorization, Proxy-Authorization, Cookie, Set-Cookie, X-Api-Key)"),""
   if !dedupe_header_valid(header) do return {},"",domain.domain_error(.Validation_Failed,"dedupe_header must be an RFC 7230 token of 1 to 64 ASCII characters"),""
   delete(row.dedupe_header);row.dedupe_header=strings.clone(header)
  }
  if enabled,present:=input.enabled.?;present do row.enabled=enabled
  if operation=="create" || operation=="rotate" {
   token,err=new_token()
   if err.code!=.None do return {},"",err,""
   delete(row.token_hash);row.token_hash=strings.clone(hash_token(token))
  }
  issue:=false
  if signing,present:=input.signing.?;present {
   if !signing {delete(row.signing_secret);row.signing_secret=""}
   issue=signing && (row.signing_secret=="" || operation=="rotate")
  } else do issue=operation=="rotate" && row.signing_secret!=""
  if issue {
   signing_secret,err=new_signing_secret()
   if err.code!=.None do return {},"",err,""
   delete(row.signing_secret);row.signing_secret=strings.clone(signing_secret)
  }
  row.signing_required=row.signing_secret!=""
  delete(row.updated_at);row.updated_at=strings.clone(platform.clock_now(s.clock))
  err=repo.save(repo.ctx,row)
 }
 if err.code!=.None do return {},"",err,""
 committed,ce:=iface.unit_of_work_commit(&u);u.ctx=nil
 if !committed do return {},"",ce,""
 success=true
 return row,token,{},signing_secret
}
Admission :: struct {ctx:rawptr, admit:proc(ctx:rawptr,id:string)->bool}
Receive_Headers :: struct {ctx:rawptr, get:proc(ctx:rawptr,name:string)->string}
Receive_Result :: enum { Accepted, Unauthorized, Limited, Invalid, Unsupported, Failed }
Receive :: struct {event_id:string,duplicate:bool}
// The only ingress repository dependencies are webhook, experiment and outbox.
// Authentication, duplicate lookup, version increment and append share one UoW.
receive :: proc(s:^Service,id,token,body,key,content_type:string,admission:Admission,test_actor:="",headers:Receive_Headers={})->(Receive,Receive_Result) {
 u,ok,_:=iface.unit_of_work_begin(s.factory)
 if !ok do return {},.Failed
 defer if u.ctx!=nil do iface.unit_of_work_rollback(&u)
 row,found,e:=u.repos.webhooks.get(u.repos.webhooks.ctx,id)
 defer domain.event_webhook_destroy(&row)
 presented:=hash_token(token)
 want:=row.token_hash if found else "0000000000000000000000000000000000000000000000000000000000000000"
 valid:=equal_hash(presented,want)
 if e.code!=.None do return {},.Failed
 if !valid || !found || !row.enabled || token=="" do return {},.Unauthorized
 if row.signing_secret!="" {
  presented:=""
  if headers.get!=nil {
   presented=headers.get(headers.ctx,SIGNATURE_HEADER)
   if presented=="" do presented=headers.get(headers.ctx,SIGNATURE_HEADER_GITHUB)
  }
  if !signature_valid(row.signing_secret,body,presented) do return {},.Unauthorized
 }
 exps,ee:=iface.experiment_list_by_owner(s.experiments,row.owner_user_id)
 defer {for exp in exps {delete(exp.owner_user_id);delete(exp.key);delete(exp.updated_at)};delete(exps)}
 if ee.code!=.None || !domain.experiment_enabled_in(exps[:],domain.ACTIONS_EXPERIMENT_KEY) do return {},.Unauthorized
 if admission.admit!=nil && !admission.admit(admission.ctx,id) do return {},.Limited
 media:=strings.trim_space(strings.split(content_type,";",context.temp_allocator)[0])
 if !strings.equal_fold(media,"application/json") do return {},.Unsupported
 event_key:=key
 if headers.get!=nil do event_key=headers.get(headers.ctx,row.dedupe_header)
 if len(event_key)>128 do return {},.Invalid
 value:json.Value
 if json.unmarshal_string(body,&value,.JSON,context.temp_allocator)!=nil do return {},.Invalid
 defer json.destroy_value(value,allocator=context.temp_allocator)
 if _,is_object:=value.(json.Object);!is_object do return {},.Invalid
 if !depth_valid(value,0) do return {},.Invalid
 event_id:=""
 if event_key!="" {
  digest:=hash_token(fmt.tprintf("%s|%s",id,event_key))
  event_id=fmt.tprintf("evt_wh_%s",digest[:32])
  exists,lookup_err:=u.repos.event_outbox.contains(u.repos.event_outbox.ctx,event_id)
  if lookup_err.code!=.None do return {},.Failed
  if exists do return {event_id=strings.clone(event_id),duplicate=true},.Accepted
 }
 actor:=test_actor
 if actor=="" do actor=fmt.tprintf("webhook:%s",id)
 event_id,e=events.emit(&u.repos.event_outbox,s.clock,{owner=row.owner_user_id,type="webhook.received",class="occurrence",entity_kind="webhook",entity_id=id,
  subject=fmt.tprintf("ev.%s.webhook.%s.received",row.owner_user_id,id),actor=actor,data=body,event_id=event_id,append_if_absent=true})
 if e.code!=.None do return {},.Failed
 if e=u.repos.webhooks.record_received(u.repos.webhooks.ctx,id,platform.clock_now(s.clock));e.code!=.None do return {},.Failed
 committed,_:=iface.unit_of_work_commit(&u);u.ctx=nil
 if !committed do return {},.Failed
 return {event_id=strings.clone(event_id)},.Accepted
}
depth_valid :: proc(v:json.Value,depth:int)->bool {
 #partial switch x in v {
 case json.Object:
  if depth>=16 do return false
  for _,child in x do if !depth_valid(child,depth+1) do return false
 case json.Array:
  if depth>=16 do return false
  for child in x do if !depth_valid(child,depth+1) do return false
 }
 return true
}
