-- C3.2 (plan docs/plans/c3-remote-bridge-runtime-increments.md §3.4): the running
-- start's id and boot verifier (hex SHA-256 of that start's boot token; the token
-- itself is never stored). The unauthenticated undecryptable-state report is accepted
-- only for the stored start whose verifier matches.
--   set:     by the start thread from the Worker's start answer (guarded by the
--            kick's version), or from a Worker status read (guarded by the version
--            read before it). Neither write bumps state_version or updated_at.
--   cleared: by the transition statement that moves the record to disabled or
--            needs_reenroll. Kept through sleeping.
ALTER TABLE remote_bridges ADD COLUMN start_id TEXT NOT NULL DEFAULT '';
ALTER TABLE remote_bridges ADD COLUMN boot_verifier TEXT NOT NULL DEFAULT '';
