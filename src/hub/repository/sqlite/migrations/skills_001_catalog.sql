-- skills_001_catalog: first-class skill catalog, immutable revisions and
-- scoped installs (docs/plans/skills-catalog-and-usage.md §2.3).
-- The slug is plaintext (directory name and search key); title, description,
-- body and files are sealed vault envelopes. A revision is immutable, so the
-- delivered blob is a pure function of (skill_id, revision).
BEGIN;
CREATE TABLE IF NOT EXISTS skills (
  skill_id TEXT PRIMARY KEY, -- skl_<time id>
  owner_user_id TEXT NOT NULL,
  slug TEXT NOT NULL, -- plaintext, [a-z0-9-]{1,64}
  source TEXT NOT NULL CHECK (source IN ('user','imported','memory')),
  source_ref TEXT NOT NULL DEFAULT '', -- memory_id for converted skills
  title TEXT NOT NULL DEFAULT '', -- sealed; copy of the current revision
  description TEXT NOT NULL DEFAULT '', -- sealed; copy of the current revision
  current_revision INTEGER NOT NULL DEFAULT 1,
  status TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active','archived')),
  created_by_instance_id TEXT NOT NULL DEFAULT '',
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  UNIQUE (owner_user_id, slug)
);
CREATE TABLE IF NOT EXISTS skill_revisions (
  skill_id TEXT NOT NULL REFERENCES skills(skill_id) ON DELETE CASCADE,
  revision INTEGER NOT NULL,
  title TEXT NOT NULL DEFAULT '', -- sealed
  description TEXT NOT NULL DEFAULT '', -- sealed
  body TEXT NOT NULL, -- sealed SKILL.md body, no frontmatter
  files TEXT NOT NULL DEFAULT '', -- sealed JSON [{path, content}]
  blob_hash TEXT NOT NULL, -- "sha256:<hex>" of the rendered Catalog_Skill_Blob
  created_at TEXT NOT NULL,
  PRIMARY KEY (skill_id, revision)
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS idx_skill_revisions_blob ON skill_revisions(blob_hash);
CREATE TABLE IF NOT EXISTS skill_installs (
  install_id TEXT PRIMARY KEY, -- ski_<time id>
  owner_user_id TEXT NOT NULL,
  skill_id TEXT NOT NULL REFERENCES skills(skill_id) ON DELETE CASCADE,
  scope_kind TEXT NOT NULL CHECK (scope_kind IN ('global','project','template','agent')),
  scope_id TEXT NOT NULL DEFAULT '', -- '' for global
  enabled INTEGER NOT NULL DEFAULT 1,
  pinned_revision INTEGER NOT NULL DEFAULT 0, -- 0 = follow current_revision
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  UNIQUE (owner_user_id, skill_id, scope_kind, scope_id)
);
CREATE INDEX IF NOT EXISTS idx_skill_installs_owner_scope ON skill_installs(owner_user_id, scope_kind, scope_id);
COMMIT;
