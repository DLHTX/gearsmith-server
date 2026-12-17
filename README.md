# GEARSMITH co-op server

The open-source co-op server for [GEARSMITH](https://store.steampowered.com/app/5467120/).
Players on it open and join four-player rooms without Steam's lobbies: on a
dorm or internet-cafe LAN, on a cloud server, or in Docker. The server does
not run the game. It keeps the room list and forwards each room's packets
between its players (the room's host runs the game), so one process needs
one CPU core, no GPU and no game install.

中文说明：[README.zh.md](README.zh.md)

Setting it up with an AI assistant: point it at
[`skills/deploy-gearsmith-server/SKILL.md`](skills/deploy-gearsmith-server/SKILL.md).
It asks which case you are in, then installs, configures, opens the
firewall, starts the service and checks it, without asking for passwords or
turning security off.

In the game, co-op page, 服务器 / Servers, 自己开服务器 / Host your own
server shows a short page that points here.

## Quick start

Downloads: the Releases page (`gearsmith-server-windows.zip`,
`gearsmith-server-linux.tar.gz`, each with a `.sha256`).

**A PC on a LAN (dorm, internet cafe, one router).** Unzip, double-click
`start.bat` (Linux: `./start.sh`). Allow it when the Windows firewall asks
(Private networks). Everyone else: co-op page, Servers, LAN tab, pick it.
The PC running the server can play too.

**A cloud server or a PC with a public address (Linux).**

    tar xzf gearsmith-server-linux.tar.gz -C /opt/gearsmith-server
    /opt/gearsmith-server/start.sh            # once: writes server.cfg, prints the fingerprint
    sudo ufw allow 24690/udp

Open UDP 24690 in the provider's security group too. Friends: Servers, type
`address:24690`, Connect. To keep it running, use the systemd unit in
`deploy/gearsmith-server.service` (instructions at its top). A home PC needs
UDP 24690 forwarded on the router; a line behind carrier-grade NAT cannot be
reached from outside (use a cloud server).

**Docker.**

    docker build -f docker/Dockerfile -t gearsmith-server <folder with godot + gearsmith-server.pck>
    docker run -d --init --restart unless-stopped --name gearsmith \
      -p 24690:24690/udp -p 24690:24690/tcp -v gearsmith-data:/data gearsmith-server

or `docker/compose.yaml`. `/data` holds `server.cfg`, `bans.cfg`, the keys
and `mods/`. The image runs as uid 10690 with a read-only root and no
capabilities. `--init` lets `docker stop` end it at once.

**Checking it.** The log says `listening on *:24690, ...` and
`certificate fingerprint (SHA-256): ...`. From another machine with Godot
4.6.1 and this repository:

    godot --headless --path . -s tools/smoke.gd -- --address=<address> --port=24690

prints `OK: hello, lobby, join and packets both ways`.

## Ports and firewall

| what | port | when |
|---|---|---|
| players (ENet over UDP, DTLS) | UDP 24690 (`port`) | always |
| LAN announcement | UDP broadcast to 24691 | `lan_broadcast = true` |
| a server list's check | TCP 24690 (same number) | `public = true` with a `list_url` |

Windows: `netsh advfirewall firewall add rule name="GEARSMITH server" dir=in action=allow protocol=UDP localport=24690`.
Linux: `ufw allow 24690/udp` or `firewall-cmd --permanent --add-port=24690/udp`.

## Capacity (one core, measured 2026-12-16)

Each room 1 host + 3 guests; "busy" is 20 KB/s a guest, "worst" 80 KB/s (the
whole map awake). Pass: no packet lost at the server, one-way p95 at most 5 ms.

| | busy | worst |
|---|---|---|
| Linux, encrypted | 100 rooms | 25 rooms |
| Linux, not encrypted | 100 rooms | 100 rooms |
| Windows, encrypted | 50 rooms | 50 rooms |
| Windows, not encrypted | 150 rooms | 25 rooms |

Traffic: about 64 KB/s out per room when busy, 245 KB/s at worst. Memory:
about 90 MB plus 0.5 MB a room. Suggested `max_lobbies`:

| machine | encrypted | not encrypted |
|---|---|---|
| dorm PC, old laptop | 3 - 10 | 3 - 10 |
| 1 - 2 core cloud server, 100 Mbit up | 30 | 40 |
| 4+ cores, 1 Gbit | 40 - 60 per process (more: another process on another port) | 100 |

## server.cfg

Written with comments on the first start, beside the server (Docker:
`/data/server.cfg`; systemd: `/var/lib/gearsmith-server/server.cfg`).
Restart after changes. Every value is clamped, so a typo never opens the
server wider than its limits. Generated from `server_config.gd` by
`tools/cfg_reference.py`:

| key | default | limits | what it does |
|---|---|---|---|
| `[server] name` | `"GEARSMITH Server"` | up to 24 characters; [ ] and control characters dropped |  |
| `[server] name_color` | `"#ffcc44"` | #rrggbb, anything else gives #ffcc44 | name colour in the server list, #rrggbb |
| `[server] motd` | `""` | up to 160 characters | one line players see when they come in |
| `[server] port` | `24690` | 1024 - 65534 |  |
| `[server] bind` | `"*"` |  | listen on this address only ("*" = every network card) |
| `[server] lan_broadcast` | `true` |  | announce the server on the local network so players there see it without typing an address |
| `[server] encrypt` | `true` |  | encrypt every connection (DTLS). The server makes its own key and certificate on first start (server.key, server.crt beside this file) and prints the certificate's fingerprint; keep server.key secret and keep both files, or every player who has been here before is warned that the server changed. |
| `[server] public` | `false` |  | show this server in a community server list (list_url below). Off by default, and there is no official list: a dorm LAN or friends typing the address never need one. On (with list_url set): the server makes its own signing key (id.key beside this file; keep it, it is the server's identity in the list) and tells the list about itself once a minute. The list takes the address the server's messages come from and checks the server answers there, so forward BOTH UDP and TCP on the port above to this computer. |
| `[server] require_steam` | `false` |  | only players with a genuine copy on Steam. Needs a list service you run yourself (list_worker) holding a Steam publisher Web API key, its address in list_url and its pass key in pass_key; players need the same list address in their game settings. In practice off for servers players host. |
| `[server] list_url` | `""` | http(s) only, up to 200 characters | the address of a server list someone runs (list_worker); "" none: never listed, and public = true stays unlisted |
| `[server] pass_key` | `""` |  | the pass service's public key, a PEM file (require_steam only) |
| `[limits] max_lobbies` | `20` | 1 - 4000 | lobbies open at once. Measured on one core (each lobby at its worst, 80 KB/s a guest): a dorm PC 3-10; a 1-2 core cloud server with 100 Mbit up about 30 encrypted, 40 not; more than about 50 on one server: run a second server on another port instead. |
| `[limits] max_players` | `80` | 2 - 4000 | players on the server at once, browsing included |
| `[limits] lobby_size` | `4` | 2 - 4 | players in one lobby, at most 4 |
| `[limits] lobbies_per_address` | `4` | 1 - 4000 | lobbies one address may have open at once |
| `[limits] connections_per_address` | `16` | 1 - 4000 | connections from one address (a campus or a dorm behind one router shares one) |
| `[limits] kb_per_second` | `512` | 32 - 65536 | what one player may send, kilobytes a second; past it packets are dropped, far past it they are cut off |
| `[mods] folder` | `"mods"` |  | mods players download when they come in, Minecraft style: put each mod's folder (the one with gearsmith_mod.json in it) into this folder, beside server.cfg, and restart (or wait: the folder is looked at again every 10 seconds). Only what the game runs sandboxed is handed out: the manifest, strings.csv, .png and .wav under assets/, .sgd scripts under scripts/. A mod with a .gd script, a native library, a program, a scene or resource file, or an archive in it is refused whole (the log says which file). Players are asked before anything downloads, and the mods are on only while they play here. "" turns server mods off. |
| `[mods] max_mods` | `16` | 0 - 32 | at most this many mods (0 to 32) |
| `[mods] max_mb` | `32` | 1 - 128 | at most this many megabytes of mods in all (1 to 128) |
| `[mods] kb_per_second` | `256` | 16 - 65536 | how fast one player downloads, kilobytes a second |
| `[mods] total_kb_per_second` | `1024` | 64 - 262144 | all downloads together, kilobytes a second, so the games in the lobbies keep their bandwidth (about 64 KB/s a lobby at its busiest) |
| `[mods] downloads` | `4` | 1 - 64 | players downloading at once; the others wait their turn |

`bans.cfg` beside it: `[bans]` then `addresses = ["203.0.113.9"]`, read
again every 10 seconds. Start options: `--config=<path>`, `--stats=<seconds>`
(a line of load every so often).

## Encryption and fingerprints

With `encrypt = true` (the default) every connection is DTLS. The first start
makes `server.key` and `server.crt` and prints the certificate's SHA-256
fingerprint. The game remembers a server's certificate on the first visit
and accepts only that one after (servers picked from the public list are
pinned from the list, before the first connection). If the certificate
changes, players are warned and nothing is sent until they accept it. So:
keep `server.key` secret and keep both files across updates; tell your
players the fingerprint so they can compare.

## Mods

Put each mod's folder (the one with `gearsmith_mod.json`) into `mods/`
beside `server.cfg`. Players are asked before anything downloads; the mods
are on only while they play on this server. Only what the game runs
sandboxed is served: `gearsmith_mod.json`, `strings.csv`, `.png` and `.wav`
under `assets/`, `.sgd` scripts under `scripts/`. A mod with a `.gd` script,
a native library, a program, a scene or resource file, or an archive is
refused whole and the log names the file. Limits: `[mods]` above.

## Server lists (opt-in, community-run)

There is no official server list and no official server: every server is
run by players. Most never need a list (LAN players see the server by
itself, friends type the address). Anyone can run a list for their
community with `list_worker/` (a Cloudflare Worker on their own account,
`list_worker/DEPLOY.md`); players who put that list's address in their
game's `settings.cfg` (`[net] list_url`) see its servers under Public
servers.

To be on such a list set `list_url` to its address and `public = true`.
`public = true` without a `list_url` keeps the server unlisted and the log
says so once. Listed, the server makes `id.key` (its identity in the list:
back it up), signs an announcement once a minute, and the list checks it
from the internet over TCP on the same port number: open TCP too. The list
takes the address the announcement came from, never one the server claims,
and never lists LAN addresses. The log says `public list: listed as
<address>:<port>` or why not (`unreachable`: TCP closed or behind NAT;
`clock`: fix the system clock; `per_address`: at most 4 servers an address).

`require_steam = true` lets in only players with a genuine copy: the game
gets a short-lived pass from the list service (Steam checks the account) and
the server checks it offline with `pass_key`. The list service needs a Steam
publisher Web API key for that, so a list run by players cannot offer it:
leave `require_steam = false` (the default). A server with it on and no
`list_url` does not start.

## Security notes

- Never run the server as root or Administrator (the Docker image and the
  systemd unit use their own user).
- Keep `server.key` and `id.key` private; back them up with `server.cfg`,
  `bans.cfg` and `mods/`.
- The limits in `[limits]` (per-address lobbies and connections, per-player
  bandwidth) protect the server; lower them rather than raise them.
- `encrypt = false` sends rooms' traffic in the clear; the game shows such a
  server as not encrypted.
- Names and messages from players and servers are cleaned of control and
  markup characters and cut to length on both ends.

## Updating

Stop, replace the program files (`gearsmith-server.exe` / `.pck` / `godot`),
keep `server.cfg`, `bans.cfg`, the keys and `mods/`, start. A game and a
server of different protocol versions refuse each other: update both.

## Building from source

Godot 4.6.1. `export_presets.cfg` has "Linux x86_64" and "Windows x86_64"
(dedicated server). Without the Linux export template, ship Godot's own
Linux binary as `godot` with `godot --headless --path . --export-pack
"Linux x86_64" gearsmith-server.pck`. The optional list service is in
`list_worker/` (Cloudflare Worker; `list_worker/DEPLOY.md`).

## License

TODO (not decided yet).
