package content

import "core:encoding/json"
import "core:fmt"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// Bridge results of a chain knowledge check (REQ-TOPQ-3/4). Both move the
// check row for the generation the Bridge read; only a found result fires an
// event. The data contract is in contracts/knowledge_check.odin.

// The registry of Bridge event types (see bridge_events.odin).
BRIDGE_EVENT_TYPES := []Bridge_Event_Type{
{
	type = contracts.Knowledge_Check_Event_Type, scope = "chain", entity_kinds = {"chain"},
	data_keys = {
		{key = "project_id", kind = .Id},
		{key = "generation", kind = .Int, required = true},
		{key = "through", kind = .Id, required = true, max_len = 40},
		{key = "new_task_count", kind = .Int, required = true},
		{key = "new_decision_count", kind = .Int, required = true},
		{key = "new_dead_end_count", kind = .Int, required = true},
		{key = "topic_ids", kind = .Id_List, required = true, max_items = contracts.Knowledge_Check_Max_Topics},
		{key = "topic_count", kind = .Int, required = true},
		{key = "max_task_count", kind = .Int, required = true},
		{key = "matches", kind = .Id_List, required = true, stored_only = true, max_len = 2 * BRIDGE_EVENT_ID_MAX + 1,
		 max_items = contracts.Knowledge_Check_Max_Topics * contracts.Knowledge_Check_Max_Topic_Tasks},
	},
	emit = true, daily_cap = 5000, apply = knowledge_check_event_apply,
},
{
	type = contracts.Knowledge_Check_Clear_Event_Type, scope = "chain", entity_kinds = {"chain"},
	data_keys = {
		{key = "project_id", kind = .Id},
		{key = "generation", kind = .Int, required = true},
		{key = "through", kind = .Id, required = true, max_len = 40},
		{key = "new_task_count", kind = .Int, required = true},
		{key = "new_decision_count", kind = .Int, required = true},
		{key = "new_dead_end_count", kind = .Int, required = true},
	},
	emit = false, daily_cap = 5000, apply = knowledge_check_event_apply,
},
}

knowledge_check_event_apply :: proc(uow: ^iface.Unit_Of_Work, owner, bridge_id: string, event: contracts.Bridge_Event) -> (string, domain.Domain_Error) {
	data, _ := event.data.(json.Object)
	generation: i64
	#partial switch n in data["generation"] {
	case json.Integer: generation = i64(n)
	case json.Float: generation = i64(n)
	}
	through, _ := data["through"].(json.String)
	chain := event.entity.id
	if generation <= 0 || event.idempotency_key != fmt.tprintf("%s:%d", chain, generation) do return "invalid_data", {}
	found := event.type == contracts.Knowledge_Check_Event_Type
	matches := "[]"
	if found {
		topics, _ := data["topic_ids"].(json.Array)
		list, _ := data["matches"].(json.Array)
		if len(topics) == 0 || len(list) == 0 do return "invalid_data", {}
		for item in list {
			match := string(item.(json.String))
			listed := false
			for topic in topics do listed = listed || (len(match) > len(topic.(json.String)) + 1 &&
				match[:len(topic.(json.String))] == string(topic.(json.String)) && match[len(topic.(json.String))] == ':')
			if !listed do return "invalid_data", {}
		}
		encoded, err := json.marshal(list, allocator = context.temp_allocator)
		if err != nil do return "", domain.domain_error(.Internal_Error, "could not encode knowledge check matches")
		matches = string(encoded)
	}
	repo := &uow.repos.taskchains
	if repo.knowledge_check_record == nil do return "", domain.domain_error(.Internal_Error, "knowledge check repository is not configured")
	err := repo.knowledge_check_record(repo.ctx, domain.User_ID(owner), chain, generation, found, string(through), matches)
	#partial switch err.code {
	case .None: return "", {}
	case .Conflict, .Not_Found: return "stale", {}
	}
	return "", err
}
