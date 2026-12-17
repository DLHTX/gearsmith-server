---
name: deploy-gearsmith-server
description: Set up, run, update and troubleshoot a GEARSMITH co-op server (the open-source relay from github.com/DLHTX/gearsmith-server) for a player - on a PC in a dorm or LAN, on a cloud VM or any machine with a public IP, or with Docker. Use when the user asks to host, install, start, configure, open ports for, add to a community server list, add mods to, update, back up or fix a GEARSMITH server ("开服", "搭服务器", "host a GEARSMITH server").
---

# Deploy a GEARSMITH co-op server

The server is a small headless program. It does not run the game: it keeps
lobbies and forwards packets between the players in each lobby (the lobby's
host runs the game). One process uses one CPU core; no GPU, no game install.

Full reference: README.md / README.zh.md in the repository root (every
`server.cfg` key with its default and limits, capacity numbers, security
notes). Read it when a detail below is not enough.

## Rules for you (the assistant)

- Never ask the user for passwords, Steam credentials, API keys or private
  keys, and never put any into files, commands or chat. The server needs none.
- Never turn off security to make something work: keep `encrypt = true`, keep
  the firewall on (open one port, do not disable it), never run the server as
  root/Administrator, never `chmod 777`, never copy `server.key` or `id.key`
  anywhere public.
- Ask before anything that changes the user's system outside the server
  folder (firewall rules, services, Docker installs) and say what it does.
- Prefer the release builds from the repository's Releases page. Check the
  `.sha256` file next to each download.

## 1. Ask which case

Ask the user one question first:

1. **LAN** - everyone is on the same network (dorm, internet cafe, one router).
   One PC runs the server; the others find it in the game's 服务器 / Servers
   popup under 局域网 / LAN. No router settings.
2. **Own machine with a public address** - a cloud VM (any provider) or a home
   PC whose router forwards a port. Friends connect by address (optionally a
   community-run server list, step 7).
3. **No server** - there are no official servers. Their options: a friend on
   the same network runs one (case 1); Steam rooms (the game's 多人联机 /
   Co-op page, 邀请好友 / Invite friends) need no server; a friend's server
   by address (Servers popup, type the address, 连接 / Connect); or rent a
   small cloud VM: 1-2 cores with 100 Mbit uplink holds about 30 lobbies
   (4 players each), then continue with case 2.

Then detect the OS (`uname -s`, or `$env:OS` / `ver` on Windows) and whether
Docker is present (`docker version`).

## 2. Get the server

Release assets (Releases page of github.com/DLHTX/gearsmith-server):

- Windows: `gearsmith-server-windows.zip` - `gearsmith-server.exe`,
  `gearsmith-server.console.exe`, `start.bat`.
- Linux x86_64: `gearsmith-server-linux.tar.gz` - `godot` (Godot 4.6.1's own
  Linux binary), `gearsmith-server.pck`, `start.sh`.

Unpack into its own folder (Windows: e.g. `C:\GearsmithServer`; Linux:
`/opt/gearsmith-server`). On Linux the binary needs only glibc.

Docker: build from the Linux build folder with the repository's
`docker/Dockerfile` (`docker build -f docker/Dockerfile -t gearsmith-server
<build folder>`), or use `docker/compose.yaml`.

## 3. First start and server.cfg

Start once; it writes a commented `server.cfg` beside itself (Docker:
`/data/server.cfg`), makes `server.key` + `server.crt` (encryption) and prints:

    certificate fingerprint (SHA-256): 1A2B 3C4D ...
    <name>: players connect to this computer's address, port 24690 (UDP)

Stop it, edit `server.cfg`, start again. Safe values to set:

```ini
[server]
name = "Dorm 302"          ; up to 24 characters, shown to players
name_color = "#ffcc44"
motd = "Be nice"           ; up to 160 characters
port = 24690               ; UDP; keep the default unless it is taken
encrypt = true             ; keep it on
lan_broadcast = true       ; case 1: on. A cloud VM: off is fine
public = false             ; only with a community list, see step 7
require_steam = false      ; keep off (needs a publisher Steam key, step 7)

[limits]
max_lobbies = 20           ; default 20; dorm PC 3-10; 1-2 core VM ~30
max_players = 80
```

Do not raise `kb_per_second` or the per-address limits unless the user knows
why (they protect the server). Invalid values are clamped, never widened.

## 4. Open the firewall

Only UDP on the server port (plus TCP on the same number if `public = true`).

- Windows (ask first; needs an elevated prompt):
  `netsh advfirewall firewall add rule name="GEARSMITH server" dir=in action=allow protocol=UDP localport=24690`
  (the first start may also show Windows' own firewall prompt: allow Private
  networks for LAN use).
- Linux ufw: `sudo ufw allow 24690/udp` (and `sudo ufw allow 24690/tcp` for
  public). firewalld: `sudo firewall-cmd --permanent --add-port=24690/udp && sudo firewall-cmd --reload`.
- Cloud: also open the port in the provider's security group / firewall in
  their web console. Remind the user; you usually cannot do it for them.
- Home router (case 2 at home): forward UDP 24690 (and TCP 24690 for public)
  to the PC's LAN address. A carrier-grade NAT (CGNAT) line cannot be reached
  from outside at all: use a cloud VM instead.

## 5. Keep it running

- Windows: double-click `start.bat` (the window shows the log; closing it
  stops the server). To start with Windows: Task Scheduler, "At log on",
  action `start.bat`, "Start in" the server folder. Run as the normal user.
- Linux: `deploy/gearsmith-server.service` (systemd, dedicated user, hardened):
  copy the build to `/opt/gearsmith-server`, the unit to
  `/etc/systemd/system/`, `sudo systemctl enable --now gearsmith-server`; the
  config lives in `/var/lib/gearsmith-server/`. Log: `journalctl -u gearsmith-server -f`.
- Docker: `docker run -d --init --restart unless-stopped --name gearsmith -p 24690:24690/udp -p 24690:24690/tcp -v gearsmith-data:/data gearsmith-server`
  (`--init` matters: the server stops at once on `docker stop`).

## 6. Check it works

- The log shows `listening on *:24690, ...` and the certificate fingerprint,
  no error about the port.
- From another machine with Godot 4.6.1 and the repository checked out:
  `godot --headless --path <repo> -s tools/smoke.gd -- --address=<address> --port=24690`
  (`--plain` if `encrypt = false`; `--crt=server.crt` to accept only that certificate)
  should end with `OK: hello, lobby, join and packets both ways`.
- In the game: Servers popup -> LAN tab (case 1) or type `address:port`
  (case 2). The first visit remembers the server's certificate; tell the user
  the fingerprint so friends can compare it if the game ever warns that the
  server's identity changed.

## 7. Optional: a community server list (case 2)

There is no official server list. Only if the user's community runs one (with
`list_worker/` from the repository) and gives them its address: set
`list_url = "https://<that address>"` and `public = true`, restart. `public =
true` without `list_url` stays unlisted (the log says so). Listed, the server
makes `id.key` (its identity in the list; back it up), announces itself once
a minute, and the list checks it from the internet over TCP on the same
port: open TCP too. The log says `public list: listed as <address>:<port>` or
why not (`unreachable`: the TCP port is closed or the address is behind NAT;
`clock`: fix the system clock; `per_address`: at most 4 servers per address).
LAN addresses are never listed. Players see the list only after they put the
same address in their game's `settings.cfg` (`[net] list_url`).

Keep `require_steam = false`: the pass it needs comes from a list service
holding a Steam publisher Web API key, which player-run lists do not have.

## 8. Mods (optional)

Put each mod's folder (the one with `gearsmith_mod.json`) into `mods/` beside
`server.cfg`. Only these files are handed out: `gearsmith_mod.json`,
`strings.csv`, `assets/**.png|.wav`, `scripts/**.sgd`. A mod containing `.gd`,
native libraries, programs, scenes/resources or archives is refused whole
(the log names the file) - do not try to work around it; that rule keeps
players' PCs safe. Players are asked before anything downloads. Limits:
`[mods] max_mods`, `max_mb`. The folder is re-read every 10 seconds.

## 9. Update and back up

- Back up `server.cfg`, `bans.cfg`, `server.key`, `server.crt`, `id.key` and
  `mods/` (Docker: the `/data` volume). Losing `server.key`/`server.crt`
  makes every returning player's game warn that the server changed; losing
  `id.key` makes it a new entry in a server list.
- Update: stop, replace only the program files (`.exe`/`.pck`/`godot`), keep
  the files above, start. A game and server of different protocol versions
  refuse each other ("the server runs a different version"): update both.

## 10. Troubleshooting

- `cannot listen on port`: another server or program has the port; change
  `port` or stop the other one.
- Friends time out: firewall / security group / router forward (UDP); wrong
  address (LAN address from outside, or public address from inside some routers).
- "The server's identity changed" in the game: the server's key files were
  replaced. If that was the user (reinstall), players may trust the new one;
  otherwise someone may be in the middle - do not tell players to trust it.
- `require_steam needs list_url` or `require_steam: set pass_key`: set
  `require_steam = false` (see step 7).
- `public = true but list_url is empty`: normal; the server is not in any
  list. Friends join by address or on the LAN.
- Bans: `bans.cfg` beside `server.cfg`: `[bans]` / `addresses = ["1.2.3.4"]`,
  picked up within 10 seconds.
- Load: start with `--stats=10` for a line of load every 10 seconds.
