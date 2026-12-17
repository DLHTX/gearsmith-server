-- The public server list (./list_worker). Only what the list
-- shows, plus what keeps it honest; rows nobody refreshed for a day are
-- deleted by the cron (src/app.js `sweep`).

CREATE TABLE servers (
  id TEXT PRIMARY KEY,          -- sha256 of the server's public key (hex)
  pubkey TEXT NOT NULL,         -- its SubjectPublicKeyInfo, base64
  address TEXT NOT NULL,        -- where the announcement came from (never typed in)
  port INTEGER NOT NULL,
  ts INTEGER NOT NULL,          -- the last announcement's own time (ms): later ones only
  seen INTEGER NOT NULL,        -- when the Worker last heard it (s)
  probed INTEGER NOT NULL,      -- when the TCP probe last passed (s)
  name TEXT NOT NULL,
  color TEXT NOT NULL,
  motd TEXT NOT NULL,
  players INTEGER NOT NULL,
  max_players INTEGER NOT NULL,
  lobbies INTEGER NOT NULL,
  max_lobbies INTEGER NOT NULL,
  lobby_size INTEGER NOT NULL,
  mods INTEGER NOT NULL,
  mods_bytes INTEGER NOT NULL,
  enc INTEGER NOT NULL,
  cert TEXT NOT NULL,           -- PEM ("" when not encrypting), served by /v1/cert/<id>
  fingerprint TEXT NOT NULL,    -- SHA-256 of the certificate's DER, upper-case hex
  protocol INTEGER NOT NULL,
  steam INTEGER NOT NULL        -- require_steam
);
CREATE INDEX servers_seen ON servers (seen);
CREATE INDEX servers_address ON servers (address);

-- koray's ban list: kind 'address' (an IP) or 'id' (a server key). Edit with
-- wrangler d1 execute (./README.md, "公开列表").
CREATE TABLE bans (
  kind TEXT NOT NULL,
  value TEXT NOT NULL,
  note TEXT NOT NULL DEFAULT '',
  PRIMARY KEY (kind, value)
);

-- When an address:port was last probed and whether it answered, so the
-- probe never runs more than once a minute against one place.
CREATE TABLE probes (
  target TEXT PRIMARY KEY,
  at INTEGER NOT NULL,
  ok INTEGER NOT NULL
);
CREATE INDEX probes_at ON probes (at);
