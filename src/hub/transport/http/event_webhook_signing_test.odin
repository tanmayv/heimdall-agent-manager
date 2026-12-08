package http

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import sqlite "odin_test:hub/repository/sqlite"
import webhooks "odin_test:hub/service/webhooks"

// Optional body signing: once on, a request needs the bearer token AND an
// HMAC-SHA256 of its exact body under the signing secret, shown once.
@(test)
test_event_webhook_optional_body_signing :: proc(t:^testing.T) {action_api_test(t,webhook_signing_scenario)}
webhook_signing_scenario :: proc(t:^testing.T,api:^Action_API_Fixture) {
 impl:sqlite.Event_Webhook_Repo_SQLite
 f:=event_webhook_test_setup(api,&impl);event_webhook_test_bind(&f)
 defer event_webhook_limiter_destroy(&f.h.limiter)
 id,token:=event_webhook_test_create(t,&f)
 path:=fmt.tprintf("/api/v1/webhooks/%s",id)
 body:=`{"hello":"world"}`
 signed :: proc(id,token,body,header,value:string)->Request {
  req:=event_webhook_test_request(id,token,body=body)
  headers:=make([dynamic]contracts.HTTP_Header,context.temp_allocator)
  append(&headers,..req.headers)
  if header!="" do append(&headers,contracts.HTTP_Header{name=header,value=value})
  req.headers=headers[:]
  return req
 }

 // Off by default: the bearer token alone is accepted.
 testing.expect_value(t,event_webhook_test_send(&f,signed(id,token,body,"","")).status,202)

 // Turning it on issues a signing secret once, without a new token.
 on:=event_webhook_crud_handler(&f.h,action_api_request(api,"PATCH",path,`{"signing":true}`))
 testing.expect(t,on.sensitive)
 data:=action_api_data(t,on)
 secret,_:=data["signing_secret"].(string)
 testing.expectf(t,strings.has_prefix(secret,"whsig_") && len(secret)==70,"signing secret %q",secret)
 _,has_token:=data["token"];testing.expect(t,!has_token)
 testing.expect(t,data["webhook"].(json.Object)["signing_required"].(bool))
 view:=action_api_data(t,event_webhook_crud_handler(&f.h,action_api_request(api,"GET",path,"")))
 testing.expect(t,view["signing_required"].(bool))
 _,leaked:=view["signing_secret"];testing.expect(t,!leaked,"views never carry the signing secret")
 // Turning it on again keeps the secret and shows nothing.
 again:=action_api_data(t,event_webhook_crud_handler(&f.h,action_api_request(api,"PATCH",path,`{"signing":true}`)))
 _,reissued:=again["signing_secret"];testing.expect(t,!reissued)

 // Token alone, a wrong signature, a signature of another body, or a valid
 // signature with a wrong token: one 401.
 testing.expect_value(t,event_webhook_test_send(&f,signed(id,token,body,"","")).status,401)
 testing.expect_value(t,event_webhook_test_send(&f,signed(id,token,body,webhooks.SIGNATURE_HEADER,"sha256=00")).status,401)
 testing.expect_value(t,event_webhook_test_send(&f,signed(id,token,body,webhooks.SIGNATURE_HEADER,webhooks.sign(secret,`{"hello":"other"}`))).status,401)
 testing.expect_value(t,event_webhook_test_send(&f,signed(id,token,body,webhooks.SIGNATURE_HEADER,webhooks.sign("whsig_wrong",body))).status,401)
 testing.expect_value(t,event_webhook_test_send(&f,signed(id,"whsec_wrong",body,webhooks.SIGNATURE_HEADER,webhooks.sign(secret,body))).status,401)
 // A correct signature, under either header name, is accepted.
 testing.expect_value(t,event_webhook_test_send(&f,signed(id,token,body,webhooks.SIGNATURE_HEADER,webhooks.sign(secret,body))).status,202)
 testing.expect_value(t,event_webhook_test_send(&f,signed(id,token,body,"x-hub-signature-256",strings.to_upper(webhooks.sign(secret,body),context.temp_allocator))).status,202)
 // The owner's test send through the agent relay is signed by the Hub.
 test_params:=strings.concatenate({`{"id":"`,id,`","webhook_secret":"`,token,`","body":"{\"a\":1}"}`},context.temp_allocator)
 testing.expect_value(t,agent_webhook_test_call(&f,"test",test_params).status,202)

 // Rotating while on replaces both; the old signing secret stops working.
 rotated:=action_api_data(t,event_webhook_crud_handler(&f.h,action_api_request(api,"POST",fmt.tprintf("%s/rotate",path),"")))
 new_token,_:=rotated["token"].(string)
 new_secret,_:=rotated["signing_secret"].(string)
 testing.expect(t,new_secret!="" && new_secret!=secret && new_token!="" && new_token!=token)
 testing.expect_value(t,event_webhook_test_send(&f,signed(id,new_token,body,webhooks.SIGNATURE_HEADER,webhooks.sign(secret,body))).status,401)
 testing.expect_value(t,event_webhook_test_send(&f,signed(id,new_token,body,webhooks.SIGNATURE_HEADER,webhooks.sign(new_secret,body))).status,202)

 // Turning it off clears the secret; the token alone works again.
 off:=action_api_data(t,event_webhook_crud_handler(&f.h,action_api_request(api,"PATCH",path,`{"signing":false}`)))
 testing.expect(t,!off["signing_required"].(bool))
 row,e:=webhooks.get(&f.service,string(api.wire.owner),id)
 testing.expect_value(t,e.code,domain.Error_Code.None)
 testing.expect_value(t,row.signing_secret,"")
 domain.event_webhook_destroy(&row)
 testing.expect_value(t,event_webhook_test_send(&f,signed(id,new_token,body,"","")).status,202)
 testing.expect_value(t,event_webhook_crud_handler(&f.h,action_api_request(api,"PATCH",path,`{"signing":"yes"}`)).status,400)
}
