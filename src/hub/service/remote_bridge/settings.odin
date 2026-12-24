// The owner's cloud bridge limits (C5.1; plan docs/plans/c5-idle-limits-increments.md
// §3.4). settings_put is the ONLY writer of remote_bridge_settings: C6.5's
// PUT /remote-bridge/settings calls it and never writes the table directly. C5.3 extends
// it (a raise above usage clears the limit hold, re-arms the alert, re-runs placement).
package remote_bridge

import "core:fmt"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"

// Accepted ranges, inclusive. 744 h is a 31-day month running non-stop.
SETTINGS_IDLE_STOP_MINUTES_MIN :: 1
SETTINGS_IDLE_STOP_MINUTES_MAX :: 120
SETTINGS_MONTHLY_HOUR_LIMIT_MIN :: 1
SETTINGS_MONTHLY_HOUR_LIMIT_MAX :: 744
SETTINGS_CONCURRENCY_CAP_MIN :: 1
SETTINGS_CONCURRENCY_CAP_MAX :: 10
SETTINGS_ALERT_PERCENT_MIN :: 1
SETTINGS_ALERT_PERCENT_MAX :: 99

// settings_get answers the owner's stored settings, or the approved defaults when none
// are stored (updated_at '').
settings_get :: proc(svc: ^Service, owner: domain.User_ID) -> (domain.Remote_Bridge_Settings, domain.Domain_Error) {
	s, found, err := iface.remote_bridge_settings_get(svc.repo, owner)
	if err.code != .None do return {}, err
	if !found do return domain.REMOTE_BRIDGE_DEFAULT_SETTINGS, {}
	return s, {}
}

// settings_validate refuses a value outside its range (Validation_Failed naming the
// field and its range).
settings_validate :: proc(s: domain.Remote_Bridge_Settings) -> domain.Domain_Error {
	check :: proc(name: string, v, lo, hi: int) -> domain.Domain_Error {
		if v < lo || v > hi do return domain.domain_error(.Validation_Failed, fmt.tprintf("%s must be between %d and %d", name, lo, hi))
		return {}
	}
	if e := check("idle_stop_minutes", s.idle_stop_minutes, SETTINGS_IDLE_STOP_MINUTES_MIN, SETTINGS_IDLE_STOP_MINUTES_MAX); e.code != .None do return e
	if e := check("monthly_hour_limit", s.monthly_hour_limit, SETTINGS_MONTHLY_HOUR_LIMIT_MIN, SETTINGS_MONTHLY_HOUR_LIMIT_MAX); e.code != .None do return e
	if e := check("concurrency_cap", s.concurrency_cap, SETTINGS_CONCURRENCY_CAP_MIN, SETTINGS_CONCURRENCY_CAP_MAX); e.code != .None do return e
	if e := check("alert_percent", s.alert_percent, SETTINGS_ALERT_PERCENT_MIN, SETTINGS_ALERT_PERCENT_MAX); e.code != .None do return e
	return {}
}

// settings_put validates and stores the owner's settings, answering what is stored. A
// refused value writes nothing. alerted_month is not the caller's to set (C5.3).
settings_put :: proc(svc: ^Service, owner: domain.User_ID, s: domain.Remote_Bridge_Settings) -> (domain.Remote_Bridge_Settings, domain.Domain_Error) {
	if owner == "" do return {}, domain.domain_error(.Validation_Failed, "owner is required")
	if e := settings_validate(s); e.code != .None do return {}, e
	if e := iface.remote_bridge_settings_put(svc.repo, owner, s, platform.clock_now(svc.clock)); e.code != .None do return {}, e
	return settings_get(svc, owner)
}
