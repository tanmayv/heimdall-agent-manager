package main

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:sync"
import "core:testing"
import vault "odin_test:lib/vault"

@(test)
test_chain_digest_receipt_follows_index_commit_and_replays_on_failure :: proc(t: ^testing.T) {
	sync.mutex_lock(&task_chain_search_global_test_mutex)
	defer sync.mutex_unlock(&task_chain_search_global_test_mutex)
	bridge_task_chain_search_set_vault_locked(false)
	defer bridge_task_chain_search_set_vault_locked(false)
	generation, unlocked := bridge_task_chain_search_admission()
	if !testing.expect(t,unlocked) do return
	kr := test_keyring_two_epochs(TEST_VAULT_KEY_HEX,TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	sealed := test_vault_seal("tungsten index receipt",TEST_ENC_VAULT_KEY,2)
	defer delete(sealed)
	body := fmt.tprintf(`{{"data":{{"next_revision":2,"documents":[{{"revision":2,"operation":"upsert",
	"chain_id":"chain_digest_ack","status":"completed","digest_completion_id":87,"description":"%s"}}]}}}}`,sealed)
	docs, removed, after, _, parsed := bridge_task_chain_search_parse_feed(body,&kr)
	defer bridge_task_chain_search_documents_destroy(docs)
	defer bridge_task_chain_search_strings_destroy(removed)
	if !testing.expect(t,parsed && len(docs)==1 && after==2) do return
	testing.expect_value(t,docs[0].digest_completion_id,i64(87))

	before_receipt :: proc(ids: []i64) -> bool {
		// If the rejected index write ever reaches this sender, publish would
		// report success and the fixture below would fail.
		return len(ids)>0
	}
	invalid := [?]Task_Chain_Search_Document{docs[0]}
	invalid[0].description = "vault:unopened"
	testing.expect(t,!bridge_chain_search_publish_page(invalid[:],nil,0,after,generation,before_receipt))
	ready, _, revision := bridge_task_chain_search_status()
	testing.expect(t,!ready && revision==0)

	fail_send :: proc(ids: []i64) -> bool { return false }
	testing.expect(t,!bridge_chain_search_publish_page(docs,nil,0,after,generation,fail_send))
	stale: bool
	ready, stale, revision = bridge_task_chain_search_status()
	testing.expect(t,ready && stale && revision==0,"failed receipt must leave a replayable cursor")
	check_send :: proc(ids: []i64) -> bool {
		hits, ok, _, revision := bridge_task_chain_search_query("tungsten","","",5)
		defer task_chain_search_hits_destroy(hits)
		return ok && revision==2 && len(hits)==1 && hits[0].chain_id=="chain_digest_ack" &&
			len(ids)==1 && ids[0]==87
	}
	testing.expect(t,bridge_chain_search_publish_page(docs,nil,0,after,generation,check_send))
	_, stale, revision = bridge_task_chain_search_status()
	testing.expect(t,!stale && revision==2)
}

@(test)
test_archive_report_agent_route_is_read_only :: proc(t: ^testing.T) {
	route := bridge_agent_route("agent.task_chain.archive_readiness",`{"chain_id":"chain_fixture","after":"chain_cursor"}`)
	testing.expect(t,route.kind==.Raw && !route.send_body)
	testing.expect_value(t,route.path[len(route.path)-1],"archive-readiness")
	testing.expect_value(t,len(route.query),2)
}

// The incremental change feed reads the digest receipt id from the
// description ciphertext after decrypting it: the ciphertext must still be
// alive then (a use-after-free here crashed the bridge mid-turn on 2026-12-08).
@(test)
test_chain_search_parse_changes_keeps_digest_receipt_id :: proc(t: ^testing.T) {
	kr := test_keyring_two_epochs(TEST_VAULT_KEY_HEX,TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	sealed := test_vault_seal("tungsten change receipt",TEST_ENC_VAULT_KEY,2)
	defer delete(sealed)
	// Freed memory is zeroed, so a read after free sees no "vault:" prefix
	// (and no receipt id) instead of the stale bytes.
	poison := Test_Poison_Allocator{backing = context.allocator}
	poison.sizes.allocator = runtime.heap_allocator()
	defer delete(poison.sizes)
	context.allocator = test_poison_allocator(&poison)
	body := fmt.tprintf(`{{"data":{{"next_revision":3,"documents":[{{"revision":3,"operation":"upsert",
	"chain_id":"chain_digest_change","status":"completed","digest_completion_id":91,"description":"%s"}},
	{{"revision":3,"operation":"delete","chain_id":"chain_digest_gone"}}]}}}}`,sealed)
	changes, next, has_more, parsed := bridge_task_chain_search_parse_changes(body,&kr)
	defer bridge_task_chain_search_changes_destroy(changes)
	if !testing.expect(t,parsed && len(changes)==2 && next==3 && !has_more) do return
	testing.expect_value(t,changes[0].document.description,"tungsten change receipt")
	testing.expect_value(t,changes[0].document.digest_completion_id,i64(91))
	testing.expect_value(t,changes[1].operation,"delete")
}

// Test_Poison_Allocator zeroes every block it frees, so a use after free
// reads zeros deterministically.
Test_Poison_Allocator :: struct {
	backing: runtime.Allocator,
	sizes:   map[rawptr]int,
}

test_poison_allocator :: proc(p: ^Test_Poison_Allocator) -> runtime.Allocator {
	return {procedure = test_poison_allocator_proc, data = p}
}

test_poison_allocator_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int,
                                   old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	p := cast(^Test_Poison_Allocator)data
	if (mode == .Free || mode == .Resize || mode == .Resize_Non_Zeroed) && old_memory != nil {
		if n, known := p.sizes[old_memory]; known && mode == .Free do mem.zero(old_memory, n)
		delete_key(&p.sizes, old_memory)
	}
	result, err := p.backing.procedure(p.backing.data, mode, size, alignment, old_memory, old_size, loc)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if err == nil && raw_data(result) != nil do p.sizes[raw_data(result)] = len(result)
	case .Free_All:
		clear(&p.sizes)
	}
	return result, err
}
