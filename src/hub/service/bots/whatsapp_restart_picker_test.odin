package bots

import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import agent "odin_test:hub/service/agent"
import channel "odin_test:hub/service/channel"
import content "odin_test:hub/service/content"
import project "odin_test:hub/service/project"
import jsonx "odin_test:lib/jsonx"
import vault "odin_test:lib/vault"

RESTART_TEST_FEATURES :: "{\"features\":[\"bot_channel_vault_v1\",\"bot_deliver_v1\",\"instance_reconfiguration_v1\",\"acp_runtime_v1\"]}"
RESTART_TEST_RECIPE :: "{\"command\":\"claude-agent-acp\",\"args\":[],\"env\":{\"CLAUDE_AGENT_ACP_PROTOCOL\":\"v1\"},\"protocol_version\":1,\"adapter_package\":\"@agentclientprotocol/claude-agent-acp\",\"adapter_version\":\"0.108.0\"}"

Restart_Test :: struct {
	mobile: Mobile_Test,
	af: ^Activation_Fixture,
	body: string,
	sends, sequence: int,
	unknown_menu, unknown_launch, acp_ready: bool,
	commands: [dynamic]project.Runtime_Command,
}

restart_test_send :: proc(raw: rawptr, chat, body: string) -> (string,channel.Channel_Error) {
	f := (^Restart_Test)(raw)
	if chat!="fake-recipient" do return "",{kind=.Invalid_Request}
	f.body = strings.clone(body,context.temp_allocator)
	f.sends += 1
	if f.unknown_menu do return "",{kind=.Transient}
	return fmt.aprintf("restart-message-%d",f.sends),{}
}

restart_test_account :: proc(raw: rawptr) -> string { return (^Restart_Test)(raw).mobile.fake.account }

restart_test_command :: proc(raw: rawptr, cmd: project.Runtime_Command) -> (bool,domain.Domain_Error) {
	f := (^Restart_Test)(raw)
	next := project.Runtime_Command{bridge_id=strings.clone(cmd.bridge_id),command_id=strings.clone(cmd.command_id),body_json=strings.clone(cmd.body_json)}
	append(&f.commands,next)
	if f.unknown_launch do return false,domain.domain_error(.Bridge_Offline,"fixture lost transport acknowledgement")
	return true,{}
}

restart_test_catalog_get :: proc(raw: rawptr, name: string) -> (domain.Provider_Catalog_Entry,bool,domain.Domain_Error) {
	f := (^Restart_Test)(raw)
	e, found, err := placement_catalog_get(f.af.placement,name)
	if !found do return {},false,err
	if name=="claude" {
		e.acp_recipe_json = strings.clone(RESTART_TEST_RECIPE)
		e.transports_json = strings.clone("[\"acp\",\"pty\"]")
		for n in 5..=7 do append(&e.models,domain.Provider_Model{model_id=fmt.aprintf("m%d",n),state=strings.clone("active")})
	}
	return e,true,err
}

restart_test_catalog_list :: proc(raw: rawptr) -> ([dynamic]domain.Provider_Catalog_Entry,domain.Domain_Error) {
	out := make([dynamic]domain.Provider_Catalog_Entry)
	for name in ([]string{"beta","claude","alpha"}) {
		e,_,_ := restart_test_catalog_get(raw,name)
		append(&out,e)
	}
	return out,{}
}

restart_test_status :: proc(raw: rawptr, bridge: string) -> ([dynamic]domain.Bridge_Provider_Status,domain.Domain_Error) {
	f := (^Restart_Test)(raw)
	rows := make([dynamic]domain.Bridge_Provider_Status)
	if bridge=="b" do append(&rows,domain.Bridge_Provider_Status{provider=strings.clone("beta"),state=strings.clone("present")})
	if bridge=="b" || bridge=="desk" {
		adapter := "{\"installed\":true,\"state\":\"ready\",\"version\":\"0.108.0\",\"checked_at\":\"2026-11-17T12:00:20Z\"}" if f.acp_ready else "{\"state\":\"missing\"}"
		append(&rows,domain.Bridge_Provider_Status{provider=strings.clone("claude"),state=strings.clone("present"),acp_adapter_json=strings.clone(adapter)})
		append(&rows,domain.Bridge_Provider_Status{provider=strings.clone("claude"),profile_id=strings.clone("work"),state=strings.clone("present"),acp_adapter_json=strings.clone(adapter)})
	}
	return rows,{}
}

restart_test_profiles :: proc(raw: rawptr, bridge: string) -> ([dynamic]domain.Bridge_Provider_Profile,domain.Domain_Error) {
	rows := make([dynamic]domain.Bridge_Provider_Profile)
	if bridge=="b" || bridge=="desk" {
		append(&rows,domain.Bridge_Provider_Profile{provider=strings.clone("claude"),profile_id=strings.clone("work"),state=strings.clone("ok"),enabled=true})
	}
	return rows,{}
}

restart_test_open :: proc(t: ^testing.T, f: ^Restart_Test) -> bool {
	if !mobile_test_open(t,&f.mobile,"whatsapp") do return false
	f.af = &f.mobile.vault_fixture.fixture
	if !testing.expect(t,sqlite.exec(&f.af.pair.conn,
		"UPDATE bot_channel_conversion_bindings SET pairing_update_key='whatsapp:123:paired' WHERE binding_id='mobile_binding';")) { return false }
	f.acp_ready = true
	f.mobile.adapter.ctx = f
	f.mobile.adapter.send_text = restart_test_send
	f.mobile.adapter.quote_account = restart_test_account
	p := f.af.placement
	p.bridges=make([]domain.Bridge,4,context.temp_allocator)
	copy(p.bridges,[]domain.Bridge{
		{bridge_id="b",label="Source",owner_user_id="alice",status=.Online,capabilities_json=RESTART_TEST_FEATURES},
		{bridge_id="desk",label="Workstation",owner_user_id="alice",status=.Online,capabilities_json=RESTART_TEST_FEATURES},
		{bridge_id="isolated",label="Offline machine",owner_user_id="alice",status=.Offline,capabilities_json=RESTART_TEST_FEATURES},
		{bridge_id="foreign",label="Another owner's machine",owner_user_id="bob",status=.Online,capabilities_json=RESTART_TEST_FEATURES},
	})
	for id in ([]string{"desk","foreign"}) do testing.expect(t,project.bridge_runtime_registry_mark_live(&p.registry,id,false,""))
	p.provider_ids=make([]string,3,context.temp_allocator)
	copy(p.provider_ids,[]string{"beta","claude","alpha"})
	p.provider_repo.ctx=f
	p.provider_repo.get=restart_test_catalog_get
	p.provider_repo.list=restart_test_catalog_list
	p.provider_repo.list_status=restart_test_status
	p.provider_repo.list_profiles=restart_test_profiles
	p.provider_repo.list_models=nil
	p.providers.bridges=&p.bridge_repo
	f.af.agent.bridge_command_sink={ctx=f,send_runtime_command=restart_test_command}
	f.af.agent.runtime_policy={ctx=f.mobile.s,check=check_web_runtime_policy}
	policy, err := iface.placement_replace(f.mobile.s.repo,"bot_a",1,{
		{bridge_id="b",provider="*",model="*",tier=.Preferred},
		{position=1,bridge_id="desk",provider="claude",model="*",tier=.Allowed},
	},"now")
	_ = policy
	return testing.expect(t,err.code==.None,err.message)
}

restart_test_close :: proc(f: ^Restart_Test) {
	activation_fixture_close(f.af)
	vault.keyring_wipe(&f.mobile.vault_fixture.kr)
}

restart_test_event :: proc(f: ^Restart_Test, body: string, quote := "") -> channel.Inbound {
	f.sequence+=1
	e := mobile_test_event(&f.mobile,fmt.tprintf("restart-in-%d",f.sequence),body)
	e.provider_time=f.mobile.fake.now
	e.quote={quote!="",quote}
	return e
}

restart_test_intake :: proc(t: ^testing.T, f: ^Restart_Test, e: channel.Inbound, want_inserted := 0) {
	result, err := admit_canonical_whatsapp_push(f.mobile.s,{e},f.mobile.fake.now)
	testing.expect(t,err.code==.None,err.message)
	testing.expect_value(t,len(result.legacy),0)
	testing.expect_value(t,result.inserted,want_inserted)
}

restart_test_menu :: proc(t: ^testing.T,f: ^Restart_Test) -> (domain.Bot_Restart_Menu,[]Restart_Choice) {
	repo := f.mobile.s.repo
	menu, found, err := repo.restart_menu_get(repo.ctx,"mobile_binding")
	testing.expect(t,found && err.code==.None,err.message)
	options: []Restart_Choice
	testing.expect_value(t,json.unmarshal(transmute([]u8)menu.choices_json,&options,allocator=context.temp_allocator),nil)
	return menu,options
}

restart_test_choose :: proc(t: ^testing.T,f: ^Restart_Test, index: int, quote := false) -> channel.Inbound {
	menu, _ := restart_test_menu(t,f)
	command := fmt.tprintf("/restart %d",index) if quote else fmt.tprintf("/restart %s %d",menu.code,index)
	e := restart_test_event(f,command,menu.provider_message_id if quote else "")
	restart_test_intake(t,f,e)
	return e
}

restart_test_change :: proc(t: ^testing.T, f: ^Restart_Test, model := 1) -> bool {
	restart_test_intake(t,f,restart_test_event(f,"/restart"))
	_, root := restart_test_menu(t,f)
	index := 0
	for c,i in root do if c.action==.Change do index=i+1
	if !testing.expect(t,index>0) do return false
	_ = restart_test_choose(t,f,index)
	_, bridges := restart_test_menu(t,f)
	index=0
	for c,i in bridges do if c.bridge=="desk" do index=i+1
	testing.expectf(t,strings.contains(f.body,"Workstation") && !strings.contains(f.body,"Offline machine") &&
		!strings.contains(f.body,"Another owner's machine"),"unexpected synthetic machine menu: %q",f.body)
	if !testing.expect(t,index>0) do return false
	_ = restart_test_choose(t,f,index,true)
	_, models := restart_test_menu(t,f)
	testing.expect_value(t,len(models),5)
	for c in models do testing.expect(t,c.provider=="claude" && c.bridge=="desk" && c.action==.Model)
	if !testing.expect(t,model<=len(models)) do return false
	_ = restart_test_choose(t,f,model)
	return true
}

@(test)
test_whatsapp_restart_preserves_running_settings_and_never_replays :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t,virtual.arena_init_growing(&arena)==nil) do return
	defer virtual.arena_destroy(&arena)
	context.allocator=virtual.arena_allocator(&arena)
	context.temp_allocator=context.allocator
	f: Restart_Test
	if !restart_test_open(t,&f) do return
	defer restart_test_close(&f)
	// The effective ACP mode differs from the bridge's (PTY) default.
	if !testing.expect(t,sqlite.exec(&f.af.pair.conn,
		fmt.tprintf("UPDATE agent_instances SET run_count=3, runtime_status='running', startup_status='ready', provider='claude', provider_profile='work', model='m4', runtime_transport='acp', launch_epoch='old_launch' WHERE agent_instance_id='%s';",f.mobile.instance.agent_instance_id))) { return }
	open := restart_test_event(&f,"/restart")
	restart_test_intake(t,&f,open)
	menu,_ := restart_test_menu(t,&f)
	testing.expectf(t,strings.contains(f.body,"Restart with current settings") && strings.contains(f.body,"Source (b)") &&
		strings.contains(f.body,"claude · m4 · profile work · ACP"),"unexpected synthetic menu: %q",f.body)
	restart_test_intake(t,&f,open)
	testing.expect_value(t,f.sends,1)
	mismatch := restart_test_event(&f,"/restart 1","some-other-message")
	restart_test_intake(t,&f,mismatch)
	testing.expect_value(t,f.body,RESTART_FRESH)
	testing.expect_value(t,len(f.commands),0)
	confirm := restart_test_choose(t,&f,1,true)
	if !testing.expect_value(t,len(f.commands),1) do return
	testing.expect_value(t,f.commands[0].bridge_id,"b")
	testing.expect_value(t,f.commands[0].command_id,fmt.tprintf("sb_wa_restart_%s",menu.code))
	after, found, err := iface.agent_get_instance(&f.af.repos.agents,f.mobile.instance.agent_instance_id)
	if !testing.expect(t,found,err.message) do return
	testing.expect(t,after.run_count==4 && after.runtime_transport=="acp" && after.runtime_transport_override=="" &&
		after.provider=="claude" && after.provider_profile=="work" && after.model=="m4" &&
		after.conversation_id==f.mobile.instance.conversation_id && after.launch_epoch!="old_launch")
	restart_test_intake(t,&f,confirm)
	restart_test_intake(t,&f,restart_test_event(&f,fmt.tprintf("/restart %s 1",menu.code)))
	testing.expect_value(t,len(f.commands),1)
	rows, rows_err := iface.content_list_messages(&f.af.repos.content,after.conversation_id,"alice",20,"")
	testing.expect(t,rows_err.code==.None && len(rows)==0,"lifecycle controls are not agent prompts")
	restart_test_intake(t,&f,restart_test_event(&f,"1",menu.provider_message_id),1)
}

@(test)
test_whatsapp_restart_expiry_scope_and_uncertain_delivery :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t,virtual.arena_init_growing(&arena)==nil) do return
	defer virtual.arena_destroy(&arena)
	context.allocator=virtual.arena_allocator(&arena)
	context.temp_allocator=context.allocator
	f: Restart_Test
	if !restart_test_open(t,&f) do return
	defer restart_test_close(&f)

	restart_test_intake(t,&f,restart_test_event(&f,"/restart"))
	menu,_ := restart_test_menu(t,&f)
	cmd := fmt.tprintf("/restart %s 1",menu.code)
	bad_chat := restart_test_event(&f,cmd)
	bad_chat.external_chat_id="same-user-other-chat"
	restart_test_intake(t,&f,bad_chat)
	bad_user := restart_test_event(&f,cmd)
	bad_user.external_user_id="foreign-user"
	restart_test_intake(t,&f,bad_user)
	bad_account := restart_test_event(&f,cmd)
	bad_account.update_key="whatsapp:other-account:restart-choice"
	restart_test_intake(t,&f,bad_account)
	testing.expect_value(t,f.sends,1)
	testing.expect_value(t,len(f.commands),0)
	f.mobile.fake.now="2026-11-17T12:03:00Z" // equality is expired
	restart_test_intake(t,&f,restart_test_event(&f,cmd))
	testing.expect_value(t,f.body,RESTART_FRESH)
	restart_test_intake(t,&f,restart_test_event(&f,"/restart"))
	if !testing.expect(t,sqlite.exec(&f.af.pair.conn,"UPDATE bot_channel_conversion_bindings SET binding_generation=binding_generation+1 WHERE binding_id='mobile_binding';")) do return
	_ = restart_test_choose(t,&f,1)
	testing.expect_value(t,f.body,RESTART_FRESH)
	restart_test_intake(t,&f,restart_test_event(&f,"/restart"))
	if !testing.expect(t,sqlite.exec(&f.af.pair.conn,fmt.tprintf("UPDATE agent_instances SET configuration_revision=configuration_revision+1 WHERE agent_instance_id='%s';",f.mobile.instance.agent_instance_id))) do return
	_ = restart_test_choose(t,&f,1)
	testing.expect_value(t,f.body,RESTART_FRESH)
	restart_test_intake(t,&f,restart_test_event(&f,"/restart"))
	if !testing.expect(t,sqlite.exec(&f.af.pair.conn,"UPDATE bot_web_activations SET generation=generation+1 WHERE owner_user_id='alice'; UPDATE bot_channel_conversion_bindings SET activation_generation=activation_generation+1 WHERE binding_id='mobile_binding';")) do return
	_ = restart_test_choose(t,&f,1)
	testing.expect_value(t,f.body,RESTART_FRESH)
	testing.expect_value(t,len(f.commands),0)

	f.unknown_menu=true
	launch_menu := restart_test_event(&f,"/restart")
	restart_test_intake(t,&f,launch_menu)
	menu,_ = restart_test_menu(t,&f)
	testing.expect_value(t,menu.provider_message_id,"")
	sends := f.sends
	restart_test_intake(t,&f,launch_menu)
	testing.expect_value(t,f.sends,sends)
	f.unknown_menu=false
	_ = restart_test_choose(t,&f,1)
	testing.expect_value(t,len(f.commands),0)

	restart_test_intake(t,&f,restart_test_event(&f,"/restart"))
	f.unknown_launch=true
	accepted := restart_test_choose(t,&f,1)
	if !testing.expect_value(t,len(f.commands),1) do return
	testing.expect(t,strings.contains(f.body,"launch delivery is not confirmed"))
	restart_test_intake(t,&f,accepted)
	testing.expect_value(t,len(f.commands),1)
}

@(test)
test_whatsapp_restart_move_preserves_unread_and_fences_old_callbacks :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t,virtual.arena_init_growing(&arena)==nil) do return
	defer virtual.arena_destroy(&arena)
	context.allocator=virtual.arena_allocator(&arena)
	context.temp_allocator=context.allocator
	f: Restart_Test
	if !restart_test_open(t,&f) do return
	defer restart_test_close(&f)

	before := f.mobile.instance
	auth := contracts.Auth_Context{kind=.Internal_User,user_id="alice"}
	msg, saved, save_err := content.persist_user_message(&f.mobile.svc,auth,before.conversation_id,{body="fixture unread input"},"msg_picker_unread")
	if !testing.expect(t,saved,save_err.message) do return
	if !restart_test_change(t,&f,2) do return
	menu, options := restart_test_menu(t,&f)
	if !testing.expect_value(t,len(options),2) do return
	testing.expect(t,options[0].transport=="acp" && options[1].transport=="pty")
	testing.expect(t,strings.contains(f.body,"Move and restart") &&
		strings.contains(f.body,"Workstation (desk) · claude · m2 · profile claude · ACP") &&
		strings.contains(f.body,"Workstation (desk) · claude · m2 · profile claude · PTY"))
	testing.expect_value(t,len(f.commands),0)

	chosen := restart_test_choose(t,&f,1,true)
	if !testing.expect_value(t,len(f.commands),1) do return
	key := fmt.tprintf("wa_restart_%s",menu.code)
	op, found, err := iface.instance_reconfiguration_get(&f.af.repos.agents,"alice",before.agent_instance_id,key)
	if !testing.expect(t,found,err.message) do return
	testing.expect(t,op.source.bridge_id=="b" && op.destination.bridge_id=="desk" &&
		op.destination.provider=="claude" && op.destination.model=="m2" &&
		op.destination.runtime_transport=="acp" && op.phase==.Stopping)
	testing.expect_value(t,f.commands[0].bridge_id,"b")
	testing.expect(t,strings.contains(f.commands[0].body_json,"stop_agent"))
	restart_test_intake(t,&f,chosen)
	testing.expect_value(t,len(f.commands),1)
	// A destination callback cannot acknowledge the stop. The actual old
	// bridge result is the fence that allows the native destination launch.
	agent.apply_reconfiguration_command_result(&f.af.agent,"desk",op.stop_command_id,"{\"status\":\"succeeded\"}")
	testing.expect_value(t,len(f.commands),1)
	agent.apply_reconfiguration_command_result(&f.af.agent,"b",op.stop_command_id,"{\"status\":\"succeeded\"}")
	if !testing.expect_value(t,len(f.commands),2) do return
	testing.expect_value(t,f.commands[1].bridge_id,"desk")
	testing.expect_value(t,jsonx.extract_string(f.commands[1].body_json,"effective_transport",allocator=context.temp_allocator),"acp")
	row, have, row_err := iface.agent_get_instance(&f.af.repos.agents,before.agent_instance_id)
	if !testing.expect(t,have,row_err.message) do return
	testing.expect(t,row.conversation_id==before.conversation_id && row.agent_instance_id==before.agent_instance_id &&
		row.bridge_id=="desk" && row.runtime_transport=="acp" && row.launch_epoch!=before.launch_epoch)
	late_auth := contracts.Auth_Context{kind=.Instance_Token,user_id="alice",agent_instance_id=before.agent_instance_id,bridge_id=before.bridge_id}
	_, late_saved, late_err := content.send_agent_message_with_id(&f.mobile.svc,late_auth,before.agent_instance_id,{body="late fixture output"},"msg_picker_late",&before)
	testing.expect(t,!late_saved && late_err.code!=.None,"old bridge output is fenced after the move")
	rows, rows_err := iface.content_list_messages(&f.af.repos.content,row.conversation_id,"alice",20,"")
	// Native reconfiguration emits its own status event. Only user inputs
	// count here, and the original ID must remain unread.
	n_inputs := 0
	for m in rows {
		if m.direction!="user_to_agent" do continue
		n_inputs+=1
		testing.expect(t,m.message_id==msg.message_id && m.read_at=="")
	}
	testing.expect(t,rows_err.code==.None && n_inputs==1,"the original unread input remains in its canonical conversation")
	agent.apply_reconfiguration_command_result(&f.af.agent,"b",op.stop_command_id,"{\"status\":\"succeeded\"}")
	restart_test_intake(t,&f,chosen)
	testing.expect_value(t,len(f.commands),2)
}

@(test)
test_whatsapp_restart_only_offers_allowed_modes_and_rechecks_destination :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t,virtual.arena_init_growing(&arena)==nil) do return
	defer virtual.arena_destroy(&arena)
	context.allocator=virtual.arena_allocator(&arena)
	context.temp_allocator=context.allocator
	f: Restart_Test
	if !restart_test_open(t,&f) do return
	defer restart_test_close(&f)

	if !restart_test_change(t,&f) do return
	_, available := restart_test_menu(t,&f)
	if !testing.expect(t,len(available)==2 && available[0].transport=="acp") do return
	f.acp_ready=false
	_ = restart_test_choose(t,&f,1)
	testing.expect_value(t,f.body,RESTART_NONE)
	testing.expect_value(t,len(f.commands),0)
	if !restart_test_change(t,&f) do return
	_, options := restart_test_menu(t,&f)
	if !testing.expect_value(t,len(options),1) do return
	testing.expect_value(t,options[0].transport,"pty")
	testing.expect(t,!strings.contains(f.body,"· ACP") && strings.contains(f.body,"· PTY"))
	p := f.af.placement
	generation := project.bridge_runtime_registry_generation(&p.registry,"desk")
	project.bridge_runtime_registry_mark_offline(&p.registry,"desk",generation)
	_ = restart_test_choose(t,&f,1)
	testing.expect_value(t,f.body,RESTART_NONE)
	testing.expect_value(t,len(f.commands),0)
	ops, err := iface.instance_reconfiguration_list(&f.af.repos.agents,"alice",f.mobile.instance.agent_instance_id,false)
	testing.expect(t,err.code==.None && len(ops)==0,"an ineligible choice never reserves a move")
}
