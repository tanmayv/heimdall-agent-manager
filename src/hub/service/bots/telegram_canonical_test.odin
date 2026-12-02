package bots

import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import channel "odin_test:hub/service/channel"
import content "odin_test:hub/service/content"
import vault "odin_test:lib/vault"

Canonical_Poll_Fake :: struct {
	events: [2]channel.Inbound,
	reactions: [dynamic]string,
	failed_media: bool,
}

canonical_fake_poll :: proc(raw:rawptr,cursor:string,cancel:^bool,allocator:=context.allocator) -> ([]channel.Inbound,string,channel.Channel_Error) {
	f := (^Canonical_Poll_Fake)(raw)
	if cursor=="43" do return nil,strings.clone(cursor,allocator),{}
	batch := make([]channel.Inbound,len(f.events),allocator)
	for source,i in f.events {
		dest := source
		dest.update_key=strings.clone(source.update_key,allocator)
		dest.external_chat_id=strings.clone(source.external_chat_id,allocator)
		dest.external_message_id=strings.clone(source.external_message_id,allocator)
		dest.external_user_id=strings.clone(source.external_user_id,allocator)
		dest.provider_time=strings.clone(source.provider_time,allocator)
		dest.text=strings.clone(source.text,allocator)
		dest.media.file_ref=strings.clone(source.media.file_ref,allocator)
		dest.media.mime=strings.clone(source.media.mime,allocator)
		batch[i]=dest
	}
	return batch,strings.clone("43",allocator),{}
}

CANONICAL_MEDIA_PAYLOAD := [?]byte{0xff,0x00,0x13,0x91,0x2a}
canonical_fake_media :: proc(raw:rawptr, ref: string, limit: i64,allocator:=context.allocator) -> (channel.Fetched_Media,channel.Channel_Error) {
	f := (^Canonical_Poll_Fake)(raw)
	if f.failed_media do return {},{kind=.Transient}
	if ref!="verified-fake-file" || limit<i64(len(CANONICAL_MEDIA_PAYLOAD)) do return {},{kind=.Invalid_Request}
	b := make([]byte,len(CANONICAL_MEDIA_PAYLOAD),allocator)
	copy(b,CANONICAL_MEDIA_PAYLOAD[:])
	return {bytes=b,mime=strings.clone("application/pdf",allocator)},{}
}

canonical_fake_react :: proc(raw:rawptr,chat,id,emoji:string) -> channel.Channel_Error {
	f := (^Canonical_Poll_Fake)(raw)
	if chat!="fake-recipient" || id!="77" do return {kind=.Invalid_Request}
	append(&f.reactions,strings.clone(emoji,context.temp_allocator))
	return {}
}

@(test)
test_canonical_telegram_poller_keeps_mixed_owner_cursor_and_seals_media :: proc(t:^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t,virtual.arena_init_growing(&arena)==nil) do return
	defer virtual.arena_destroy(&arena)
	context.allocator=virtual.arena_allocator(&arena)
	context.temp_allocator=context.allocator
	f: Vault_Roundtrip
	if !testing.expect(t,roundtrip_boot(t,&f)) do return
	defer activation_fixture_close(&f.fixture)
	defer vault.keyring_wipe(&f.kr)
	af := &f.fixture
	s := &af.pair.service
	a, err := set_web_activation(s,"alice",true,0)
	if !testing.expect(t,err.code==.None,err.message) do return
	if !make_conversion_binding(t,af,"chb_fresh","telegram",1) do return
	svc := content.Content_Service{content=&af.repos.content,agents=&af.repos.agents,uow_factory=&af.pair.uow,clock=&af.pair.clock,ids=&af.ids}
	s.canonical_telegram=true
	s.canonical_content=&svc
	fake := Canonical_Poll_Fake{events={
		{kind=.Media,chat_is_private=true,update_key="telegram:1:41",external_chat_id="fake-recipient",external_message_id="77",external_user_id="fake-sender",
			provider_time=CONVERSION_AT,text="PDF caption",media={kind=.Document,file_ref="verified-fake-file",mime="application/pdf",size=5}},
		{kind=.Text,chat_is_private=true,update_key="telegram:1:42",external_chat_id="legacy-chat",external_user_id="legacy-sender",
			provider_time=CONVERSION_AT,text="legacy owner should not advance alone"},
	}}
	s.adapter.ctx=&fake
	s.adapter.poll=canonical_fake_poll
	s.adapter.media_fetch=canonical_fake_media
	s.adapter.react=canonical_fake_react
	repo := &af.repos.bots
	timers := default_bot_timer_config()
	s.timers=timers
	_, flag_err := iface.experiment_set(s.experiments,{owner_user_id="bob",key="bots",enabled=true,updated_at=CONVERSION_AT})
	testing.expect_value(t,flag_err.code,domain.Error_Code.None)
	testing.expect_value(t,iface.bot_insert(repo,{bot_id="bot_legacy",agent_id="agt_legacy",owner_user_id="bob",created_at=CONVERSION_AT,updated_at=CONVERSION_AT}).code,domain.Error_Code.None)
	testing.expect_value(t,iface.pairing_insert(repo,{code_hash="legacy-hash",owner_user_id="bob",bot_id="bot_legacy",provider="telegram",created_at=CONVERSION_AT,expires_at="2027-01-01"}).code,domain.Error_Code.None)
	_, _, legacy_err := iface.binding_activate(repo,{binding_id="chb_legacy",owner_user_id="bob",bot_id="bot_legacy",provider="telegram",
		external_chat_id="legacy-chat",external_user_id="legacy-sender",state=.Active,created_at=CONVERSION_AT},"legacy-hash",CONVERSION_AT)
	testing.expect_value(t,legacy_err.code,domain.Error_Code.None)
	rt:=Bots_Runtime{service=s}
	backoff:=time.Second
	f.locked=true
	delay, aborted := bots_poller_iteration(&rt,&backoff)
	testing.expect(t,!aborted && delay>0,"an unavailable owner vault withholds the whole batch")
	cursor, cursor_found, cursor_err := iface.cursor_get(repo,"telegram")
	testing.expect(t,cursor_err.code==.None && !cursor_found && cursor=="")
	legacy, _ := iface.messages_pending(repo,"bot_legacy",-1)
	testing.expect_value(t,len(legacy),0)
	f.locked=false
	delay, aborted = bots_poller_iteration(&rt,&backoff)
	testing.expect(t,!aborted && delay==0)
	cursor, cursor_found, cursor_err = iface.cursor_get(repo,"telegram")
	testing.expect(t,cursor_found && cursor_err.code==.None && cursor=="43")
	legacy, _ = iface.messages_pending(repo,"bot_legacy",-1)
	testing.expect_value(t,len(legacy),1)
	rows, rows_err := iface.content_list_messages(&af.repos.content,a.conversation_id,"alice",10,"")
	if !testing.expect(t,rows_err.code==.None && len(rows)==1,rows_err.message) do return
	caption, open_err := vault.open(rows[0].body,&f.kr)
	testing.expect(t,open_err==.Ok && caption=="PDF caption","the caption is sealed independently")
	ids: []string
	if !testing.expect(t,json.unmarshal_string(rows[0].artifact_ids_json,&ids)==nil && len(ids)==1,"canonical attachment is present") do return
	art, found, art_err := iface.content_get_artifact(&af.repos.content,ids[0])
	if !testing.expect(t,found && art_err.code==.None,art_err.message) do return
	body, body_err := vault.open(art.content,&f.kr)
	testing.expect(t,body_err==.Ok && body==string(CANONICAL_MEDIA_PAYLOAD[:]) && art.mime=="application/pdf","real bridge sealing keeps the original binary bytes")
	bots_canonical_feedback_tick(s,"telegram")
	testing.expect(t,len(fake.reactions)==1 && fake.reactions[0]==bots_queued_reaction("telegram"))
	auth := contracts.Auth_Context{kind=.Instance_Token,user_id="alice",agent_instance_id=a.agent_instance_id}
	for _ in 0..<2 {
		consume_err := content.note_agent_consumed(&svc,auth,a.agent_instance_id,{rows[0].message_id},domain.INPUT_CONSUMED_READ)
		testing.expect_value(t,consume_err.code,domain.Error_Code.None)
		bots_canonical_feedback_tick(s,"telegram")
	}
	testing.expect(t,len(fake.reactions)==2 && fake.reactions[1]==BOT_READ_REACTION,"a durable first consumption reacts exactly once")
	_, _ = bots_poller_iteration(&rt,&backoff)
	repeated, _ := iface.content_list_messages(&af.repos.content,a.conversation_id,"alice",10,"")
	testing.expect_value(t,len(repeated),1)
}

@(test)
test_canonical_telegram_pairing_requires_new_code_and_fences_same_second_updates :: proc(t:^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t,virtual.arena_init_growing(&arena)==nil) do return
	defer virtual.arena_destroy(&arena)
	context.allocator=virtual.arena_allocator(&arena)
	context.temp_allocator=context.allocator
	f: Vault_Roundtrip
	if !testing.expect(t,roundtrip_boot(t,&f)) do return
	defer activation_fixture_close(&f.fixture)
	defer vault.keyring_wipe(&f.kr)
	af := &f.fixture
	s := &af.pair.service
	now := pairing_test_clock(nil)
	if !make_conversion_binding(t,af,"chb_legacy","telegram",0,false) do return
	a, err := set_web_activation(s,"alice",true,0)
	if !testing.expect(t,err.code==.None,err.message) do return
	_, disabled_err := bots_pairing_create(s,"alice","telegram")
	testing.expect_value(t,disabled_err.code,domain.Error_Code.Conflict)
	s.canonical_telegram=true
	svc := content.Content_Service{content=&af.repos.content,agents=&af.repos.agents,uow_factory=&af.pair.uow,clock=&af.pair.clock,ids=&af.ids}
	s.canonical_content=&svc
	link, link_err := bots_pairing_create(s,"alice","telegram")
	if !testing.expect(t,link_err.code==.None,link_err.message) do return
	prefix := "?start="
	i := strings.index(link.pairing_url,prefix)
	if !testing.expect(t,i>=0) do return
	code := link.pairing_url[i+len(prefix):]
	pair := channel.Inbound{kind=.Start,text=code,chat_is_private=true,update_key="telegram:123456:40",external_chat_id="111",
		external_user_id="222",provider_time=now}
	remaining, pair_err := bots_telegram_canonical_batch(s,{pair},now)
	if !testing.expect(t,len(remaining)==0 && pair_err.code==.None,pair_err.message) do return
	binding, bound, bind_err := iface.binding_get_active_by_owner(&af.repos.bots,"alice","telegram")
	if !testing.expect(t,bound && bind_err.code==.None && binding.binding_id!="chb_legacy",bind_err.message) do return
	grant, granted, grant_err := iface.bot_channel_conversion_binding_get(&af.repos.bots,binding.binding_id)
	testing.expect(t,granted && grant_err.code==.None && grant.pairing_update_key==pair.update_key && grant.activation_generation==a.generation)
	// Use real getUpdates decoding for the initial post-pair delivery and for
	// queued/invalid updates that must neither reach the vault nor be stored.
	provider: channel.Telegram_Test_Fixture
	defer channel.telegram_test_stop(&provider)
	if !channel.telegram_test_start(t,&provider) do return
	cases := []struct {id: i64, date, text: string, accepted: bool}{
		{39,`"date":1794916800,`,"before the pairing update",false},
		{41,`"date":1794916799,`,"before the pairing second",false},
		{42,`"date":"1794916801",`,"invalid date",false},
		{43,"","missing date",false},
		{44,`"date":1794916800,`,"in the pairing second",true},
		{45,`"date":1794916801,`,"after the pairing second",true},
	}
	for c in cases {
		if !channel.telegram_test_inject_message(t,&provider,c.id,c.date,fmt.tprintf(`"text":%q`,c.text)) do return
	}
	adapter := channel.telegram_adapter(&provider.telegram)
	batch, next, poll_err := adapter.poll(adapter.ctx,"",nil)
	defer channel.inbound_destroy_batch(batch)
	defer delete(next)
	if !testing.expect(t,poll_err.kind==.None && len(batch)==len(cases),poll_err.message) do return
	testing.expect_value(t,next,"46")
	for c,i in cases {
		exchanges := f.exchanges
		result, err := accept_canonical_channel_text(s,&svc,"telegram",batch[i])
		testing.expect(t,err.code==.None && result.disposition==.Handled,err.message)
		testing.expectf(t,(result.message_id!="")==c.accepted,"canonical acceptance for %q",c.text)
		if !c.accepted do testing.expect_value(t,f.exchanges,exchanges)
	}
	rows, read_err := iface.content_list_messages(&af.repos.content,a.conversation_id,"alice",10,"")
	testing.expect(t,read_err.code==.None && len(rows)==2,read_err.message)
}

@(test)
test_canonical_telegram_large_voice_keeps_one_sealed_artifact :: proc(t: ^testing.T) {
	canonical_telegram_voice_cap(t, contracts.BOT_CHANNEL_VAULT_MAX_PLAINTEXT + 1, true)
}

@(test)
test_canonical_telegram_voice_preserves_artifact_limit_and_fallback :: proc(t: ^testing.T) {
	canonical_telegram_voice_cap(t, contracts.ARTIFACT_MAX_CONTENT_BYTES, true)
	canonical_telegram_voice_cap(t, contracts.ARTIFACT_MAX_CONTENT_BYTES + 1, false)
	canonical_telegram_voice_cap(t, channel.TELEGRAM_MEDIA_FETCH_MAX_BYTES + 1, false)
}

canonical_telegram_voice_cap :: proc(t: ^testing.T, voice_bytes: int, expected_artifact: bool) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	f: Vault_Roundtrip
	if !testing.expect(t, roundtrip_boot(t, &f)) do return
	defer activation_fixture_close(&f.fixture)
	defer vault.keyring_wipe(&f.kr)
	af := &f.fixture
	s := &af.pair.service
	a, err := set_web_activation(s, "alice", true, 0)
	if !testing.expect(t, err.code == .None, err.message) do return
	if !make_conversion_binding(t, af, "chb_fresh", "telegram", 1) do return
	svc := content.Content_Service{content=&af.repos.content, agents=&af.repos.agents, uow_factory=&af.pair.uow, clock=&af.pair.clock, ids=&af.ids}
	fixture_size := voice_bytes
	s.adapter.ctx = &fixture_size
	s.adapter.media_fetch = proc(ctx: rawptr, ref: string, limit: i64, allocator := context.allocator) -> (channel.Fetched_Media, channel.Channel_Error) {
		voice_bytes := (^int)(ctx)^
		if ref != "fake-voice" do return {}, {kind=.Invalid_Request}
		if limit < i64(voice_bytes) do return {}, {kind=.Media_Too_Large}
		b := make([]byte, voice_bytes, allocator)
		for &v, i in b do v = byte(i % 251)
		return {bytes=b, mime=strings.clone("audio/ogg", allocator)}, {}
	}
	event := channel.Inbound{kind=.Media, chat_is_private=true, update_key="telegram:1:41",
		external_chat_id="fake-recipient", external_message_id="77", external_user_id="fake-sender",
		provider_time=CONVERSION_AT, media={kind=.Voice, file_ref="fake-voice", mime="audio/ogg", size=i64(voice_bytes)}}
	result, intake_err := accept_canonical_channel_text(s, &svc, "telegram", event)
	if !testing.expect(t, result.disposition == .Handled && intake_err.code == .None, intake_err.message) do return
	rows, rows_err := iface.content_list_messages(&af.repos.content, a.conversation_id, "alice", 10, "")
	if !testing.expect(t, rows_err.code == .None && len(rows) == 1, rows_err.message) do return
	if !expected_artifact {
		body, opened := vault.open(rows[0].body, &f.kr)
		testing.expect(t, opened == .Ok && body == "not transcribed: too large")
		testing.expect_value(t, rows[0].artifact_ids_json, "[]")
		return
	}
	ids: []string
	if !testing.expect(t, json.unmarshal_string(rows[0].artifact_ids_json, &ids) == nil && len(ids) == 1,
		"voice over 16 KiB must still have exactly one original artifact") {return}
	art, found, art_err := iface.content_get_artifact(&af.repos.content, ids[0])
	if !testing.expect(t, found && art_err.code == .None && art.mime == "audio/ogg", art_err.message) do return
	body, opened := vault.open(art.content, &f.kr)
	if !testing.expect(t, opened == .Ok && len(body) == voice_bytes, "ordinary vault envelope must open to the full recording") do return
	for v, i in transmute([]byte)body {
		if v != byte(i % 251) {
			testing.expect(t, false, "original audio bytes changed")
			break
		}
	}
}

// Budgets Q6 (section 8.5): bot media that does not fit the owner's artifact
// storage is not stored; the message is delivered with a note in its place,
// and the update is handled (no retry loop).
@(test)
test_canonical_telegram_media_over_storage_quota_delivers_a_note :: proc(t:^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t,virtual.arena_init_growing(&arena)==nil) do return
	defer virtual.arena_destroy(&arena)
	context.allocator=virtual.arena_allocator(&arena)
	context.temp_allocator=context.allocator
	f: Vault_Roundtrip
	if !testing.expect(t,roundtrip_boot(t,&f)) do return
	defer activation_fixture_close(&f.fixture)
	defer vault.keyring_wipe(&f.kr)
	af := &f.fixture
	s := &af.pair.service
	a, err := set_web_activation(s,"alice",true,0)
	if !testing.expect(t,err.code==.None,err.message) do return
	if !make_conversion_binding(t,af,"chb_fresh","telegram",1) do return
	full :: proc(ctx: rawptr, owner: string, add: int) -> bool { return false }
	refuse :: proc(ctx: rawptr, owner: string, after: int) -> domain.Domain_Error { return domain.domain_error(.Plan_Limit_Reached,"storage.artifacts") }
	svc := content.Content_Service{content=&af.repos.content,agents=&af.repos.agents,uow_factory=&af.pair.uow,clock=&af.pair.clock,ids=&af.ids,
		storage_check=iface.Storage_Check{check=refuse,fits=full}}
	s.canonical_telegram=true
	s.canonical_content=&svc
	fake := Canonical_Poll_Fake{events={
		{kind=.Media,chat_is_private=true,update_key="telegram:1:41",external_chat_id="fake-recipient",external_message_id="77",external_user_id="fake-sender",
			provider_time=CONVERSION_AT,text="PDF caption",media={kind=.Document,file_ref="verified-fake-file",mime="application/pdf",size=5}},
		{kind=.Text,chat_is_private=true,update_key="telegram:1:42",external_chat_id="fake-recipient",external_message_id="78",external_user_id="fake-sender",
			provider_time=CONVERSION_AT,text="and some text"},
	}}
	s.adapter.ctx=&fake
	s.adapter.poll=canonical_fake_poll
	s.adapter.media_fetch=canonical_fake_media
	s.adapter.react=canonical_fake_react
	s.timers=default_bot_timer_config()
	rt:=Bots_Runtime{service=s}
	backoff:=time.Second
	delay, aborted := bots_poller_iteration(&rt,&backoff)
	testing.expect(t,!aborted && delay==0)
	cursor, cursor_found, _ := iface.cursor_get(&af.repos.bots,"telegram")
	testing.expect(t,cursor_found && cursor=="43","the update is handled, not retried")
	rows, rows_err := iface.content_list_messages(&af.repos.content,a.conversation_id,"alice",10,"")
	if !testing.expect(t,rows_err.code==.None && len(rows)==2,rows_err.message) do return
	noted := 0
	for row in rows {
		body, open_err := vault.open(row.body,&f.kr)
		testing.expect(t,open_err==.Ok)
		if body!=strings.concatenate({"PDF caption\n\n",CHANNEL_MEDIA_STORAGE_FULL}) do continue
		noted += 1
		ids: []string
		testing.expect(t,row.artifact_ids_json=="" || row.artifact_ids_json=="[]" || (json.unmarshal_string(row.artifact_ids_json,&ids)==nil && len(ids)==0),row.artifact_ids_json)
	}
	testing.expect_value(t,noted,1)
	listed, _ := iface.content_list_artifacts(&af.repos.content,"alice",{limit=10})
	testing.expect_value(t,len(listed),0)
}
