package card

import "core:encoding/json"
import "core:fmt"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import content "odin_test:hub/service/content"

@(test)
test_recall_completion_stores_digest_and_never_proposes_memories :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	h: Projector_Harness
	ph_open(t,&h,"completion_digest_only",in_memory=true)
	defer ph_close(&h)
	h.content_svc.taskchains = &h.tasks
	h.repos.taskchains = h.tasks
	impl: sqlite.Project_Repo_SQLite
	projects := sqlite.new_project_repository(&impl,&h.conn)
	h.content_svc.projects = &projects
	_, created, project_err := iface.project_save(&projects,{
		project_id="proj_compact",owner_user_id=PH_OWNER,name="Compaction",slug="compact",
	})
	if !testing.expect(t,created,project_err.message) do return
	for query in ([]string{
		fmt.tprintf(`INSERT INTO task_chains(chain_id,owner_user_id,title,created_at,updated_at) VALUES('chain_compact','%s','chain','1','1');`,PH_OWNER),
		`UPDATE task_chains SET work_project_id='proj_compact' WHERE chain_id='chain_compact';`,
		fmt.tprintf(`UPDATE task_chains SET status='completed',completed_at='2',completion_summary='%s' WHERE chain_id='chain_compact';`,kt_key("sealed outcome")),
	}) {
		if !testing.expect(t,sqlite.exec(&h.conn,query),query) do return
	}
	old, seeded, old_err := content.create_memory(&h.content_svc,ph_auth(),{
		type=.Fact,body=kt_key("previous decision"),status="active",project_ids={"proj_compact"},
	})
	if !testing.expect(t,seeded,old_err.message) do return
	auth := contracts.Auth_Context{kind=.Bridge_Token,user_id=string(PH_OWNER),bridge_id="brg_recall"}
	other_owner := contracts.Auth_Context{kind=.Bridge_Token,user_id="usr_foreign",bridge_id="brg_foreign"}
	items, get_err := content.recall_completion_pending(&h.content_svc,auth)
	if !testing.expect(t,get_err.code==.None && len(items)==1,get_err.message) do return
	testing.expect_value(t,items[0].project_id,"proj_compact")

	// A Bridge from before this change still sends memory_revision and
	// proposals. They decode away: the digest is stored, no memory is created.
	sealed_digest := kt_key("completed digest")
	legacy := fmt.tprintf(`{{"completion_id":%d,"project_id":"proj_compact","memory_revision":7,"digest":"%s",
	  "proposals":[{{"title":"%s","body":"%s","evidence":"%s","supersedes":"%s"}}]}}`,
		items[0].completion_id,sealed_digest,kt_key("new title"),kt_key("new decision"),kt_key("task citation"),old.memory_id)
	payload: contracts.Recall_Completion_Write
	if !testing.expect(t,json.unmarshal_string(legacy,&payload)==nil,"legacy payload decodes") do return
	testing.expect_value(t,payload.digest,sealed_digest)

	testing.expect_value(t,content.recall_completion_save(&h.content_svc,other_owner,payload).code,domain.Error_Code.Not_Found)
	testing.expect_value(t,content.recall_completion_save(&h.content_svc,ph_auth(),payload).code,domain.Error_Code.Forbidden)
	invalid := payload
	invalid.digest = "plaintext"
	testing.expect_value(t,content.recall_completion_save(&h.content_svc,auth,invalid).code,domain.Error_Code.Validation_Failed)
	moved := payload
	moved.project_id = "proj_changed"
	testing.expect_value(t,content.recall_completion_save(&h.content_svc,auth,moved).code,domain.Error_Code.Conflict)
	for i in 0..<2 {
		err := content.recall_completion_save(&h.content_svc,auth,payload)
		if !testing.expect(t,err.code==.None,err.message) do return
	}
	digest, _, digest_err := h.tasks.recall_completion_digest(h.tasks.ctx,PH_OWNER,"chain_compact")
	testing.expect(t,digest_err.code==.None && digest==payload.digest,digest_err.message)
	archive, archive_err := h.tasks.chain_archive_facts(h.tasks.ctx, PH_OWNER, "chain_compact")
	testing.expect(t,archive_err.code==.None && !archive.proposals_pending,archive_err.message)
	rows, err := iface.content_list_memories(&h.content,PH_OWNER)
	if !testing.expect(t,err.code==.None && len(rows)==1,err.message) do return
	testing.expect_value(t,rows[0].memory_id,old.memory_id)
	testing.expect_value(t,rows[0].status,"active")
	todo, _ := content.recall_completion_pending(&h.content_svc,auth)
	testing.expect_value(t,len(todo),0)
}
