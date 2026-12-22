// Remote-bridge lifecycle glue (C1.3): closures that connect the remote_bridge
// service to the bridge service, the vault directory and the runtime registry, which
// it must not import.
package app

import "core:fmt"
import domain "odin_test:hub/domain"
import bridge_service "odin_test:hub/service/bridge"
import project_service "odin_test:hub/service/project"
import remote_bridge_service "odin_test:hub/service/remote_bridge"
import vault_directory_service "odin_test:hub/service/vault_directory"

// remote_bridge_family_revoked is the bridge service's family-revoked hook.
remote_bridge_family_revoked :: proc(ctx: rawptr, bridge_id, family_id: string) {
	graph := (^App_Graph)(ctx)
	if graph == nil do return
	if err := remote_bridge_service.on_family_revoked(&graph.remote_bridges, bridge_id, family_id); err.code != .None {
		fmt.eprintfln("hub: remote bridge %s: needs_reenroll not recorded after a revoked token family: %s", bridge_id, err.message)
	}
}

@(private = "file")
rb_revoke_tokens :: proc(ctx: rawptr, owner: domain.User_ID, bridge_id: string) -> domain.Domain_Error {
	graph := (^App_Graph)(ctx)
	return bridge_service.revoke_bridge_tokens(&graph.bridges, bridge_id)
}

@(private = "file")
rb_retire_identity :: proc(ctx: rawptr, owner: domain.User_ID, bridge_id: string) -> domain.Domain_Error {
	graph := (^App_Graph)(ctx)
	_, err := vault_directory_service.retire_bridge_identities(&graph.vault_directory, string(owner), bridge_id, .All)
	return err
}

// remote_bridge_disable switches the owner's remote bridge off (C1.3): Worker destroy
// (best effort, audited), record -> disabled, token families revoked, vault identity
// retired (hub half deleted). The bridges row is kept. The Settings route is C6.
remote_bridge_disable :: proc(graph: ^App_Graph, owner: domain.User_ID, actor_id: string) -> domain.Domain_Error {
	deps := remote_bridge_service.Disable_Deps{ctx = graph, revoke_tokens = rb_revoke_tokens, retire_identity = rb_retire_identity}
	return remote_bridge_service.disable(&graph.remote_bridges, owner, &graph.remote_worker, deps, actor_id)
}

@(private = "file")
rb_live :: proc(ctx: rawptr, bridge_id: string) -> bool {
	graph := (^App_Graph)(ctx)
	return project_service.bridge_runtime_registry_has_live(&graph.bridge_runtime_registry, bridge_id)
}

// reaper_reconcile_remote_bridges runs once at startup: a record left starting,
// connected or draining by a restart, whose bridge has no live connection, -> sleeping.
reaper_reconcile_remote_bridges :: proc(graph: ^App_Graph) {
	moved, err := remote_bridge_service.reconcile_at_startup(&graph.remote_bridges, rb_live, graph)
	if err.code != .None {
		fmt.eprintfln("hub: remote bridge startup reconcile failed: %s", err.message)
	} else if moved > 0 {
		fmt.eprintfln("hub: remote bridge startup reconcile: %d record(s) -> sleeping", moved)
	}
}
