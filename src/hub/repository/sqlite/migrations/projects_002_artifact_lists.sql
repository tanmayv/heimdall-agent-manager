-- A project's chains panel: its newest artifacts, and how many each chain has.
-- deleted_at is stored after the content, so without these indexes every row
-- checked also walks its content pages. The WHERE text must match the queries'.
CREATE INDEX idx_artifacts_live_project_updated ON artifacts(owner_user_id, project_id, updated_at DESC, artifact_id DESC)
  WHERE (deleted_at IS NULL OR deleted_at = '');
CREATE INDEX idx_artifacts_live_chain ON artifacts(owner_user_id, chain_id, deleted_at)
  WHERE (deleted_at IS NULL OR deleted_at = '');
