/**
 * Skill catalog wire types, mirroring src/contracts/skill_catalog.odin by hand
 * (docs/plans/skills-catalog-and-usage.md §2-§5). Change both together.
 *
 * A skill is addressed by its slug, unique per owner across every source.
 * Title, description, body and files are sealed vault envelopes on the Hub;
 * the slug is plaintext.
 */

export const BRIDGE_FEATURE_CATALOG_SKILL_V1 = 'catalog_skill_v1';
export const CATALOG_SKILL_FORMAT = 'heimdall.catalog-skill.v1';

export const SKILL_SOURCES = ['builtin', 'memory', 'user', 'imported'] as const;
export type SkillSource = (typeof SKILL_SOURCES)[number];

export const SKILL_KINDS = ['builtin', 'memory', 'catalog'] as const;
export type SkillKind = (typeof SKILL_KINDS)[number];

export const SKILL_STATUSES = ['active', 'archived'] as const;
export type SkillStatus = (typeof SKILL_STATUSES)[number];

/** Install scopes, most specific last: agent > template > project > global. */
export const SKILL_INSTALL_SCOPES = ['global', 'project', 'template', 'agent'] as const;
export type SkillInstallScope = (typeof SKILL_INSTALL_SCOPES)[number];

/** How a load was observed. `self_report` is reserved; v1 does not emit it. */
export const SKILL_USAGE_SIGNALS = ['skill_tool', 'file_read', 'command_read', 'self_report'] as const;
export type SkillUsageSignal = (typeof SKILL_USAGE_SIGNALS)[number];

export const SKILL_DELIVERY_STATUSES = ['delivered', 'skipped'] as const;
export type SkillDeliveryStatus = (typeof SKILL_DELIVERY_STATUSES)[number];

/** Why a skill was skipped; '' for delivered items. */
export const SKILL_DELIVERY_REASONS = ['', 'vault_locked', 'not_sealed', 'invalid', 'limit'] as const;
export type SkillDeliveryReason = (typeof SKILL_DELIVERY_REASONS)[number];

/** Usage capture quality per provider and transport; read from the API, never derived here. */
export const SKILL_USAGE_QUALITIES = ['not_tracked', 'best_effort', 'exact'] as const;
export type SkillUsageQuality = (typeof SKILL_USAGE_QUALITIES)[number];

export const SKILL_SLUG_MAX = 64;
export const SKILL_BODY_MAX_BYTES = 256 * 1024;
export const SKILL_FILES_MAX = 16;
export const SKILL_FILES_MAX_BYTES = 1024 * 1024;
export const SKILL_SEALED_REVISION_MAX_BYTES = 2 * 1024 * 1024;
export const SKILL_CATALOG_PER_OWNER_MAX = 500;
export const SKILL_DELIVERED_PER_AGENT_MAX = 100;

/** One extra file of a revision; `path` is relative to the skill directory. */
export interface SkillFile {
  path: string;
  content: string;
}

export interface SkillInstall {
  install_id: string;
  skill_id: string;
  slug: string;
  scope_kind: SkillInstallScope;
  /** '' for global. */
  scope_id: string;
  enabled: boolean;
  /** 0 follows current_revision. */
  pinned_revision: number;
  created_at: string;
  updated_at: string;
}

/** PUT /api/v1/skill-installs body (upsert by skill and scope). */
export interface SkillInstallWrite {
  slug: string;
  scope_kind: SkillInstallScope;
  scope_id: string;
  enabled: boolean;
  pinned_revision: number;
}

/**
 * One entry of GET /api/v1/skill-effective. Built-ins are always delivered and
 * carry a zero install. A catalog entry carries the most specific install that
 * decided it; `delivered` is false when that install is disabled (exclusion).
 */
export interface SkillEffectiveEntry {
  slug: string;
  skill_id: string;
  source: SkillSource;
  revision: number;
  blob_hash: string;
  delivered: boolean;
  install: SkillInstall;
}

/**
 * GET /api/v1/skill-effective?agent_id=&project_id= response. Memory skills are
 * not listed: their targeting also depends on the launching bridge.
 */
export interface SkillEffective {
  agent_id: string;
  template_id: string;
  project_id: string;
  skills: SkillEffectiveEntry[];
}

/** One row of GET /api/v1/skills. `skill_id` is '' for builtin and memory rows. */
export interface SkillSummary {
  slug: string;
  skill_id: string;
  source: SkillSource;
  source_ref: string;
  status: SkillStatus;
  /** Sealed. */
  title: string;
  /** Sealed. */
  description: string;
  revision: number;
  installs_total: number;
  installs_enabled: number;
  loads_30d: number;
  last_used_at: string;
}

/** GET /api/v1/skills/<slug>; `content` keeps the built-in viewer's shape. */
export interface SkillDetail {
  slug: string;
  content: string;
  skill_id: string;
  source: SkillSource;
  source_ref: string;
  status: SkillStatus;
  /** Sealed. */
  title: string;
  /** Sealed. */
  description: string;
  /** Sealed SKILL.md body without frontmatter. */
  body: string;
  /** Sealed JSON SkillFile[]. */
  files: string;
  revision: number;
  current_revision: number;
  blob_hash: string;
  installs: SkillInstall[];
  created_at: string;
  updated_at: string;
  /** Per-bridge delivery state from skill_deliveries, by bridge_id. */
  deliveries: SkillBridgeDelivery[];
}

/**
 * One bridge's delivery state for a skill: instances holding it or skipping it,
 * the newest delivered revision and report time, and the newest skip reason. For a
 * catalog skill, owner bridges without `catalog_skill_v1` are listed with
 * `needs_update` (they receive no catalog skills).
 */
export interface SkillBridgeDelivery {
  bridge_id: string;
  /** '' when the bridge is unknown. */
  bridge_label: string;
  delivered: number;
  skipped: number;
  revision: number;
  last_reported_at: string;
  reason: SkillDeliveryReason;
  needs_update: boolean;
}

/**
 * POST /api/v1/skills/<mem-slug>/convert body. `installs` is the explicit list;
 * `keep_targeting` is accepted only when the memory's targeting maps to installs
 * exactly (otherwise 409 `targeting_not_convertible`).
 */
export interface SkillConvertWrite {
  slug: string;
  keep_targeting: boolean;
  installs: SkillInstallWrite[];
}

/** GET /api/v1/skill-usage `group_by` values. */
export const SKILL_USAGE_GROUPS = ['day', 'skill', 'agent', 'provider', 'chain'] as const;
export type SkillUsageGroup = (typeof SKILL_USAGE_GROUPS)[number];

/**
 * One group of GET /api/v1/skill-usage. `key` is the day, agent_id, provider,
 * chain_id, or (group_by=skill) the slug. `delivered` is 0 when read from raw events.
 */
export interface SkillUsageRow {
  key: string;
  skill_kind: SkillKind | '';
  skill_ref: string;
  loads: number;
  delivered: number;
}

export interface SkillUsageQualityRow {
  provider: string;
  transport: string;
  quality: SkillUsageQuality;
}

/** GET /api/v1/skill-usage response. Quality labels come from here (REQ-SKILL-7). */
export interface SkillUsageReport {
  group_by: SkillUsageGroup;
  from: string;
  to: string;
  source: 'daily' | 'events';
  rows: SkillUsageRow[];
  quality: SkillUsageQualityRow[];
}

/** One row of GET /api/v1/skill-usage/events (newest first, keyset on seq). */
export interface SkillUsageEventView {
  seq: number;
  slug: string;
  skill_kind: SkillKind;
  skill_ref: string;
  skill_revision: number;
  agent_id: string;
  instance_id: string;
  chain_id: string;
  task_id: string;
  project_id: string;
  bridge_id: string;
  provider: string;
  signal: SkillUsageSignal;
  occurred_at: string;
}

/** One row of GET /api/v1/skills/<slug>/revisions (newest first, metadata only). */
export interface SkillRevisionSummary {
  revision: number;
  blob_hash: string;
  created_at: string;
}

/**
 * POST /api/v1/skills and PATCH /api/v1/skills/<slug> body. Text fields other
 * than slug and source are whole vault envelopes. PATCH requires
 * `expected_revision`, refuses `slug`/`source`, and keeps absent text fields;
 * `install` is accepted on create only.
 */
export interface SkillWrite {
  slug: string;
  source: SkillSource;
  title: string;
  description: string;
  body: string;
  files: string;
  expected_revision?: number;
  install?: SkillInstallWrite;
}

function oneOf<T extends string>(values: readonly T[]) {
  return (value: unknown): value is T => typeof value === 'string' && (values as readonly string[]).includes(value);
}

export const isSkillSource = oneOf(SKILL_SOURCES);
export const isSkillKind = oneOf(SKILL_KINDS);
export const isSkillStatus = oneOf(SKILL_STATUSES);
export const isSkillInstallScope = oneOf(SKILL_INSTALL_SCOPES);
export const isSkillUsageQuality = oneOf(SKILL_USAGE_QUALITIES);

/** The catalog slug rule [a-z0-9-]{1,64}; reserved names are checked by the Hub. */
export function isSkillSlug(value: unknown): value is string {
  return typeof value === 'string' && /^[a-z0-9-]{1,64}$/.test(value);
}
