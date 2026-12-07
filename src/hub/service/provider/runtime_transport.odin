package provider

import "core:encoding/json"
import "core:strings"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

Provider_Settings_Update :: struct {
 has_enabled, enabled, has_transport: bool,
 transport, profile_id: string, // empty transport clears the override
}

// runtime_transport_validate checks one chosen transport against the catalog
// entry: it must be listed in transports, and ACP needs a valid recipe.
runtime_transport_validate :: proc(entry: domain.Provider_Catalog_Entry, transport: string) -> domain.Domain_Error {
 if !contracts.provider_supports_transport(entry.transports_json,transport) do return domain.domain_error(.Invalid_Transport,"transport is not supported by this provider")
 if transport=="acp" && !contracts.acp_provider_recipe_valid(entry.provider, entry.acp_recipe_json) do return domain.domain_error(.ACP_Unavailable,"provider ACP recipe is invalid")
 return {}
}

// Where a resolved transport came from, highest precedence last.
Runtime_Transport_Source :: enum u8 {
 Catalog_Default,   // provider_catalog.default_transport
 Profile_Setting,   // bridge_provider_settings.transport of the bridge + profile
 Entry_Transport,   // a Provider Group entry's transport pin
 Instance_Override, // agent_instances.runtime_transport_override
}

// The result of resolve_runtime_transport_ex. transport is a literal ("pty" or
// "acp"), never allocated. acp_fallback is set when ACP was only the catalog
// default, was not ready for this bridge and profile, and the catalog also lists
// PTY, so PTY was chosen instead (REQ-ACP-DEF-4); acp_fallback_reason is the
// readiness verdict behind it, for an auditable notice.
Runtime_Transport_Resolution :: struct {
 transport:           string,
 source:              Runtime_Transport_Source,
 acp_fallback:        bool,
 acp_fallback_reason: contracts.ACP_Availability_Reason,
}

// resolve_runtime_transport is the Hub's one transport resolver (G6, G7): every
// launch and reconfiguration calls it, and the provider-status view calls its
// precedence helper runtime_transport_select with the inputs it already holds;
// nothing else applies the precedence. The transport is chosen per provider profile.
//
// Precedence (highest first, REQ-ACP-DEF-2):
//   1. instance_override: one agent instance's explicit choice ("pty" | "acp"),
//      set through instance reconfiguration (agent_instances.runtime_transport_override);
//   2. entry_transport: the selected Provider Group entry's pin ("pty" | "acp";
//      "" when the entry has none or the launch names no group);
//   3. the profile's setting on this bridge (bridge_provider_settings.transport
//      of bridge_id + profile_id; "" profile_id is the provider's default profile);
//   4. the catalog default_transport.
// Every source passes the same catalog support/recipe checks. check_ready adds
// the ACP readiness gate for the selected profile (require_acp_ready): a launch
// checks it immediately before freezing the result; false returns the selection
// only, as the provider-status view shows it. An explicit ACP choice (1-3) that
// is not ready fails closed; ACP that is only the catalog default falls back to
// PTY when the catalog lists PTY (runtime_transport_default_falls_back).
// The result is caller-owned (context.allocator).
resolve_runtime_transport :: proc(service: ^Provider_Service, bridge_id, provider, profile_id: string, instance_override: string = "", check_ready := true, entry_transport: string = "") -> (string, domain.Domain_Error) {
 resolution,err:=resolve_runtime_transport_ex(service,bridge_id,provider,profile_id,instance_override,entry_transport,check_ready)
 if err.code!=.None do return "",err
 return strings.clone(resolution.transport),{}
}

// resolve_runtime_transport_ex is resolve_runtime_transport with the source of
// the choice and any ACP-to-PTY fallback reported (see Runtime_Transport_Resolution).
resolve_runtime_transport_ex :: proc(service: ^Provider_Service, bridge_id, provider, profile_id: string, instance_override: string = "", entry_transport: string = "", check_ready := true) -> (Runtime_Transport_Resolution, domain.Domain_Error) {
 if instance_override!="" && !contracts.runtime_transport_valid(instance_override) do return {},domain.domain_error(.Invalid_Transport,"runtime_transport must be 'pty' or 'acp'")
 if entry_transport!="" && !contracts.runtime_transport_valid(entry_transport) do return {},domain.domain_error(.Invalid_Transport,"provider group entry transport must be 'pty' or 'acp'")
 entry,found,err:=iface.provider_catalog_get(service.repo,provider)
 if err.code!=.None do return {},err
 if !found do return {},domain.domain_error(.Unprocessable_Entity,"provider is unknown or deprecated")
 defer domain.provider_catalog_entry_destroy(entry)
 profile:=domain.profile_effective_id(provider,profile_id)
 setting:=""
 if instance_override=="" && entry_transport=="" {
  read_err: domain.Domain_Error
  setting,read_err=iface.get_provider_transport(service.repo,bridge_id,provider,profile)
  if read_err.code!=.None do return {},read_err
 }
 defer delete(setting)
 selected,source,serr:=runtime_transport_select_source(entry,setting,instance_override,entry_transport)
 if serr.code!=.None do return {},serr
 resolution:=Runtime_Transport_Resolution{transport=selected,source=source}
 if check_ready && selected=="acp" {
  verdict,report,has_status,verr:=acp_profile_verdict(service,bridge_id,entry,profile)
  if verr.code!=.None do return {},verr
  if verdict.reason!=.Ready {
   if !runtime_transport_default_falls_back(entry,source,verdict) do return {},acp_availability_error(entry.provider,verdict,report,has_status)
   resolution.transport="pty"
   resolution.acp_fallback=true
   resolution.acp_fallback_reason=verdict.reason
  }
 }
 return resolution,{}
}

// runtime_transport_select is the precedence itself, for an already-loaded
// catalog entry and profile setting: instance override, else the group entry's
// pin, else the profile's setting, else the catalog default, validated against
// the entry. Only resolve_runtime_transport and the provider-status view (which
// already holds both inputs) call it. The result is a literal.
runtime_transport_select :: proc(entry: domain.Provider_Catalog_Entry, profile_setting, instance_override: string, entry_transport: string = "") -> (string, domain.Domain_Error) {
 transport,_,err:=runtime_transport_select_source(entry,profile_setting,instance_override,entry_transport)
 return transport,err
}

// runtime_transport_select_source is runtime_transport_select that also names
// the source the choice came from.
runtime_transport_select_source :: proc(entry: domain.Provider_Catalog_Entry, profile_setting, instance_override, entry_transport: string) -> (string, Runtime_Transport_Source, domain.Domain_Error) {
 if entry.state!="active" do return "",.Catalog_Default,domain.domain_error(.Unprocessable_Entity,"provider is unknown or deprecated")
 transport,source:=instance_override,Runtime_Transport_Source.Instance_Override
 if transport=="" do transport,source=entry_transport,.Entry_Transport
 if transport=="" do transport,source=profile_setting,.Profile_Setting
 if transport=="" do transport,source=contracts.runtime_transport_or_pty(entry.default_transport),.Catalog_Default
 if terr:=runtime_transport_validate(entry,transport);terr.code!=.None do return "",source,terr
 // Return literals: callers may outlive the inputs.
 return ("acp" if transport=="acp" else "pty"),source,{}
}

// runtime_transport_default_falls_back is the REQ-ACP-DEF-4 PTY fallback rule:
// ACP that is only the catalog default, not ready on this bridge/profile, for a
// provider whose catalog also lists PTY, launches on PTY instead of failing.
// An explicit ACP choice (instance override, group entry pin or the profile's
// setting) never falls back. Pure, so the provider-status view and Provider
// Group selection apply the same rule as launches.
runtime_transport_default_falls_back :: proc(entry: domain.Provider_Catalog_Entry, source: Runtime_Transport_Source, verdict: contracts.ACP_Availability) -> bool {
 return source==.Catalog_Default && verdict.reason!=.Ready && contracts.provider_supports_transport(entry.transports_json,"pty")
}

// require_acp_ready gates ACP for one profile (profile_id is effective; the
// provider id is the default profile). redetect: a non-ready report asks the
// online bridge to re-detect (G5, acp_redetect.odin); the settings save passes
// false because its handler starts the tracked install/Re-check itself.
require_acp_ready :: proc(service: ^Provider_Service, bridge_id: string, entry: domain.Provider_Catalog_Entry, profile_id: string, redetect := true) -> domain.Domain_Error {
 verdict,report,has_status,err:=acp_profile_verdict(service,bridge_id,entry,profile_id,redetect)
 if err.code!=.None do return err
 return acp_availability_error(entry.provider,verdict,report,has_status)
}

// acp_profile_verdict reads the bridge and its ACP reports and classifies ACP
// for one profile (classify_acp_profile_availability). report is the adapter
// report the verdict came from (temp-allocated); has_status says whether the
// bridge has a status row for it. redetect: see require_acp_ready.
acp_profile_verdict :: proc(service: ^Provider_Service, bridge_id: string, entry: domain.Provider_Catalog_Entry, profile_id: string, redetect := true) -> (verdict: contracts.ACP_Availability, report: string, has_status: bool, err: domain.Domain_Error) {
 bridge,found,berr:=iface.bridge_get_bridge(service.bridges,bridge_id)
 if berr.code!=.None do return {},"",false,berr
 if !found do return {},"",false,domain.domain_error(.Not_Found,"bridge not found")
 defer domain.bridge_destroy(&bridge)
 profile:=domain.profile_effective_id(entry.provider,profile_id)
 adapter_json,profile_json:="",""
 // Only bridges that support ACP need their adapter status read.
 if contracts.bridge_supports_acp_runtime(bridge.capabilities_json) {
  statuses,serr:=iface.bridge_provider_status_list(service.repo,bridge_id)
  if serr.code!=.None do return {},"",false,serr
  defer domain.bridge_provider_statuses_destroy(statuses)
  for status in statuses {
   if status.provider!=entry.provider do continue
   id:=domain.profile_effective_id(status.provider,status.profile_id)
   if id==entry.provider {adapter_json=strings.clone(status.acp_adapter_json,context.temp_allocator);has_status=true}
   if id==profile && profile!=entry.provider do profile_json=strings.clone(status.acp_adapter_json,context.temp_allocator)
  }
 }
 verdict,report=classify_acp_profile_availability(entry.provider,entry.acp_recipe_json,bridge.capabilities_json,adapter_json,profile,profile_json)
 // The launch still fails (or falls back) now; a retry sees the bridge's fresh report.
 if redetect do acp_gate_redetect(service.redetector,bridge,entry.provider,report,verdict,time.now())
 return verdict,report,has_status || report==profile_json && profile_json!="",{}
}

// classify_acp_profile_availability is the ACP verdict for launching one
// profile, and the report it came from. The default profile is judged by its
// own report (classify_acp_availability). Another profile is judged by its own
// report too, as the bridge does (acp_runtime_launch checks only the selected
// profile's status, then certifies its probe receipt at the first launch,
// acp_adapter_ensure_profile): only host-wide facts come from the provider
// level, namely recipe validity, bridge support, an install in progress and a
// missing Node.js or npm. So ACP for `work` does not depend on the default
// profile being authenticated or having a CLI (G6). A profile report that is
// ready, or installed but not yet probed, is launchable; any other gets its
// own verdict. With no profile report yet (not scanned since the Hub stored
// per-profile reports), the default profile's verdict stands, as before.
classify_acp_profile_availability :: proc(provider, recipe_json, bridge_capabilities_json, adapter_json, profile_id, profile_adapter_json: string) -> (contracts.ACP_Availability, string) {
 verdict:=classify_acp_availability(provider,recipe_json,bridge_capabilities_json,adapter_json)
 if domain.profile_effective_id(provider,profile_id)==provider || profile_adapter_json=="" do return verdict,adapter_json
 #partial switch verdict.reason {
 case .No_Recipe,.Unsupported_Bridge,.Installing,.Adapter_Missing_Node,.Adapter_Missing_Npm: return verdict,adapter_json
 }
 // A profile report counts only when it was evaluated against this catalog
 // recipe (R2's binding, acp_report_binds_recipe), ready or not yet probed: a
 // stale report after a recipe bump is outdated, never launchable.
 state:=acp_adapter_state(profile_adapter_json)
 if state!="installing" && state!="missing_node" && acp_report_installed(profile_adapter_json) {
  if acp_report_binds_recipe(provider,profile_adapter_json,recipe_json) do return contracts.acp_availability_for(.Ready),profile_adapter_json
  return contracts.acp_availability_for(.Adapter_Outdated),profile_adapter_json
 }
 return classify_acp_availability(provider,recipe_json,bridge_capabilities_json,profile_adapter_json),profile_adapter_json
}

// acp_report_installed: the bridge's report says the runtime is installed for
// that profile (the precondition acp_runtime_launch checks before probing).
acp_report_installed :: proc(adapter_json: string) -> bool {
 value,err:=json.parse_string(adapter_json,allocator=context.temp_allocator)
 if err!=nil do return false
 obj,ok:=value.(json.Object)
 if !ok do return false
 installed,iok:=obj["installed"].(json.Boolean)
 return iok && bool(installed)
}

// classify_acp_availability is the Hub's single ACP verdict. It is pure: the
// provider-status view and every launch/settings gate (require_acp_ready) call
// it with the catalog recipe, the bridge's capabilities_json and the
// provider-wide adapter report ("" when the bridge has no status row).
//
// Readiness itself is the Bridge's verdict: it detects Node.js, npm, the CLI
// version (against the same compiled minimum), the package tree and the probe
// receipt live and reports state "ready" only when it can launch, after
// matching the catalog recipe against its own descriptor. The Hub adds only
// the facts it owns (a valid catalog recipe, bridge ACP support, and that the
// report was evaluated against this catalog recipe) and never re-derives it.
classify_acp_availability :: proc(provider, recipe_json, bridge_capabilities_json, adapter_json: string) -> contracts.ACP_Availability {
 if !contracts.acp_provider_recipe_valid(provider,recipe_json) do return contracts.acp_availability_for(.No_Recipe)
 if !contracts.bridge_supports_acp_runtime(bridge_capabilities_json) do return contracts.acp_availability_for(.Unsupported_Bridge)
 switch acp_adapter_state(adapter_json) {
 case "ready":
  // A ready report evaluated against another recipe needs a Re-check/install.
  if !acp_report_binds_recipe(provider,adapter_json,recipe_json) do return contracts.acp_availability_for(.Adapter_Outdated)
  return contracts.acp_availability_for(.Ready)
 case "installing": return contracts.acp_availability_for(.Installing)
 case "missing": return contracts.acp_availability_for(.Adapter_Missing)
 case "missing_node": return contracts.acp_availability_for(.Adapter_Missing_Node)
 case "missing_npm": return contracts.acp_availability_for(.Adapter_Missing_Npm)
 case "error": return contracts.acp_availability_for(.Adapter_Error)
 case "outdated": return contracts.acp_availability_for(.Adapter_Outdated)
 }
 return contracts.acp_availability_for(.Not_Checked)
}

// acp_report_binds_recipe checks a ready report's minimal structure (installed,
// checked_at) and the recipe binding it carries (adapter_package and
// adapter_version, sent since R2) against the catalog recipe. A report from a
// pre-R2 bridge has no binding, so the pre-R2 Hub rule applies to it: an
// adapter's "version" must equal the recipe's pinned adapter_version, and a
// System runtime's "version" is the detected CLI, accepted at or above the
// compiled minimum. Old bridges therefore keep working (a CLI newer than the
// minimum stays ready); this legacy branch is the only place the Hub reads a
// version. Mismatches classify as adapter_outdated.
acp_report_binds_recipe :: proc(provider, adapter_json, recipe_json: string) -> bool {
 recipe: contracts.ACP_Recipe
 if json.unmarshal_string(recipe_json,&recipe,allocator=context.temp_allocator)!=nil || recipe.adapter_version=="" do return false
 value,err:=json.parse_string(adapter_json,allocator=context.temp_allocator)
 if err!=nil do return false
 obj,ok:=value.(json.Object)
 if !ok do return false
 installed,iok:=obj["installed"].(json.Boolean)
 checked,cok:=obj["checked_at"].(json.String)
 if !iok || !bool(installed) || !cok || checked=="" do return false
 if version,bound:=obj["adapter_version"].(json.String);bound {
  pkg,_:=obj["adapter_package"].(json.String)
  return string(version)==recipe.adapter_version && string(pkg)==recipe.adapter_package
 }
 legacy,lok:=obj["version"].(json.String)
 if !lok do return false
 if d,known:=contracts.acp_provider_descriptor(provider);known && d.launch==.System do return contracts.acp_descriptor_cli_version_accepted(d,string(legacy))
 return string(legacy)==recipe.adapter_version
}

// acp_availability_error maps a verdict to the launch/settings error. Error
// codes and details are unchanged from before the classifier existed: the
// detail state is the raw adapter state.
acp_availability_error :: proc(provider: string, verdict: contracts.ACP_Availability, adapter_json: string, has_status: bool) -> domain.Domain_Error {
 switch verdict.reason {
 case .Ready: return {}
 case .No_Recipe: return domain.domain_error(.ACP_Unavailable,"provider ACP recipe is invalid")
 case .Unsupported_Bridge: return acp_unavailable_error(provider,"unsupported_bridge","bridge does not support acp_runtime_v1 and piped hosting")
 case .Installing: return domain.domain_error(.ACP_Installing,"ACP adapter installation is in progress")
 case .Not_Checked:
  // A missing status row and a present-but-unchecked report keep their
  // historical messages.
  if !has_status do return acp_unavailable_error(provider,"not_checked","ACP adapter has not been checked")
 case .Adapter_Missing,.Adapter_Outdated,.Adapter_Missing_Node,.Adapter_Missing_Npm,.Adapter_Error:
 }
 // The HTTP settings handler starts a tracked install for installable states
 // while keeping the settings unchanged until adapter readiness is verified.
 return acp_unavailable_error(provider,acp_adapter_state(adapter_json),"ACP adapter is not ready")
}

update_bridge_provider_settings :: proc(service: ^Provider_Service, bridge: domain.Bridge, provider, now: string, input: Provider_Settings_Update) -> domain.Domain_Error {
 if !input.has_enabled && !input.has_transport do return domain.domain_error(.Validation_Failed,"enabled or transport is required")
 profile:=domain.profile_effective_id(provider,input.profile_id)
 if input.has_transport && input.transport!="" && !contracts.runtime_transport_valid(input.transport) do return domain.domain_error(.Invalid_Transport,"transport must be pty, acp or null")
 entry,found,err:=iface.provider_catalog_get(service.repo,provider)
 if err.code!=.None do return err
 if !found || entry.state!="active" do return domain.domain_error(.Unprocessable_Entity,"provider is unknown or deprecated")
 defer domain.provider_catalog_entry_destroy(entry)
 // The transport is chosen per profile (G6). Enable updates keep their
 // existing profile validation. A transport-only save for the default profile
 // is allowed even if it is disabled or missing; another profile must be one
 // of this provider's profiles on the bridge, enabled or not.
 if input.has_enabled {
  if e:=validate_profile(service.repo,bridge.bridge_id,provider,profile);e.code!=.None do return e
 } else if input.has_transport && profile!=provider {
  if e:=validate_profile(service.repo,bridge.bridge_id,provider,profile);e.code!=.None && e.cause!="profile_disabled" do return e
 }
 if input.has_transport && input.transport!="" {
  if terr:=runtime_transport_validate(entry,input.transport);terr.code!=.None do return terr
  // Offline saves are allowed. Clearing/reverting never needs readiness.
  if input.transport=="acp" && bridge.status==.Online {
   if e:=require_acp_ready(service,bridge.bridge_id,entry,profile,redetect=false);e.code!=.None do return e
  }
 }
 if !input.has_transport {
  _,_,save_err:=set_bridge_provider_enabled(service,bridge.bridge_id,provider,now,input.enabled,profile)
  return save_err
 }
 tx,started,txerr:=iface.unit_of_work_begin(service.uow_factory)
 if !started do return txerr
 committed:=false
 defer if !committed do iface.unit_of_work_rollback(&tx)
 // Provider repository shares the connection held by this unit of work.
 if input.has_enabled {
  _,saved,save_err:=set_bridge_provider_enabled(service,bridge.bridge_id,provider,now,input.enabled,profile)
  if !saved do return save_err
 }
 if input.has_transport {
  if save_err:=iface.set_provider_transport(service.repo,bridge.bridge_id,provider,input.transport,now,profile);save_err.code!=.None do return save_err
 }
 committed=true // commit consumes this unit of work, including on failure
 _,cerr:=iface.unit_of_work_commit(&tx)
 return cerr
}


// Only bounded, nonsecret state is exposed in failure details, never a raw
// adapter report/error or an environment supplied by the Bridge.
acp_unavailable_error :: proc(provider,state,message:string)->domain.Domain_Error {
 data,_:=json.marshal(struct{provider,state:string}{provider,state},allocator=context.temp_allocator)
 return domain.domain_error(.ACP_Unavailable,message,string(data))
}
acp_adapter_state :: proc(raw:string)->string {
 value,err:=json.parse(raw)
 if err!=nil do return "not_checked"
 defer json.destroy_value(value)
 obj,ok:=value.(json.Object)
 if !ok do return "not_checked"
 state,valid:=obj["state"].(json.String)
 if !valid do return "not_checked"
 switch string(state) {
 case "not_checked","missing_node","missing_npm","missing","installing","ready","outdated","error":return strings.clone(string(state),context.temp_allocator)
 }
 return "not_checked"
}
