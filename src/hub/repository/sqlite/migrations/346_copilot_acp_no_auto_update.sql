-- Copilot ACP descriptor revision 2 no longer forces COPILOT_AUTO_UPDATE=false:
-- the version check is a minimum, so a user's self-updating CLI stays valid.
-- Only the recipe env changes; transports, defaults and settings are untouched.
BEGIN IMMEDIATE;
UPDATE provider_catalog SET acp_recipe='{"command":"copilot","args":["--acp","--stdio"],"env":{},"protocol_version":1,"adapter_package":"@github/copilot","adapter_version":"1.0.114"}' WHERE provider='copilot';
DELETE FROM provider_catalog_meta;
INSERT INTO provider_catalog_meta (catalog_etag) VALUES ('sha256:8def63ee79e31eb2996c6986adc46b6caa93bc41e9af3bb732ab4280190a0c31');
COMMIT;
