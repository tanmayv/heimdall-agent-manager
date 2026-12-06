-- Opt-in Antigravity ACP runtime: the user-installed CLI's own ACP server
-- (`agy acp`, agy >= 1.5.0), detected on the bridge host. This recipe is
-- checked against the compiled Antigravity descriptor; the bridge never
-- downloads the CLI. The PTY transport stays the default and its launch
-- columns, models, bridge overrides, profiles and instance transport snapshots
-- are unchanged. Ship Hub and Bridge together: older bridges reject unknown
-- ACP recipes.
BEGIN IMMEDIATE;
UPDATE provider_catalog
SET transports = '["pty","acp"]', default_transport = 'pty',
    acp_recipe = '{"command":"agy","args":["acp"],"env":{},"protocol_version":1,"adapter_package":"agy","adapter_version":"1.5.0"}'
WHERE provider = 'antigravity';

DELETE FROM provider_catalog_meta;
INSERT INTO provider_catalog_meta (catalog_etag) VALUES ('sha256:c2d9d7ffdac38faed01c49fbc8dcdaf4c10e36976ec74843eb68c97576d4cdf3');
COMMIT;
