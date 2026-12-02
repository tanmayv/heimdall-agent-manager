-- The service registry of a run (docs/app-runs.md): an endpoint is 'ready' while its process is
-- healthy, and 'gone' once it ended, restarts or turned unhealthy. A gone row keeps the generation
-- that ended it, so a late 'ready' of an older start is refused. registry_revision rises with every
-- change of a run's endpoints; bridges keep the snapshot with the highest one.
ALTER TABLE app_endpoints ADD COLUMN state TEXT NOT NULL DEFAULT 'ready' CHECK (state IN ('ready', 'gone'));
ALTER TABLE app_runs ADD COLUMN registry_revision INTEGER NOT NULL DEFAULT 0 CHECK (registry_revision >= 0);
