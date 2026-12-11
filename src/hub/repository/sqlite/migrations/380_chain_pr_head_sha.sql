-- The commit a PR's head branch points at, as the forge last reported it
-- (pull_request opened/synchronize/...). Linked tasks that have not landed
-- show this head, so pushes to an open PR are visible without a submit.
ALTER TABLE chain_prs ADD COLUMN head_sha TEXT NOT NULL DEFAULT '' CHECK(length(CAST(head_sha AS BLOB)) <= 64);
