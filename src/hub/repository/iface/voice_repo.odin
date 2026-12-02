package iface

import c "odin_test:contracts"
import d "odin_test:hub/domain"

// All operations use a unit of work. Provider keys are always owner-scoped.
Voice_Repository :: struct {
	ctx: rawptr,
	list: proc(rawptr, string) -> ([]c.Voice_Provider, d.Domain_Error),
	get: proc(rawptr, string, string) -> (c.Voice_Provider, d.Domain_Error),
	put: proc(rawptr, c.Voice_Provider, bool) -> d.Domain_Error,
	remove: proc(rawptr, string, string) -> d.Domain_Error,
	profile: proc(rawptr, string) -> (c.Voice_Profile, d.Domain_Error),
	profile_put: proc(rawptr, string, c.Voice_Profile) -> d.Domain_Error,
	profile_remove: proc(rawptr, string) -> d.Domain_Error,
}
