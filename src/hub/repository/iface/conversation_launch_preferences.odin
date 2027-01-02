package iface
import "core:encoding/json"
import domain "odin_test:hub/domain"
Launch_Preferences_Get_Proc :: proc(ctx: rawptr, owner: string) -> (string, domain.Domain_Error)
Launch_Preferences_Save_Proc :: proc(ctx: rawptr, owner, payload: string) -> (bool, domain.Domain_Error)
launch_preferences_get :: proc(repo: ^User_Repository, owner: string) -> (string, domain.Domain_Error) {
 if repo == nil || repo.launch_preferences_get == nil do return "", domain.domain_error(.Internal_Error, "launch preferences are not configured")
 return repo.launch_preferences_get(repo.ctx, owner)
}
launch_preferences_save :: proc(repo: ^User_Repository, owner, payload: string) -> (bool, domain.Domain_Error) {
 if repo == nil || repo.launch_preferences_save == nil do return false, domain.domain_error(.Internal_Error, "launch preferences are not configured")
 return repo.launch_preferences_save(repo.ctx, owner, payload)
}
// last_launch_runtime reads the provider and model the owner last picked on a
// machine out of the saved launch preferences. Strings are temp-allocated.
last_launch_runtime :: proc(repo: ^User_Repository, owner, bridge_id: string) -> (domain.Launch_Runtime, bool) {
 if repo == nil || repo.launch_preferences_get == nil || owner == "" || bridge_id == "" do return {}, false
 payload, err := launch_preferences_get(repo, owner)
 if err.code != .None do return {}, false
 defer delete(payload)
 prefs: struct { runtimes: []domain.Launch_Runtime }
 if json.unmarshal_string(payload, &prefs, .JSON, context.temp_allocator) != nil do return {}, false
 for r in prefs.runtimes do if r.bridge_id == bridge_id do return r, true
 return {}, false
}
