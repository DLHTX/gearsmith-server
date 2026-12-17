# Running a server list (optional, for communities)

There is no official server list and no official server. This Worker is
optional code for anyone who wants to run a list for their community (a
group of friends, a forum, a streamer's players): servers that set its
address announce themselves there, and players who put the same address in
their game see those servers under 公开服务器 / Public servers. A server
nobody lists still works the same: players join it on the LAN or by
address.

It serves `GET /v1/servers`, `GET /v1/cert/<id>`, `POST /v1/announce`, and
optionally the Steam pass for servers with `require_steam = true`
(`POST /v1/pass`). Storage is one D1 database on your own Cloudflare
account (the free plan is enough for a few hundred servers).

Everything below runs on your machine, from this folder
(`list_worker`). Steps 1 to 5 are done once.

## 1. Database

    npx wrangler@4 login
    npx wrangler@4 d1 create gearsmith-server-list

Put the printed `database_id` into `wrangler.toml` (`[[d1_databases]]`), and
uncomment `account_id` with your Cloudflare account. Then:

    npx wrangler@4 d1 migrations apply gearsmith-server-list --remote

## 2. The pass key pair (only for require_steam; most lists skip 2 and 3)

The pass needs a Steam **publisher** Web API key (step 3), which only the
game's publisher has. Without it, skip steps 2 and 3: the list works and
servers on it keep `require_steam = false`.

    node tools/make_pass_key.mjs <a folder outside the repository>

It writes `pass_private.pem` and `pass_public.pem` there.

- `npx wrangler@4 secret put PASS_PRIVATE_KEY` and paste the whole of
  `pass_private.pem`. Then delete the file or keep it offline: anyone who
  has it can sign passes.
- Give `pass_public.pem` to the servers that use this list: each sets
  `pass_key` in its server.cfg to that file. Servers check passes against
  it offline.

## 3. The Steam publisher Web API key (only for require_steam)

    npx wrangler@4 secret put STEAM_WEB_API_KEY

Paste the publisher key from Steamworks (Users & Permissions, Manage Groups,
the group's Web API key). It never goes into a file or the game. Without
it `/v1/pass` answers `503 not_set_up` and the list still works.

## 4. Deploy

    npx wrangler@4 deploy

## 5. The address

Give the Worker an address: Workers & Pages, `gearsmith-server-list`,
Settings, Domains & Routes, Add, Custom domain (a domain of your own), or
turn `workers_dev` on in `wrangler.toml` for a `*.workers.dev` address.
Then tell people:

- server owners: in server.cfg, `list_url = "https://<your address>"` and
  `public = true` (and TCP on the server's port open, for the check);
- players: in the game's `settings.cfg`, under `[net]`,
  `list_url = "https://<your address>"` (the file is in the game's user
  folder; Windows `%APPDATA%\Godot\app_userdata\GEARSMITH`). The 公开服务器 /
  Public servers tab shows up in the Servers popup only when this is set.

## Bans

By address or by server id; takes effect on the next heartbeat (at most a
minute), and the entry leaves the list.

    npx wrangler@4 d1 execute gearsmith-server-list --remote --command "INSERT INTO bans (kind, value, note) VALUES ('address', '203.0.113.9', 'spam names')"
    npx wrangler@4 d1 execute gearsmith-server-list --remote --command "INSERT INTO bans (kind, value, note) VALUES ('id', '<64 hex>', '')"
    npx wrangler@4 d1 execute gearsmith-server-list --remote --command "DELETE FROM bans WHERE value = '203.0.113.9'"

## Limits (wrangler.toml and src/app.js)

- Rate limits: `ANNOUNCE_RATE` per address, `GLOBAL_RATE` for all
  announcements, `PASS_RATE` / `PASS_GLOBAL_RATE` for passes.
- At most 500 servers, 4 per address; one heartbeat a minute; an entry
  missing for 200 s leaves the list, after a day it is forgotten (cron every
  10 minutes). The list is cached 30 s at the edge.
- A server's TCP probe runs at most once a minute per address and port.

## Local run and tests

    node --test test/                       (the unit tests, no Cloudflare)
    node test/local_server.mjs --port=8788  (a local list for a server's list_url)
