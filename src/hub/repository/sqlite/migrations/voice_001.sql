CREATE TABLE IF NOT EXISTS voice_providers (
    owner_user_id TEXT NOT NULL,
    id TEXT NOT NULL,
    record_json TEXT NOT NULL,
    PRIMARY KEY (owner_user_id, id)
);
CREATE TABLE IF NOT EXISTS voice_profiles (
    owner_user_id TEXT PRIMARY KEY NOT NULL,
    record_json TEXT NOT NULL
);
