CREATE INDEX idx_work_refs_task_branch_peer ON task_work_refs(task_id, branch, clone_id)
WHERE head_sha<>'';
