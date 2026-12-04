package iface

import domain "odin_test:hub/domain"

Billing_Repository :: struct {
	ctx: rawptr,
	get_account: proc(ctx: rawptr, user_id, now: string) -> (domain.Account_Billing, domain.Domain_Error),
	list_plans: proc(ctx: rawptr) -> ([]domain.Billing_Plan, domain.Domain_Error),
	reserve_checkout: proc(ctx: rawptr, checkout: domain.Billing_Checkout, now: string) -> (domain.Billing_Checkout, bool, domain.Domain_Error),
	finish_checkout: proc(ctx: rawptr, checkout: domain.Billing_Checkout) -> domain.Domain_Error,
	apply_event: proc(ctx: rawptr, event: domain.Billing_Event, now: string) -> domain.Domain_Error,
	// Quota rows that apply to user_id: its overrides, the rows of plan_id
	// ("" = no plan rows, when plan limits are off) and the '*' rows. Read-only.
	list_quota_rows: proc(ctx: rawptr, user_id, plan_id: string) -> ([]domain.Quota_Row, domain.Domain_Error),
}
