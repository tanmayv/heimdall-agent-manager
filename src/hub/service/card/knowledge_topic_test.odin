package card

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import content "odin_test:hub/service/content"
import topicvault "odin_test:lib/topicvault"
import vault "odin_test:lib/vault"

kt_seal :: proc(value: $T) -> string {
	key: [32]byte
	key[3] = 31
	kr, _ := vault.keyring_from_single_key(string(PH_OWNER), {8,7,6,5,4,3,2,1}, 1, key[:])
	defer vault.keyring_wipe(&kr)
	sealed, _ := topicvault.seal(value,&kr)
	return sealed
}

KT_TEST_TAG :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

kt_key :: proc(value: string) -> string {
	key: [32]byte
	key[3]=31
	kr,_:=vault.keyring_from_single_key(string(PH_OWNER),{8,7,6,5,4,3,2,1},1,key[:])
	defer vault.keyring_wipe(&kr)
	token,_:=vault.seal_string(value,&kr,context.temp_allocator)
	return token
}

kt_agent :: proc(t: ^testing.T, h: ^Projector_Harness, id, role: string, project: domain.Project_ID, owner := PH_OWNER) -> contracts.Auth_Context {
	_, made, err := iface.agent_save(&h.agents,{agent_id=id, owner_user_id=owner, name=id, slug=id, template_id=role})
	testing.expect(t,made,err.message)
	_, living, inst_err := iface.agent_save_instance(&h.agents,{agent_instance_id=id, agent_id=id, project_id=project, owner_user_id=owner})
	testing.expect(t,living,inst_err.message)
	return {kind=.Instance_Token,user_id=string(owner),agent_instance_id=id}
}

@(test)
test_knowledge_topic_agents_share_the_owners_topics_across_projects_and_roles :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	h: Projector_Harness
	ph_open(t,&h,"kt_scope",in_memory=true)
	defer ph_close(&h)
	impl: sqlite.Project_Repo_SQLite
	projects := sqlite.new_project_repository(&impl,&h.conn)
	h.content_svc.projects=&projects
	for name in ([]domain.Project_ID{"proj_a","proj_b"}) {
		_, saved, err:=iface.project_save(&projects,{project_id=name,owner_user_id=PH_OWNER,name=string(name),slug=string(name)})
		if !testing.expect(t,saved,err.message) do return
	}
	worker:=kt_agent(t,&h,"agt_work",domain.TEMPLATE_WORKER_ID,"proj_a")
	reviewer:=kt_agent(t,&h,"agt_review",domain.TEMPLATE_REVIEWER_ID,"proj_a")
	outside:=kt_agent(t,&h,"agt_other",domain.TEMPLATE_WORKER_ID,"proj_b")
	projectless:=kt_agent(t,&h,"agt_roaming",domain.TEMPLATE_WORKER_ID,"")
	other_account:=kt_agent(t,&h,"agt_foreign",domain.TEMPLATE_WORKER_ID,"","foreign_owner")
	w:=contracts.Topic_Write{action="create",key_tag=KT_TEST_TAG,sealed_key=kt_key("deploy"),header=kt_seal(contracts.Topic_Header{key="deploy",title="How is this deployed?"}),project_id="proj_a",template_id=domain.TEMPLATE_WORKER_ID}
	r, made:=content.create_topic(&h.content_svc,worker,w)
	if !testing.expect_value(t,made.code,domain.Error_Code.None) do return
	testing.expect_value(t,r.revision,i64(1))
	// The plain list stays the agent's own context, so bootstrap is unchanged.
	for auth in ([]contracts.Auth_Context{reviewer,outside,projectless,other_account}) {
		own, own_err:=content.list_topics(&h.content_svc,auth,"","")
		testing.expect_value(t,own_err.code,domain.Error_Code.None)
		testing.expect_value(t,len(own.topics),0)
	}
	// Any of the owner's agents can name the project, open the topic and add to it.
	revision:=i64(1)
	for auth in ([]contracts.Auth_Context{reviewer,outside,projectless}) {
		named, named_err:=content.list_topics(&h.content_svc,auth,"proj_a","")
		testing.expect_value(t,named_err.code,domain.Error_Code.None)
		testing.expect_value(t,named.project_id,"proj_a")
		if testing.expect_value(t,len(named.topics),1) do testing.expect_value(t,named.topics[0].topic_id,r.topic_id)
		row, get_err:=content.get_topic(&h.content_svc,auth,r.topic_id)
		testing.expect_value(t,get_err.code,domain.Error_Code.None)
		testing.expect_value(t,row.topic_id,r.topic_id)
		added, append_err:=content.topic_apply(&h.content_svc,auth,{action="append",topic_id=r.topic_id,expected_revision=revision,sections={w.header},freshness=w.header})
		testing.expect_value(t,append_err.code,domain.Error_Code.None)
		revision=added.revision
		// Rewriting still needs the owner's approval, whatever the project.
		_, replace_err:=content.topic_apply(&h.content_svc,auth,{action="replace",topic_id=r.topic_id,expected_revision=revision,header=w.header})
		testing.expect_value(t,replace_err.code,domain.Error_Code.Forbidden)
		_, made_again:=content.create_topic(&h.content_svc,auth,w)
		testing.expect_value(t,made_again.code,domain.Error_Code.Conflict)
	}
	// Another account still sees nothing, even when it names the IDs.
	_, foreign_get:=content.get_topic(&h.content_svc,other_account,r.topic_id)
	testing.expect_value(t,foreign_get.code,domain.Error_Code.Not_Found)
	_, foreign_list:=content.list_topics(&h.content_svc,other_account,"proj_a","")
	testing.expect_value(t,foreign_list.code,domain.Error_Code.Not_Found)
	_, foreign_append:=content.topic_apply(&h.content_svc,other_account,{action="append",topic_id=r.topic_id,expected_revision=revision,sections={w.header},freshness=w.header})
	testing.expect_value(t,foreign_append.code,domain.Error_Code.Not_Found)
	_, foreign_create:=content.create_topic(&h.content_svc,other_account,w)
	testing.expect_value(t,foreign_create.code,domain.Error_Code.Not_Found)
	_, concurrent:=content.create_topic(&h.content_svc,worker,w)
	testing.expect_value(t,concurrent.code,domain.Error_Code.Conflict)
	q, err:=content.get_topic(&h.content_svc,ph_auth(),r.topic_id)
	testing.expect_value(t,err.code,domain.Error_Code.None)
	testing.expect(t,q.header==w.header && len(q.sections)==3,"every agent's append is kept")
	g, global_err:=content.create_topic(&h.content_svc,worker,{action="create",key_tag=KT_TEST_TAG,sealed_key=kt_key("deploy"),header=kt_seal(contracts.Topic_Header{key="about-the-user",title="About the user"})})
	testing.expect_value(t,global_err.code,domain.Error_Code.None)
	page, _:=content.list_topics(&h.content_svc,reviewer,"","")
	if testing.expect_value(t,len(page.topics),1) do testing.expect_value(t,page.topics[0].topic_id,g.topic_id)
}

@(test)
test_knowledge_topic_approval_is_revision_bound_and_consumes_candidate :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	h: Projector_Harness
	ph_open(t,&h,"kt_approval",in_memory=true)
	defer ph_close(&h)
	h.svc.uow_factory=&h.factory
	agent:=kt_agent(t,&h,"agt_proposer",domain.TEMPLATE_WORKER_ID,"")
	owner:=ph_auth()
	old:=kt_seal(contracts.Topic_Header{key="deploy",title="How do we deploy?",pinned=true,last_updated="2026-11-01T00:00:00Z"})
	new:=kt_seal(contracts.Topic_Header{key="deploy",title="How do we roll out?",last_verified="2026-11-02T00:00:00Z"})
	section:=kt_seal(contracts.Topic_Section{title="Rollout",claims={{text="Promote staged cut",sources={{kind="commit",id="private abcd"}}}}})
	review:=kt_seal("Review the deployment change")
	_, bad:=content.create_topic(&h.content_svc,agent,{action="create",key_tag=KT_TEST_TAG,sealed_key=kt_key("deploy"),header=strings.concatenate({old," plaintext"},context.temp_allocator)})
	testing.expect_value(t,bad.code,domain.Error_Code.Validation_Failed)
	r, made:=content.create_topic(&h.content_svc,agent,{action="create",key_tag=KT_TEST_TAG,sealed_key=kt_key("deploy"),header=old})
	if !testing.expect_value(t,made.code,domain.Error_Code.None) do return
	_, bad_append:=content.topic_apply(&h.content_svc,agent,{action="append",topic_id=r.topic_id,expected_revision=1,header=new,sections={section}})
	testing.expect_value(t,bad_append.code,domain.Error_Code.Validation_Failed)
	next, appended:=content.topic_apply(&h.content_svc,agent,{action="append",topic_id=r.topic_id,expected_revision=1,sections={section},freshness=kt_seal("2026-11-04T00:00:00Z")})
	if !testing.expect_value(t,appended.code,domain.Error_Code.None) do return
	testing.expect_value(t,next.revision,i64(2))
	w:=contracts.Topic_Write{action="replace",topic_id=r.topic_id,expected_revision=next.revision,header=new}
	_, bypass:=content.topic_apply(&h.content_svc,agent,w)
	testing.expect_value(t,bypass.code,domain.Error_Code.Forbidden)
	first, proposed:=propose_topic_change(&h.svc,agent,w,review)
	if !testing.expect_value(t,proposed.code,domain.Error_Code.None) do return
	stale, competing:=propose_topic_change(&h.svc,agent,w,review)
	if !testing.expect_value(t,competing.code,domain.Error_Code.None) do return
	pending, _:=content.get_topic(&h.content_svc,owner,r.topic_id)
	testing.expect(t,pending.header==old && len(pending.sections)==1 && pending.sections[0]==section)
	id:=domain.Card_ID(first.card_id)
	card, shown:=ph_card(t,&h,id)
	testing.expect(t,shown && card.rationale==review && !strings.contains(card.operations_json,"private abcd"))
	_, visible_to_agent, get_err := get_card(&h.svc,agent,id)
	testing.expect(t,!visible_to_agent && get_err.code==.Not_Found)
	agent_cards, _ := list_cards(&h.svc,agent,{provider=TOPIC_CHANGE_PROVIDER})
	testing.expect_value(t,len(agent_cards),0)
	_, forged, _:=create_card(&h.svc,agent,{title="fake approval",provider=TOPIC_CHANGE_PROVIDER})
	testing.expect(t,!forged)
	for principal in ([]contracts.Auth_Context{agent,ph_auth("other_account")}) {
		_, accepted,_:=accept_card(&h.svc,principal,id)
		testing.expect(t,!accepted)
	}
	saved, accepted, decision:=accept_card(&h.svc,owner,id)
	if !testing.expect(t,accepted,decision.message) do return
	testing.expect(t,saved.operations_json=="[]" && saved.rationale=="","decided card does not retain proposed content")
	latest,_:=content.get_topic(&h.content_svc,owner,r.topic_id)
	testing.expect(t,latest.revision==3 && latest.header==new && len(latest.sections)==0 && latest.sealed_key==pending.sealed_key)
	_, accepted_stale, conflict:=accept_card(&h.svc,owner,domain.Card_ID(stale.card_id))
	testing.expect(t,!accepted_stale)
	testing.expect_value(t,conflict.code,domain.Error_Code.Conflict)
	rejected, ok,_:=reject_card(&h.svc,owner,domain.Card_ID(stale.card_id))
	testing.expect(t,ok && rejected.operations_json=="[]" && rejected.rationale=="")
}


@(test)
test_knowledge_topics_same_tag_concurrent_creates_are_atomic :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	h: Projector_Harness
	ph_open(t,&h,"kt_concurrent",in_memory=true)
	defer ph_close(&h)
	Create :: struct {
		repo: ^iface.Content_Repository,
		row: contracts.Topic_Sealed,
		start: ^sync.Sema,
		result: domain.Error_Code,
	}
	create :: proc(j: ^Create) {
		sync.sema_wait(j.start)
		j.result = j.repo.create_topic(j.repo.ctx,PH_OWNER,j.row,KT_TEST_TAG).code
	}
	start: sync.Sema
	key:=kt_key("same")
	header:=kt_seal(contracts.Topic_Header{title="The same question"})
	one := Create{repo=&h.content,row={topic_id="ktop_parallel1",header=header,sealed_key=key},start=&start}
	two := Create{repo=&h.content,row={topic_id="ktop_parallel2",header=header,sealed_key=key},start=&start}
	a:=thread.create_and_start_with_poly_data(&one,create)
	b:=thread.create_and_start_with_poly_data(&two,create)
	sync.sema_post(&start)
	sync.sema_post(&start)
	thread.join(a)
	thread.join(b)
	thread.destroy(a)
	thread.destroy(b)
	testing.expect(t,(one.result==.None && two.result==.Conflict) || (two.result==.None && one.result==.Conflict))
	page,erc:=content.list_topics(&h.content_svc,ph_auth(),"","")
	testing.expect(t,erc.code==.None && len(page.topics)==1)
}

@(test)
test_topic_automation_replacement_is_deduplicated_and_only_owner_applies :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	h: Projector_Harness
	ph_open(t,&h,"kt_auto_approval",in_memory=true)
	defer ph_close(&h)
	h.svc.uow_factory=&h.factory
	owner := ph_auth()
	bridge := contracts.Auth_Context{kind=.Bridge_Token,user_id=string(PH_OWNER),bridge_id="brg_fixture"}
	header := kt_seal(contracts.Topic_Header{title="Canary rollout"})
	section := contracts.Topic_Section{title="Completion evidence · chain_a",
		claims={{text="Outcome — completed. Verified.",sources={{kind="chain",id="chain_a#8"}}}},
		last_updated="2026-12-01T00:00:00Z"}
	original := kt_seal(section)
	section.claims[0].sources[0].id = "chain_a#9"
	section.last_updated = "2026-12-02T00:00:00Z"
	updated := kt_seal(section)
	result, made := content.create_topic(&h.content_svc,bridge,
		{action="create",key_tag=KT_TEST_TAG,sealed_key=kt_key("current-rule"),header=header,sections={original}})
	if !testing.expect_value(t,made.code,domain.Error_Code.None) do return
	w := contracts.Topic_Write{action="replace",topic_id=result.topic_id,expected_revision=1,
		header=header,sections={updated}}
	_, bypass := content.topic_apply(&h.content_svc,bridge,w)
	testing.expect_value(t,bypass.code,domain.Error_Code.Forbidden)
	reason := kt_seal("Review the sourced replacement")
	_, unkeyed := propose_topic_change(&h.svc,bridge,w,reason)
	testing.expect_value(t,unkeyed.code,domain.Error_Code.Forbidden)
	tag :: "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
	first, queued := propose_topic_change(&h.svc,bridge,w,reason,tag)
	if !testing.expect_value(t,queued.code,domain.Error_Code.None) do return
	second, retried := propose_topic_change(&h.svc,bridge,w,reason,tag)
	testing.expect(t,retried.code==.None && second.card_id==first.card_id)
	pending, err := content.get_topic(&h.content_svc,owner,result.topic_id)
	testing.expect(t,err.code==.None && pending.header==header && pending.revision==1 &&
		len(pending.sections)==1 && pending.sections[0]==original)
	id := domain.Card_ID(first.card_id)
	_, accepted_by_bridge,_ := accept_card(&h.svc,bridge,id)
	testing.expect(t,!accepted_by_bridge)
	accepted, ok, decision := accept_card(&h.svc,owner,id)
	if !testing.expect(t,ok,decision.message) do return
	testing.expect(t,accepted.operations_json=="[]" && accepted.rationale=="")
	live,_ := content.get_topic(&h.content_svc,owner,result.topic_id)
	testing.expect(t,live.header==header && live.revision==2 && len(live.sections)==1 && live.sections[0]==updated)
}

@(test)
test_knowledge_topic_archive_card_is_atomic_and_revision_bound :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	h: Projector_Harness
	ph_open(t, &h, "kt_archive", in_memory=true)
	defer ph_close(&h)
	h.svc.uow_factory = &h.factory
	agent := kt_agent(t, &h, "agt_archive", domain.TEMPLATE_WORKER_ID, "")
	owner := ph_auth()
	header := kt_seal(contracts.Topic_Header{title="How do we rotate the canary?", pinned=true})
	section := kt_seal(contracts.Topic_Section{title="Canary",claims={{text="Rotate after verification"}}})
	create := contracts.Topic_Write{action="create", key_tag=KT_TEST_TAG, sealed_key=kt_key("canary"), header=header, sections={section}}
	a, ea := content.create_topic(&h.content_svc, agent, create)
	other_create := create
	other_create.key_tag = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
	b, eb := content.create_topic(&h.content_svc, agent, other_create)
	if !testing.expect(t, ea.code == .None && eb.code == .None) do return
	w := contracts.Topic_Write{action="archive", topic_ids={a.topic_id,b.topic_id}, sealed_reason=kt_key("Cleanup rationale")}
	_, bypass := content.topic_archive(&h.content_svc, agent, w)
	testing.expect_value(t, bypass.code, domain.Error_Code.Forbidden)
	bad := w
	bad.sealed_reason = "unsealed private reason"
	_, refused := propose_topic_change(&h.svc, agent, bad, "")
	testing.expect_value(t, refused.code, domain.Error_Code.Validation_Failed)
	bad = w
	bad.topic_ids = {a.topic_id,"ktop_outside"}
	_, none := propose_topic_change(&h.svc, agent, bad, "")
	testing.expect_value(t, none.code, domain.Error_Code.Not_Found)
	first, proposed := propose_topic_change(&h.svc, agent, w, "")
	if !testing.expect(t, proposed.code == .None && first.card_id != "" && len(first.topic_ids) == 2) do return
	pending, shown := ph_card(t,&h,domain.Card_ID(first.card_id))
	testing.expect(t, shown && pending.title == "Archive 2 knowledge topics" && pending.rationale == w.sealed_reason)
	page, _ := content.list_topics(&h.content_svc, owner, "", "")
	testing.expect_value(t, len(page.topics), 2)
	_, changed := content.topic_apply(&h.content_svc, owner, {action="pin",topic_id=b.topic_id,expected_revision=b.revision,header=header})
	if !testing.expect_value(t, changed.code, domain.Error_Code.None) do return
	_, accepted_stale, conflict := accept_card(&h.svc, owner, domain.Card_ID(first.card_id))
	testing.expect(t, !accepted_stale && conflict.code == .Conflict)
	unchanged, check := content.get_topic(&h.content_svc, owner, a.topic_id)
	testing.expect(t, check.code == .None && !unchanged.archived && unchanged.revision == a.revision, "a stale second topic must roll back the first")
	second, proposed_again := propose_topic_change(&h.svc, agent, w, "")
	if !testing.expect_value(t, proposed_again.code, domain.Error_Code.None) do return
	decided, accepted, accept_err := accept_card(&h.svc, owner, domain.Card_ID(second.card_id))
	if !testing.expect(t, accepted, accept_err.message) do return
	testing.expect(t, decided.operations_json == "[]" && decided.rationale == "")
	for viewer in ([]contracts.Auth_Context{owner,agent}) {
		hidden, _ := content.list_topics(&h.content_svc, viewer, "", "")
		testing.expect_value(t, len(hidden.topics), 0)
		all, err := content.list_topics(&h.content_svc, viewer, "", "", true)
		testing.expect(t, err.code == .None && len(all.topics) == 2 && all.topics[0].archived && all.topics[1].archived)
	}
	protected, _ := content.get_topic(&h.content_svc, owner, a.topic_id, true)
	testing.expect(t, protected.archived && protected.sealed_status_reason == w.sealed_reason)
	_, duplicate := content.create_topic(&h.content_svc, agent, create)
	testing.expect_value(t, duplicate.code, domain.Error_Code.Conflict)
	restore, requested := propose_topic_change(&h.svc, agent, {action="unarchive",topic_ids={a.topic_id}}, "")
	if !testing.expect_value(t, requested.code, domain.Error_Code.None) do return
	_, restored, restore_err := accept_card(&h.svc, owner, domain.Card_ID(restore.card_id))
	if !testing.expect(t, restored, restore_err.message) do return
	row, get_err := content.get_topic(&h.content_svc, agent, a.topic_id)
	testing.expect(t, get_err.code == .None && !row.archived && row.header == header && len(row.sections) == 1 && row.sections[0] == section)
}

@(test)
test_topic_archive_duplicate_cards_retire_on_accept_and_attention_reload :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	h: Projector_Harness
	ph_open(t, &h, "kt_stale_duplicates", in_memory=true)
	defer ph_close(&h)
	h.svc.uow_factory = &h.factory
	agent := kt_agent(t, &h, "agt_cleanup", domain.TEMPLATE_WORKER_ID, "")
	owner := ph_auth()
	create := contracts.Topic_Write{
		action="create", key_tag=KT_TEST_TAG, sealed_key=kt_key("old-rule"),
		header=kt_seal(contracts.Topic_Header{title="An obsolete rule"}),
	}
	target, created := content.create_topic(&h.content_svc, agent, create)
	if !testing.expect_value(t, created.code, domain.Error_Code.None) do return
	create.key_tag = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
	other, created_other := content.create_topic(&h.content_svc, agent, create)
	if !testing.expect_value(t, created_other.code, domain.Error_Code.None) do return
	write := contracts.Topic_Write{
		action="archive", topic_id=target.topic_id, expected_revision=target.revision, sealed_reason=kt_key("Obsolete"),
	}
	first, proposed := propose_topic_change(&h.svc, agent, write, "")
	if !testing.expect_value(t, proposed.code, domain.Error_Code.None) do return
	retry, retried := propose_topic_change(&h.svc, agent, write, "")
	testing.expect(t, retried.code == .None && retry.card_id == first.card_id, "an identical proposal must reuse its pending card")
	a := domain.Card_ID(first.card_id)
	// Seed a pre-fix duplicate even when new proposals are deduplicated.
	duplicate, found := ph_card(t, &h, a)
	if !testing.expect(t, found) do return
	b := domain.Card_ID("crd_legacy_archive_duplicate")
	duplicate.card_id = b
	_, inserted, insert_err := iface.card_create(&h.cards, duplicate)
	if !testing.expect(t, inserted, insert_err.message) do return
	batch, proposed_batch := propose_topic_change(&h.svc, agent, {action="archive", topic_ids={target.topic_id, other.topic_id}}, "")
	if !testing.expect_value(t, proposed_batch.code, domain.Error_Code.None) do return
	_, archived, archive_err := accept_card(&h.svc, owner, domain.Card_ID(batch.card_id))
	if !testing.expect(t, archived, archive_err.message) do return

	_, accepted, decision := accept_card(&h.svc, owner, a)
	testing.expect(t, !accepted && decision.code == .Conflict, "stale Accept must not apply a second archive")
	retired, _ := ph_card(t, &h, a)
	testing.expect(t, retired.status == domain.CARD_STATUS_RESOLVED && retired.operations_json == "[]" && retired.rationale == "",
		"stale Accept retires the card and consumes its candidate")
	for _ in 0..<2 {
		deck, list_err := list_attention(&h.svc, owner, "all", "approval", true, {light=true})
		testing.expect(t, list_err.code == .None && deck.counts.approval == 0 && len(deck.items) == 0,
			"the other legacy duplicate must not survive the attention reload")
	}
	retired, _ = ph_card(t, &h, b)
	testing.expect(t, retired.status == domain.CARD_STATUS_RESOLVED && retired.operations_json == "[]" && retired.rationale == "")
	already_gone, rejected, reject_err := reject_card(&h.svc, owner, b)
	testing.expect(t, rejected && reject_err.code == .None && already_gone.status == domain.CARD_STATUS_RESOLVED,
		"a Reject racing automatic retirement must still succeed")
}

@(test)
test_topic_card_can_be_rejected_after_unarchive :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	h: Projector_Harness
	ph_open(t, &h, "kt_stale_reject", in_memory=true)
	defer ph_close(&h)
	h.svc.uow_factory = &h.factory
	agent := kt_agent(t, &h, "agt_restore", domain.TEMPLATE_WORKER_ID, "")
	owner := ph_auth()
	target, created := content.create_topic(&h.content_svc, agent, {
		action="create", key_tag=KT_TEST_TAG, sealed_key=kt_key("restore"),
		header=kt_seal(contracts.Topic_Header{title="A restorable rule"}),
	})
	if !testing.expect_value(t, created.code, domain.Error_Code.None) do return
	archived, archive_err := content.topic_archive(&h.content_svc, owner, {action="archive", topic_id=target.topic_id, expected_revision=target.revision})
	if !testing.expect_value(t, archive_err.code, domain.Error_Code.None) do return
	write := contracts.Topic_Write{action="unarchive", topic_id=target.topic_id, expected_revision=archived.revision}
	first, proposed := propose_topic_change(&h.svc, agent, write, "")
	second, also_proposed := propose_topic_change(&h.svc, agent, write, "")
	if !testing.expect(t, proposed.code == .None && also_proposed.code == .None && first.card_id != second.card_id) do return
	_, restore_err := content.topic_archive(&h.content_svc, owner, write)
	if !testing.expect_value(t, restore_err.code, domain.Error_Code.None) do return
	rejected, ok, err := reject_card(&h.svc, owner, domain.Card_ID(first.card_id))
	testing.expect(t, ok && err.code == .None && rejected.status == domain.CARD_STATUS_REJECTED && rejected.operations_json == "[]")
	deck, list_err := list_attention(&h.svc, owner, "all", "approval", true, {light=true})
	testing.expect(t, list_err.code == .None && len(deck.items) == 0)
	stale, _ := ph_card(t, &h, domain.Card_ID(second.card_id))
	testing.expect_value(t, stale.status, domain.CARD_STATUS_RESOLVED)
}

when ODIN_OS == .Windows { foreign import kt_test_sqlite "system:sqlite3.lib" }
else { foreign import kt_test_sqlite "system:sqlite3" }
@(default_calling_convention="c")
foreign kt_test_sqlite {
	@(link_name="sqlite3_trace_v2")
	kt_sql_trace :: proc(db: sqlite.sqlite3, mask: c.uint, cb: proc "c"(c.uint, rawptr, rawptr, rawptr) -> c.int, data: rawptr) -> c.int ---
}

KT_Topic_Reads :: struct {
	statements, content_statements: int,
}
kt_trace_topic_reads :: proc "c"(mask: c.uint, data, _, sql: rawptr) -> c.int {
	if mask != 1 do return 0
	context = runtime.default_context()
	query := string(cstring(sql))
	if strings.contains(query, "knowledge_topics") {
		counts := (^KT_Topic_Reads)(data)
		counts.statements += 1
		if strings.contains(query, "sections_json") do counts.content_statements += 1
	}
	return 0
}

@(test)
test_topic_attention_counts_check_a_full_batch_with_one_metadata_statement :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	h: Projector_Harness
	ph_open(t, &h, "kt_counts_batch", in_memory=true)
	defer ph_close(&h)
	h.svc.uow_factory = &h.factory
	agent := kt_agent(t, &h, "agt_batch", domain.TEMPLATE_WORKER_ID, "")
	ids: [contracts.TOPIC_ARCHIVE_BATCH_LIMIT]string
	header := kt_seal(contracts.Topic_Header{title="Rule in a batch"})
	section := kt_seal(contracts.Topic_Section{title="Example", claims={{text="A stored section is not needed for counts"}}})
	key := kt_key("batch")
	for &id, i in ids {
		created, err := content.create_topic(&h.content_svc, agent, {
			action="create", key_tag=fmt.tprintf("%064x", i+1), header=header, sealed_key=key, sections={section},
		})
		if !testing.expect_value(t, err.code, domain.Error_Code.None) do return
		id = created.topic_id
	}
	proposal, proposed := propose_topic_change(&h.svc, agent, {action="archive", topic_ids=ids[:]}, "")
	if !testing.expect_value(t, proposed.code, domain.Error_Code.None) do return

	reads: KT_Topic_Reads
	if !testing.expect_value(t, kt_sql_trace(h.conn.db, 1, kt_trace_topic_reads, &reads), c.int(0)) do return
	defer kt_sql_trace(h.conn.db, 0, nil, nil)
	deck, err := list_attention(&h.svc, ph_auth(), "all", "", false)
	testing.expect(t, err.code == .None && deck.counts.approval == 1 && len(deck.items) == 0)
	pending, found := ph_card(t, &h, domain.Card_ID(proposal.card_id))
	testing.expect(t, found && pending.status == domain.CARD_STATUS_PENDING, "counts preserve a valid batch")
	testing.expect_value(t, reads.content_statements, 0)
	testing.expect_value(t, reads.statements, 1)
}
