-- C6.1 (plan docs/plans/c6-settings-onboarding-increments.md §3.1; shared rules
-- docs/plans/cloud-shared-rules.md §1): the Enable ceremony's enrolment marker.
--   enrol_nonce       the one-time nonce of the enrol ticket the hub minted last
--                     ('' when no ceremony is pending);
--   enrol_expires_at  RFC 3339, when that ticket expires.
-- Set by Enable (only while the record is disabled or needs_reenroll, under the
-- version it read); cleared by every lifecycle transition (an enrolment moving the
-- record to sleeping, or a disable) in the transition statement itself. The ticket
-- itself and the signing key are never stored.
ALTER TABLE remote_bridges ADD COLUMN enrol_nonce TEXT NOT NULL DEFAULT '';
ALTER TABLE remote_bridges ADD COLUMN enrol_expires_at TEXT NOT NULL DEFAULT '';
