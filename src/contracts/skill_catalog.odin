package contracts

// Skill catalog wire types (docs/plans/skills-catalog-and-usage.md §2-§5).
// Mirrored by hand in src/ui/api/skillCatalog.ts; change both together.
//
// A skill is addressed by its slug, unique per owner across every source.
// Usage rows and delivery reports identify it by (skill_kind, skill_ref):
// builtin+slug, memory+memory_id, catalog+skill_id. Title, description, body
// and files are sealed vault envelopes on the Hub; the slug is plaintext.

// Bridges advertising this feature receive catalog entries in the bootstrap
// manifest; their blobs are Catalog_Skill_Blob.
BRIDGE_FEATURE_CATALOG_SKILL_V1 :: "catalog_skill_v1"

CATALOG_SKILL_FORMAT :: "heimdall.catalog-skill.v1"

// Where a skill in the merged list comes from. Builtin and Memory skills are
// read-only here; User and Imported rows live in the catalog tables, as does
// a memory skill converted into the catalog (skills.source = 'memory').
Skill_Source :: enum u8 { Builtin, Memory, User, Imported }

SKILL_SOURCE_WIRE := [Skill_Source]string {
	.Builtin  = "builtin",
	.Memory   = "memory",
	.User     = "user",
	.Imported = "imported",
}

// The identity namespace of a usage event or delivery item.
Skill_Kind :: enum u8 { Builtin, Memory, Catalog }

SKILL_KIND_WIRE := [Skill_Kind]string {
	.Builtin = "builtin",
	.Memory  = "memory",
	.Catalog = "catalog",
}

Skill_Status :: enum u8 { Active, Archived }

SKILL_STATUS_WIRE := [Skill_Status]string {
	.Active   = "active",
	.Archived = "archived",
}

// Install scopes, most specific last: agent > template > project > global.
Skill_Install_Scope :: enum u8 { Global, Project, Template, Agent }

SKILL_INSTALL_SCOPE_WIRE := [Skill_Install_Scope]string {
	.Global   = "global",
	.Project  = "project",
	.Template = "template",
	.Agent    = "agent",
}

// How a load was observed (§5.2). Self_Report is reserved; v1 does not emit it.
Skill_Usage_Signal :: enum u8 { Skill_Tool, File_Read, Command_Read, Self_Report }

SKILL_USAGE_SIGNAL_WIRE := [Skill_Usage_Signal]string {
	.Skill_Tool   = "skill_tool",
	.File_Read    = "file_read",
	.Command_Read = "command_read",
	.Self_Report  = "self_report",
}

Skill_Delivery_Status :: enum u8 { Delivered, Skipped }

SKILL_DELIVERY_STATUS_WIRE := [Skill_Delivery_Status]string {
	.Delivered = "delivered",
	.Skipped   = "skipped",
}

// Why a skill was skipped; None ("") for delivered items.
Skill_Delivery_Reason :: enum u8 { None, Vault_Locked, Not_Sealed, Invalid, Limit }

SKILL_DELIVERY_REASON_WIRE := [Skill_Delivery_Reason]string {
	.None         = "",
	.Vault_Locked = "vault_locked",
	.Not_Sealed   = "not_sealed",
	.Invalid      = "invalid",
	.Limit        = "limit",
}

// Limits (§2.5, §3.3).
SKILL_SLUG_MAX :: 64
SKILL_BODY_MAX_BYTES :: 256 * 1024
SKILL_FILES_MAX :: 16
SKILL_FILES_MAX_BYTES :: 1024 * 1024
SKILL_SEALED_REVISION_MAX_BYTES :: 2 * 1024 * 1024
SKILL_CATALOG_PER_OWNER_MAX :: 500
SKILL_DELIVERED_PER_AGENT_MAX :: 100

SKILL_USAGE_PATH :: "/api/v1/bridge/skill-usage"
SKILL_USAGE_BATCH_MAX :: 256
SKILL_DELIVERY_REPORTS_MAX :: 16
SKILL_DELIVERY_ITEMS_MAX :: 128

// Live sync (§4.2): the Hub tells a bridge which of its running instances may
// have a changed skill set. The frame carries instance ids only; the bridge
// refetches each instance's manifest and applies a skills-only diff. Sent only
// to bridges advertising BRIDGE_FEATURE_CATALOG_SKILL_V1, at most
// SKILLS_SYNC_FRAME_IDS_MAX ids per frame.
SKILLS_SYNC_FRAME :: "skills_sync"
SKILLS_SYNC_FRAME_VERSION :: 1
SKILLS_SYNC_FRAME_IDS_MAX :: 256

Skills_Sync_Frame :: struct {
	type:               string   `json:"type"`, // SKILLS_SYNC_FRAME
	protocol_version:   int      `json:"protocol_version"`,
	agent_instance_ids: []string `json:"agent_instance_ids"`,
}

// One extra file of a revision. Path is relative to the skill directory.
Skill_File :: struct {
	path:    string `json:"path"`,
	content: string `json:"content"`,
}

// One install row: a skill made available at one scope.
Skill_Install :: struct {
	install_id:      string `json:"install_id"`,
	skill_id:        string `json:"skill_id"`,
	slug:            string `json:"slug"`,
	scope_kind:      string `json:"scope_kind"`,
	scope_id:        string `json:"scope_id"`, // "" for global
	enabled:         bool   `json:"enabled"`,
	pinned_revision: i64    `json:"pinned_revision"`, // 0 follows current_revision
	created_at:      string `json:"created_at"`,
	updated_at:      string `json:"updated_at"`,
}

// PUT /api/v1/skill-installs body (upsert by skill and scope).
Skill_Install_Write :: struct {
	slug:            string `json:"slug"`,
	scope_kind:      string `json:"scope_kind"`,
	scope_id:        string `json:"scope_id"`,
	enabled:         bool   `json:"enabled"`,
	pinned_revision: i64    `json:"pinned_revision"`,
}

// One entry of GET /api/v1/skill-effective (§2.4). Built-ins are always
// delivered and carry no install. A catalog entry carries the most specific
// install that decided it; delivered is false when that install is disabled
// (an exclusion), and revision/blob_hash name the revision that would be
// delivered (the pin, or the current revision when the pin is 0).
Skill_Effective_Entry :: struct {
	slug:      string        `json:"slug"`,
	skill_id:  string        `json:"skill_id"`,
	source:    string        `json:"source"`,
	revision:  i64           `json:"revision"`,
	blob_hash: string        `json:"blob_hash"`,
	delivered: bool          `json:"delivered"`,
	install:   Skill_Install `json:"install"`, // zero for built-ins
}

// GET /api/v1/skill-effective?agent_id=&project_id= response. template_id is
// the agent's role template. Memory skills are not listed: their targeting
// also depends on the launching bridge, which this query does not name.
Skill_Effective :: struct {
	agent_id:    string                  `json:"agent_id"`,
	template_id: string                  `json:"template_id"`,
	project_id:  string                  `json:"project_id"`,
	skills:      []Skill_Effective_Entry `json:"skills"`,
}

// One row of GET /api/v1/skills. skill_id is "" for builtin and memory rows;
// source_ref carries the memory_id of memory skills and converted skills.
Skill_Summary :: struct {
	slug:             string `json:"slug"`,
	skill_id:         string `json:"skill_id"`,
	source:           string `json:"source"`,
	source_ref:       string `json:"source_ref"`,
	status:           string `json:"status"`,
	title:            string `json:"title"`,       // sealed
	description:      string `json:"description"`, // sealed
	revision:         i64    `json:"revision"`,
	installs_total:   int    `json:"installs_total"`,
	installs_enabled: int    `json:"installs_enabled"`,
	loads_30d:        i64    `json:"loads_30d"`,
	last_used_at:     string `json:"last_used_at"`,
}

// GET /api/v1/skills/<slug>. content keeps the built-in viewer's existing
// {slug, content} shape; catalog rows carry the sealed revision fields.
Skill_Detail :: struct {
	slug:             string          `json:"slug"`,
	content:          string          `json:"content"`,
	skill_id:         string          `json:"skill_id"`,
	source:           string          `json:"source"`,
	source_ref:       string          `json:"source_ref"`,
	status:           string          `json:"status"`,
	title:            string          `json:"title"`,       // sealed
	description:      string          `json:"description"`, // sealed
	body:             string          `json:"body"`,        // sealed
	files:            string          `json:"files"`,       // sealed JSON []Skill_File
	revision:         i64             `json:"revision"`,
	current_revision: i64             `json:"current_revision"`,
	blob_hash:        string          `json:"blob_hash"`,
	installs:         []Skill_Install `json:"installs"`,
	created_at:       string          `json:"created_at"`,
	updated_at:       string          `json:"updated_at"`,
	// Per-bridge delivery state from skill_deliveries (§4.3), by bridge_id.
	deliveries:       []Skill_Bridge_Delivery `json:"deliveries"`,
}

// Skill_Bridge_Delivery summarises one bridge's skill_deliveries rows for a
// skill (§4.3): how many of its instances hold the skill or skipped it, the
// newest delivered revision and report time, and the reason of the newest
// skipped row ("" when none was skipped). For a catalog skill, every owner
// bridge that does not advertise BRIDGE_FEATURE_CATALOG_SKILL_V1 is listed with
// needs_update = true (it receives no catalog skills, §4.3), even with no rows.
Skill_Bridge_Delivery :: struct {
	bridge_id:        string `json:"bridge_id"`,
	bridge_label:     string `json:"bridge_label"`, // "" when the bridge is unknown
	delivered:        int    `json:"delivered"`,
	skipped:          int    `json:"skipped"`,
	revision:         i64    `json:"revision"`,
	last_reported_at: string `json:"last_reported_at"`,
	reason:           string `json:"reason"`,
	needs_update:     bool   `json:"needs_update"`,
}

// POST /api/v1/skills/<mem-slug>/convert body (§2.6, ticket T9). installs is
// the explicit install list (slug may be omitted). keep_targeting asks the Hub
// to use the memory's own targeting; it is accepted only when that targeting
// maps to installs exactly, otherwise 409 targeting_not_convertible. With
// keep_targeting, a non-empty installs list must name the same scopes.
Skill_Convert_Write :: struct {
	slug:           string                `json:"slug"`,
	keep_targeting: bool                  `json:"keep_targeting"`,
	installs:       []Skill_Install_Write `json:"installs"`,
}

// GET /api/v1/skill-usage group_by values (§3.2). Day, skill, agent and
// provider read the daily rollup unless the window starts at a time of day
// inside the raw-event retention; chain always reads raw events.
Skill_Usage_Group :: enum u8 { Day, Skill, Agent, Provider, Chain }

SKILL_USAGE_GROUP_WIRE := [Skill_Usage_Group]string {
	.Day      = "day",
	.Skill    = "skill",
	.Agent    = "agent",
	.Provider = "provider",
	.Chain    = "chain",
}

skill_usage_group_parse :: proc(value: string) -> (Skill_Usage_Group, bool) {
	for name, v in SKILL_USAGE_GROUP_WIRE do if name == value do return v, true
	return {}, false
}

// One group of GET /api/v1/skill-usage. key is the group value (a UTC day, an
// agent_id, a provider or a chain_id); for group_by=skill it is the slug and
// skill_kind/skill_ref carry the identity. delivered is 0 when read from raw
// events (deliveries are counted in the rollup only).
Skill_Usage_Row :: struct {
	key:        string `json:"key"`,
	skill_kind: string `json:"skill_kind"`,
	skill_ref:  string `json:"skill_ref"`,
	loads:      i64    `json:"loads"`,
	delivered:  i64    `json:"delivered"`,
}

// One row of the compiled coverage table, as sent to clients (REQ-SKILL-7).
Skill_Usage_Quality_Wire :: struct {
	provider:  string `json:"provider"`,
	transport: string `json:"transport"`,
	quality:   string `json:"quality"`,
}

// GET /api/v1/skill-usage response. source is "daily" or "events". quality
// lists the compiled table (skill_usage_quality) plus a not_tracked row for
// any provider seen in the data that the table does not name.
Skill_Usage_Report :: struct {
	group_by: string                     `json:"group_by"`,
	from:     string                     `json:"from"`,
	to:       string                     `json:"to"`,
	source:   string                     `json:"source"`,
	rows:     []Skill_Usage_Row          `json:"rows"`,
	quality:  []Skill_Usage_Quality_Wire `json:"quality"`,
}

// One row of GET /api/v1/skill-usage/events (newest first, keyset on seq).
Skill_Usage_Event_View :: struct {
	seq:            i64    `json:"seq"`,
	slug:           string `json:"slug"`,
	skill_kind:     string `json:"skill_kind"`,
	skill_ref:      string `json:"skill_ref"`,
	skill_revision: i64    `json:"skill_revision"`,
	agent_id:       string `json:"agent_id"`,
	instance_id:    string `json:"instance_id"`,
	chain_id:       string `json:"chain_id"`,
	task_id:        string `json:"task_id"`,
	project_id:     string `json:"project_id"`,
	bridge_id:      string `json:"bridge_id"`,
	provider:       string `json:"provider"`,
	signal:         string `json:"signal"`,
	occurred_at:    string `json:"occurred_at"`,
}

// skill_usage_quality_rows renders the compiled table for clients
// (temp-allocated).
skill_usage_quality_rows :: proc() -> []Skill_Usage_Quality_Wire {
	out := make([]Skill_Usage_Quality_Wire, len(skill_usage_quality_table), context.temp_allocator)
	for e, i in skill_usage_quality_table {
		out[i] = Skill_Usage_Quality_Wire{provider = e.provider, transport = e.transport, quality = SKILL_USAGE_QUALITY_WIRE[e.quality]}
	}
	return out
}

// One row of GET /api/v1/skills/<slug>/revisions (newest first). The sealed
// text of a revision is read with GET /api/v1/skills/<slug>?revision=N.
Skill_Revision_Summary :: struct {
	revision:   i64    `json:"revision"`,
	blob_hash:  string `json:"blob_hash"`,
	created_at: string `json:"created_at"`,
}

// POST /api/v1/skills (create) and PATCH /api/v1/skills/<slug> (edit) body.
// Every text field except slug and source is a whole vault envelope (unless the
// owner has no vault). PATCH refuses slug and source (400), requires
// expected_revision (parse with parse_integers = true), and any change creates
// a new revision. The optional install on create is detected by key presence:
// core:encoding/json cannot bind a nullable pointer field.
Skill_Write :: struct {
	slug:              string              `json:"slug"`,
	source:            string              `json:"source"`,
	title:             string              `json:"title"`,
	description:       string              `json:"description"`,
	body:              string              `json:"body"`,
	files:             string              `json:"files"`,
	expected_revision: i64                 `json:"expected_revision"`,
	install:           Skill_Install_Write `json:"install"`,
}

// The content-addressed manifest payload for a catalog skill revision. The Hub
// renders it from a skill_revisions row; blob_hash is "sha256:<hex>" of its
// serialization. Sealed fields stay sealed until the bridge decrypts them and
// generates SKILL.md frontmatter from name and description.
Catalog_Skill_Blob :: struct {
	format:      string `json:"format"`, // CATALOG_SKILL_FORMAT
	skill_id:    string `json:"skill_id"`,
	revision:    i64    `json:"revision"`,
	name:        string `json:"name"`,        // slug
	title:       string `json:"title"`,       // sealed
	description: string `json:"description"`, // sealed
	body:        string `json:"body"`,        // sealed
	files:       string `json:"files"`,       // sealed JSON []Skill_File
}

// One observed skill load. The Hub derives owner, bridge, agent, chain, task
// and project from the bridge token and its own instance records; it never
// trusts bridge-sent values for them. event_id is the bridge-computed
// idempotency key (§5.4).
Skill_Usage_Event :: struct {
	event_id:       string `json:"event_id"`,
	instance_id:    string `json:"instance_id"`,
	skill_kind:     string `json:"skill_kind"`,
	skill_ref:      string `json:"skill_ref"`,
	skill_revision: i64    `json:"skill_revision"`, // 0 for builtin and memory
	provider:       string `json:"provider"`,
	signal:         string `json:"signal"`,
	occurred_at:    string `json:"occurred_at"`,
}

Skill_Delivery_Item :: struct {
	skill_kind: string `json:"skill_kind"`,
	skill_ref:  string `json:"skill_ref"`,
	revision:   i64    `json:"revision"`,
	status:     string `json:"status"`,
	reason:     string `json:"reason"`,
}

// An instance's full delivered skill table, including skipped skills. The Hub
// replaces that instance's skill_deliveries rows with it.
Skill_Delivery_Report :: struct {
	instance_id: string                `json:"instance_id"`,
	run_count:   i64                   `json:"run_count"`,
	items:       []Skill_Delivery_Item `json:"items"`,
}

// POST SKILL_USAGE_PATH body: at most SKILL_USAGE_BATCH_MAX events and
// SKILL_DELIVERY_REPORTS_MAX reports of at most SKILL_DELIVERY_ITEMS_MAX items.
Skill_Usage_Batch :: struct {
	events:     []Skill_Usage_Event     `json:"events"`,
	deliveries: []Skill_Delivery_Report `json:"deliveries"`,
}

// How completely usage is captured for a provider and runtime transport (§5.3).
Skill_Usage_Quality :: enum u8 { Not_Tracked, Best_Effort, Exact }

SKILL_USAGE_QUALITY_WIRE := [Skill_Usage_Quality]string {
	.Not_Tracked = "not_tracked",
	.Best_Effort = "best_effort",
	.Exact       = "exact",
}

Skill_Usage_Quality_Entry :: struct {
	provider, transport: string,
	quality:             Skill_Usage_Quality,
}

// The compiled coverage table, set from evidence (§5.3). Rows without a
// recorded session are Best_Effort when a detection rule can fire; Exact needs
// a recorded session (ticket T6 records them and edits this table). Any
// provider/transport pair not listed is Not_Tracked (e.g. pi, and providers on
// PTY without an extension).
//
// T6 spike (2026-12-21, isolated pair, Claude Code 2.1.332, claude-agent-acp
// 0.108.0):
//   claude/pty  Exact: R1 (Skill tool), R2 (Read) and R3 (Bash) each recorded
//               one event in a real session.
//   codex/*     unverified: no codex binary on the test bridge.
//   others      no session yet; Best_Effort where a rule can fire.
// T6b session (2026-12-21, same versions, heimdall plugin hooks disabled):
//   claude/acp  Exact: the ACP runtime matches the streamed tool input
//               (acp_events_tool); R1, R2 and R3 each recorded one event with
//               no plugin hook running. (T6 had Best_Effort: hooks only.)
skill_usage_quality_table := [?]Skill_Usage_Quality_Entry {
	{"claude", "pty", .Exact},
	{"claude", "acp", .Exact},
	{"codex", "pty", .Best_Effort},
	{"codex", "acp", .Best_Effort},
	{"antigravity", "pty", .Best_Effort},
	{"antigravity", "acp", .Best_Effort},
	{"copilot", "acp", .Best_Effort},
	{"kiro", "acp", .Best_Effort},
	{"opencode", "acp", .Best_Effort},
}

skill_usage_quality :: proc(provider, transport: string) -> Skill_Usage_Quality {
	t := runtime_transport_or_pty(transport)
	for e in skill_usage_quality_table do if e.provider == provider && e.transport == t do return e.quality
	return .Not_Tracked
}

// The skill_*_parse procs return the member whose wire name equals value, and
// false for anything else (including "" except for the None reason).
skill_source_parse :: proc(value: string) -> (Skill_Source, bool) {
	for name, v in SKILL_SOURCE_WIRE do if name == value do return v, true
	return {}, false
}

skill_status_parse :: proc(value: string) -> (Skill_Status, bool) {
	for name, v in SKILL_STATUS_WIRE do if name == value do return v, true
	return {}, false
}

skill_kind_parse :: proc(value: string) -> (Skill_Kind, bool) {
	for name, v in SKILL_KIND_WIRE do if name == value do return v, true
	return {}, false
}

skill_install_scope_parse :: proc(value: string) -> (Skill_Install_Scope, bool) {
	for name, v in SKILL_INSTALL_SCOPE_WIRE do if name == value do return v, true
	return {}, false
}

skill_usage_signal_parse :: proc(value: string) -> (Skill_Usage_Signal, bool) {
	for name, v in SKILL_USAGE_SIGNAL_WIRE do if name == value do return v, true
	return {}, false
}

skill_delivery_status_parse :: proc(value: string) -> (Skill_Delivery_Status, bool) {
	for name, v in SKILL_DELIVERY_STATUS_WIRE do if name == value do return v, true
	return {}, false
}

skill_delivery_reason_parse :: proc(value: string) -> (Skill_Delivery_Reason, bool) {
	for name, v in SKILL_DELIVERY_REASON_WIRE do if name == value do return v, true
	return {}, false
}

// skill_slug_valid is the catalog slug rule [a-z0-9-]{1,64} (§2.2). It does not
// check reserved names (built-in slugs, the mem- prefix); the service does.
skill_slug_valid :: proc(slug: string) -> bool {
	if len(slug) == 0 || len(slug) > SKILL_SLUG_MAX do return false
	for c in transmute([]byte)slug {
		if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') do return false
	}
	return true
}
