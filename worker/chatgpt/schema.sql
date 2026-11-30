CREATE TABLE IF NOT EXISTS mm_enrollment (
  hash TEXT PRIMARY KEY, expires INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS mm_device (
  id INTEGER PRIMARY KEY CHECK (id = 1), hash TEXT NOT NULL,
  synced INTEGER, snapshot TEXT
);
CREATE TABLE IF NOT EXISTS mm_oauth (
  hash TEXT PRIMARY KEY, kind TEXT NOT NULL, expires INTEGER NOT NULL,
  device_hash TEXT NOT NULL, binding TEXT
);
CREATE INDEX IF NOT EXISTS mm_oauth_expiry ON mm_oauth(expires);
CREATE TABLE IF NOT EXISTS mm_proposals (
  id TEXT PRIMARY KEY, device_hash TEXT NOT NULL, created INTEGER NOT NULL,
  status TEXT NOT NULL, digest TEXT NOT NULL, payload TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS mm_proposals_status ON mm_proposals(device_hash, status, created);
