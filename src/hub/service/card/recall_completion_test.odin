package card

import "core:fmt"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import content "odin_test:hub/service/content"

@(test)
test_recall_completion_proposes_once_pending_and_project_scoped :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	h: Projector_Harness
	ph_open(t,&h,"completion_proposals",in_memory=true)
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
		fmt.tprintf(`UPDATE task_chains SET status='completed',completed_at='2',completion_summary='%s' WHERE chain_id='chain_compact';`,kt_key("sealed outcome")),
	}) {
		if !testing.expect(t,sqlite.exec(&h.conn,query),query) do return
	}
	auth := contracts.Auth_Context{kind=.Bridge_Token,user_id=string(PH_OWNER),bridge_id="brg_recall"}
	other_owner := contracts.Auth_Context{kind=.Bridge_Token,user_id="usr_foreign",bridge_id="brg_foreign"}
	items, get_err := content.recall_completion_pending(&h.content_svc,auth)
	if !testing.expect(t,get_err.code==.None && len(items)==1,get_err.message) do return
	testing.expect_value(t,items[0].project_id,"")
	stale_project := contracts.Recall_Completion_Write{
		completion_id=items[0].completion_id,memory_revision=items[0].memory_revision,digest=kt_key("draft digest"),
	}
	if !testing.expect(t,sqlite.exec(&h.conn,`UPDATE task_chains SET work_project_id='proj_compact' WHERE chain_id='chain_compact';`)) do return
	testing.expect_value(t,content.recall_completion_save(&h.content_svc,auth,stale_project).code,domain.Error_Code.Conflict)
	old, seeded, old_err := content.create_memory(&h.content_svc,ph_auth(),{
		type=.Fact,body=kt_key("previous decision"),status="active",project_ids={"proj_compact"},
	})
	if !testing.expect(t,seeded,old_err.message) do return
	pending, seeded_pending, pending_err := content.create_memory(&h.content_svc,ph_auth(),{
		type=.Fact,body=kt_key("new decision"),status="pending",project_ids={"proj_compact"},
	})
	if !testing.expect(t,seeded_pending,pending_err.message) do return
	items, get_err = content.recall_completion_pending(&h.content_svc,auth)
	if !testing.expect(t,get_err.code==.None && len(items)==1,get_err.message) do return
	stale_memory := contracts.Recall_Completion_Write{
		completion_id=items[0].completion_id,memory_revision=items[0].memory_revision,
		project_id=items[0].project_id,digest=kt_key("draft digest"),
	}
	_, rejected, rejected_err := content.reject_memory(&h.content_svc,ph_auth(),pending.memory_id)
	if !testing.expect(t,rejected,rejected_err.message) do return
	testing.expect_value(t,content.recall_completion_save(&h.content_svc,auth,stale_memory).code,domain.Error_Code.Conflict)
	items, get_err = content.recall_completion_pending(&h.content_svc,auth)
	if !testing.expect(t,get_err.code==.None && len(items)==1,get_err.message) do return
	testing.expect_value(t,items[0].project_id,"proj_compact")
	payload := contracts.Recall_Completion_Write{
		completion_id=items[0].completion_id,memory_revision=items[0].memory_revision,project_id=items[0].project_id,digest=kt_key("completed digest"),
		proposals={contracts.Recall_Completion_Proposal{
			title=kt_key("new title"),body=kt_key("new decision"),evidence=kt_key("task citation"),supersedes=old.memory_id,
		}},
	}
	testing.expect_value(t,content.recall_completion_save(&h.content_svc,other_owner,payload).code,domain.Error_Code.Not_Found)
	testing.expect_value(t,content.recall_completion_save(&h.content_svc,ph_auth(),payload).code,domain.Error_Code.Forbidden)
	invalid := payload
	invalid.digest = "plaintext"
	testing.expect_value(t,content.recall_completion_save(&h.content_svc,auth,invalid).code,domain.Error_Code.Validation_Failed)
	stale := payload
	stale.memory_revision -= 1
	testing.expect_value(t,content.recall_completion_save(&h.content_svc,auth,stale).code,domain.Error_Code.Conflict)
	stale = payload
	stale.proposals = nil
	stale.memory_revision -= 1
	testing.expect_value(t,content.recall_completion_save(&h.content_svc,auth,stale).code,domain.Error_Code.Conflict)
	stale = payload
	stale.proposals = nil
	stale.project_id = "proj_changed"
	testing.expect_value(t,content.recall_completion_save(&h.content_svc,auth,stale).code,domain.Error_Code.Conflict)
	for i in 0..<2 {
		err := content.recall_completion_save(&h.content_svc,auth,payload)
		if !testing.expect(t,err.code==.None,err.message) do return
	}
	archive, archive_err := h.tasks.chain_archive_facts(h.tasks.ctx, PH_OWNER, "chain_compact")
	testing.expect(t,archive_err.code==.None && archive.proposals_pending,archive_err.message)
	rows, err := iface.content_list_memories(&h.content,PH_OWNER)
	if !testing.expect(t,err.code==.None && len(rows)==3,err.message) do return
	for row in rows {
		if row.memory_id == old.memory_id {
			testing.expect_value(t,row.status,"active")
		} else if row.memory_id == pending.memory_id {
			testing.expect_value(t,row.status,"rejected")
		} else {
			testing.expect_value(t,row.status,"pending")
			testing.expect_value(t,row.supersedes,old.memory_id)
			testing.expect_value(t,row.evidence,payload.proposals[0].evidence)
			testing.expect(t,len(row.project_ids)==1 && row.project_ids[0]=="proj_compact")
			testing.expect_value(t,row.proposed_in_chain_id,"chain_compact")
		}
	}
	todo, _ := content.recall_completion_pending(&h.content_svc,auth)
	testing.expect_value(t,len(todo),0)
}
