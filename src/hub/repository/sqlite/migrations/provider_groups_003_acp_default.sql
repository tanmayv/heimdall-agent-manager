-- ACP by default (REQ-ACP-DEF-1): every active provider whose catalog lists
-- the ACP transport and carries an ACP recipe now defaults to ACP: claude,
-- codex, copilot and antigravity flip here; kiro and opencode already default
-- to ACP; pi (PTY only) and any PTY-only catalog entry stay on PTY.
-- Only the catalog default changes. Explicit choices are never touched:
-- bridge_provider_settings.transport (a profile's setting on a bridge),
-- agent_instances.runtime_transport_override and the frozen
-- agent_instances.runtime_transport of existing instances all keep their
-- values (REQ-ACP-DEF-2). When ACP is the catalog default but not ready on a
-- bridge, the Hub's resolver falls back to PTY (REQ-ACP-DEF-4,
-- provider/runtime_transport.odin); an explicit ACP choice still fails closed.
BEGIN IMMEDIATE;
UPDATE provider_catalog
SET default_transport = 'acp'
WHERE state = 'active'
  AND default_transport != 'acp'
  AND acp_recipe IS NOT NULL
  AND json_valid(acp_recipe)
  AND json_type(acp_recipe) = 'object'
  AND EXISTS (SELECT 1 FROM json_each(provider_catalog.transports) WHERE value = 'acp');

DELETE FROM provider_catalog_meta;
INSERT INTO provider_catalog_meta (catalog_etag) VALUES ('sha256:b78b645b29c6bd2d76847105382e3d3139fcd9ee3bf44f985e9850bbdb4cf902');
COMMIT;
