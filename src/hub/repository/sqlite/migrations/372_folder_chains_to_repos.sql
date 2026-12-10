-- Phase 4 of delivery tracking: chains that work in a folder (a chain
-- directory) move to repo records, so every task with Git work is tracked
-- by task_delivery and placed, merged and pushed by the repo path.
--
--   folder with an origin    -> the repo with that remote (made if needed)
--   folder without an origin -> a local-only repo whose clone_url is the
--                               folder; the machine uses the folder itself
--   folder's destination     -> the task's dest_ref
--   folder on a machine      -> machine_repos (linked), so merges find it
--   old delivery rows        -> task_delivery (worst row per task; unknown
--                               rows are skipped and a refresh fills them)
-- Only Git folders move; a task that already has a repo keeps it.
--
-- Owner legacy chains that are frozen or imported (owner_legacy_frozen_chains,
-- the TEMP view run_migrations provides; empty without the fences) are left
-- alone: their rows are read-only (the owner_legacy_guard_* triggers abort any
-- write) and this hub never runs their work again.

CREATE TEMP TABLE m372_dirs AS
SELECT d.directory_id, d.chain_id, d.owner_user_id AS owner, d.bridge_id,
  rtrim(trim(d.path), '/') AS path,
  coalesce((SELECT r.repo_key FROM vcs_clones c JOIN vcs_repos r ON r.repo_id = c.repo_id
            WHERE c.bridge_id = d.bridge_id AND rtrim(c.path, '/') = rtrim(trim(d.path), '/')
              AND r.owner_user_id = d.owner_user_id AND r.provider = 'git' AND r.repo_key LIKE '%://%'
            LIMIT 1), '') AS url,
  CASE WHEN d.destination_ref LIKE 'refs/heads/%' THEN substr(d.destination_ref, 12)
       WHEN d.destination_ref LIKE 'refs/remotes/origin/%' THEN substr(d.destination_ref, 21)
       WHEN d.destination_ref LIKE 'origin/%' THEN substr(d.destination_ref, 8)
       ELSE trim(d.destination_ref) END AS dest,
  '' AS repo_id
FROM task_chain_directories d
WHERE d.vcs_kind = 'git' AND rtrim(trim(d.path), '/') <> ''
  AND d.chain_id NOT IN (SELECT chain_id FROM owner_legacy_frozen_chains);

-- Repos with a remote: one per owner and remote, reused when it exists.
-- The clone URL of an ssh remote gets the usual git@ user back.
INSERT INTO repos(repo_id, owner_user_id, name, vcs, remote_url_norm, default_branch, created_at, updated_at, clone_url)
SELECT 'repo_' || lower(hex(randomblob(8))), u.owner,
  substr(substr(u.url, instr(u.url, '://') + 3), instr(substr(u.url, instr(u.url, '://') + 3), '/') + 1),
  'git', u.url, '', CAST(unixepoch('subsec') * 1000 AS INTEGER), CAST(unixepoch('subsec') * 1000 AS INTEGER),
  CASE WHEN u.url LIKE 'ssh://%' THEN
    'git@' || substr(substr(u.url, 7), 1, instr(substr(u.url, 7), '/') - 1) || ':' ||
    substr(substr(u.url, 7), instr(substr(u.url, 7), '/') + 1) || '.git'
  ELSE u.url END
FROM (SELECT DISTINCT owner, url FROM m372_dirs WHERE url <> '') u
WHERE NOT EXISTS (SELECT 1 FROM repos x WHERE x.owner_user_id = u.owner AND x.remote_url_norm = u.url);

UPDATE m372_dirs SET repo_id = (SELECT x.repo_id FROM repos x WHERE x.owner_user_id = m372_dirs.owner AND x.remote_url_norm = m372_dirs.url)
WHERE url <> '';

-- Local-only repos: one per owner and folder, named by the folder.
INSERT INTO repos(repo_id, owner_user_id, name, vcs, remote_url_norm, default_branch, created_at, updated_at, clone_url)
SELECT 'repo_' || lower(hex(randomblob(8))), p.owner,
  CASE WHEN replace(p.path, rtrim(p.path, replace(p.path, '/', '')), '') <> ''
       THEN replace(p.path, rtrim(p.path, replace(p.path, '/', '')), '') ELSE p.path END,
  'git', '', '', CAST(unixepoch('subsec') * 1000 AS INTEGER), CAST(unixepoch('subsec') * 1000 AS INTEGER), p.path
FROM (SELECT DISTINCT owner, path FROM m372_dirs WHERE url = '') p
WHERE NOT EXISTS (SELECT 1 FROM repos x WHERE x.owner_user_id = p.owner AND x.remote_url_norm = '' AND x.clone_url = p.path);

UPDATE m372_dirs SET repo_id = (SELECT x.repo_id FROM repos x
  WHERE x.owner_user_id = m372_dirs.owner AND x.remote_url_norm = '' AND x.clone_url = m372_dirs.path
  ORDER BY x.created_at, x.repo_id LIMIT 1)
WHERE url = '';

-- The folder is this machine's clone of the repo.
INSERT OR IGNORE INTO machine_repos(owner_user_id, bridge_id, repo_id, path, kind, seen_at)
SELECT owner, bridge_id, repo_id, path, 'linked', CAST(unixepoch('subsec') * 1000 AS INTEGER)
FROM m372_dirs WHERE bridge_id <> '' AND repo_id <> '';

-- The chain's project gets the repo.
INSERT OR IGNORE INTO project_repos(owner_user_id, project_id, repo_id, created_at)
SELECT m.owner, ch.work_project_id, m.repo_id, CAST(unixepoch('subsec') * 1000 AS INTEGER)
FROM m372_dirs m JOIN task_chains ch ON ch.chain_id = m.chain_id AND ch.owner_user_id = m.owner
WHERE coalesce(ch.work_project_id, '') <> '' AND m.repo_id <> ''
  AND EXISTS (SELECT 1 FROM projects p WHERE p.project_id = ch.work_project_id AND p.owner_user_id = m.owner);

-- Every task of a folder chain without a repo takes the chain's (first) folder.
UPDATE tasks SET
  dest_ref = coalesce((SELECT m.dest FROM m372_dirs m WHERE m.chain_id = tasks.chain_id AND m.owner = tasks.owner_user_id AND m.repo_id <> ''
                       ORDER BY m.directory_id LIMIT 1), ''),
  repo_id = (SELECT m.repo_id FROM m372_dirs m WHERE m.chain_id = tasks.chain_id AND m.owner = tasks.owner_user_id AND m.repo_id <> ''
             ORDER BY m.directory_id LIMIT 1)
WHERE repo_id = '' AND chain_id NOT IN (SELECT chain_id FROM owner_legacy_frozen_chains)
  AND EXISTS (SELECT 1 FROM m372_dirs m WHERE m.chain_id = tasks.chain_id AND m.owner = tasks.owner_user_id AND m.repo_id <> '');

-- Old delivery rows become task_delivery rows: the worst known row per task.
INSERT OR IGNORE INTO task_delivery(task_id, owner_user_id, chain_id, project_id, repo_id, dest_ref, bridge_id, attempt,
  worktree, worktree_path, branch, state, base_sha, head_sha, landed_sha, landed_via, landed_at, source, observed_at, note, updated_at)
SELECT t.task_id, t.owner_user_id, t.chain_id, coalesce(ch.work_project_id, ''), t.repo_id,
  CASE WHEN t.dest_ref <> '' THEN t.dest_ref ELSE coalesce(r.default_branch, '') END,
  coalesce(c.bridge_id, ''), t.attempt_no, 'none', '', w.branch,
  CASE w.bucket WHEN 0 THEN 'landed' WHEN 1 THEN 'no_changes' WHEN 3 THEN 'pushed' WHEN 4 THEN 'not_pushed'
                WHEN 5 THEN 'uncommitted' ELSE 'attention' END,
  w.base_sha, w.head_sha,
  CASE WHEN w.bucket = 0 THEN w.head_sha ELSE '' END, CASE WHEN w.bucket = 0 THEN 'ancestry' ELSE '' END,
  CASE WHEN w.bucket = 0 THEN (CASE WHEN w.reported_at < 100000000000 THEN w.reported_at * 1000 ELSE w.reported_at END) ELSE 0 END,
  'migrated', CASE WHEN w.reported_at < 100000000000 THEN w.reported_at * 1000 ELSE w.reported_at END,
  CASE WHEN w.bucket = 6 THEN CASE w.cause WHEN 1 THEN 'merge conflict' WHEN 2 THEN 'diverged from the destination'
    WHEN 3 THEN 'push rejected' WHEN 4 THEN 'stale base' WHEN 5 THEN 'wrong base' ELSE 'needs integration' END ELSE '' END,
  CAST(unixepoch('subsec') * 1000 AS INTEGER)
FROM tasks t
JOIN task_chains ch ON ch.chain_id = t.chain_id AND ch.owner_user_id = t.owner_user_id
LEFT JOIN repos r ON r.repo_id = t.repo_id AND r.owner_user_id = t.owner_user_id
JOIN task_work_refs w ON w.task_id = t.task_id AND w.bucket <> 2
  AND w.bucket = (SELECT max(x.bucket) FROM task_work_refs x WHERE x.task_id = t.task_id AND x.bucket <> 2)
LEFT JOIN vcs_clones c ON c.clone_id = w.clone_id
WHERE t.repo_id <> '' AND t.chain_id NOT IN (SELECT chain_id FROM owner_legacy_frozen_chains);

DROP TABLE m372_dirs;
