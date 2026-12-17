# 装备大师（GEARSMITH）联机服务器

[装备大师](https://store.steampowered.com/app/5467120/) 的开源联机服务器。玩家连上它就能开四人房、进别人的房，不走 Steam 大厅：宿舍、网吧的局域网，云服务器，Docker 都行。服务器不跑游戏，只管房间列表、把每个房间的包在玩家之间转发（游戏由房主跑），所以一个进程只占一个核，不要显卡，不用装游戏。

English: [README.md](README.md)

用 AI 助手装：让它读 [`skills/deploy-gearsmith-server/SKILL.md`](skills/deploy-gearsmith-server/SKILL.md)。它会先问你是哪种情况，再一步步下载、写配置、开防火墙、设成开机自启、检查能不能连，不会问你要密码，也不会关掉安全设置。

游戏里联机页 →「服务器」→「自己开服务器」有一页简短说明，指到这里。

## 快速开始

下载：Releases 页面（`gearsmith-server-windows.zip`、`gearsmith-server-linux.tar.gz`，各带一个 `.sha256`）。

**局域网里的一台电脑（宿舍、网吧、同一个路由器）。** 解压，双击 `start.bat`（Linux 运行 `./start.sh`）。Windows 防火墙问的时候点「允许」（专用网络）。其他人：联机页 →「服务器」→「局域网」里选它。开服务器的电脑也能一起玩。

**云服务器或有公网地址的电脑（Linux）。**

    tar xzf gearsmith-server-linux.tar.gz -C /opt/gearsmith-server
    /opt/gearsmith-server/start.sh            # 第一次：写出 server.cfg，打印证书指纹
    sudo ufw allow 24690/udp

云服务器还要在控制台的安全组里放行 UDP 24690。朋友：「服务器」→ 输入 `地址:24690` → 连接。要一直开着，用 `deploy/gearsmith-server.service`（systemd，用法写在文件开头）。家里的电脑要在路由器上把 UDP 24690 转发过来；运营商大内网（CGNAT）的宽带外面连不进来，只能用云服务器。

**Docker。**

    docker build -f docker/Dockerfile -t gearsmith-server <放着 godot 和 gearsmith-server.pck 的文件夹>
    docker run -d --init --restart unless-stopped --name gearsmith \
      -p 24690:24690/udp -p 24690:24690/tcp -v gearsmith-data:/data gearsmith-server

或者用 `docker/compose.yaml`。`/data` 里放 `server.cfg`、`bans.cfg`、密钥和 `mods/`。镜像用 uid 10690 运行，根目录只读，不带任何特权；`--init` 让 `docker stop` 立刻停下。

**检查。** 日志里有 `listening on *:24690, ...` 和 `certificate fingerprint (SHA-256): ...`。在另一台装了 Godot 4.6.1、拿到这个仓库的电脑上：

    godot --headless --path . -s tools/smoke.gd -- --address=<地址> --port=24690

最后打印 `OK: hello, lobby, join and packets both ways` 就是通的。

## 端口和防火墙

| 用途 | 端口 | 什么时候要 |
|---|---|---|
| 玩家连接（UDP 上的 ENet，DTLS 加密） | UDP 24690（`port`） | 一直要 |
| 局域网广播 | UDP 广播到 24691 | `lan_broadcast = true` |
| 服务器列表的检查 | TCP 24690（同一个号） | `public = true` 并填了 `list_url` |

Windows：`netsh advfirewall firewall add rule name="GEARSMITH server" dir=in action=allow protocol=UDP localport=24690`。
Linux：`ufw allow 24690/udp` 或 `firewall-cmd --permanent --add-port=24690/udp`。

## 容量（一个核，2026-12-16 实测）

每个房间 1 个房主 + 3 个客人；「平时」每个客人 20 KB/s，「最坏」80 KB/s（全图的怪都醒着）。及格线：服务器一个包都不丢，单程 p95 不超过 5 毫秒。

| | 平时 | 最坏 |
|---|---|---|
| Linux 加密 | 100 个房间 | 25 个房间 |
| Linux 不加密 | 100 个房间 | 100 个房间 |
| Windows 加密 | 50 个房间 | 50 个房间 |
| Windows 不加密 | 150 个房间 | 25 个房间 |

流量：平时每个房间服务器发出约 64 KB/s，最坏约 245 KB/s。内存：约 90 MB，每个房间再加约 0.5 MB。推荐的 `max_lobbies`：

| 机器 | 加密 | 不加密 |
|---|---|---|
| 宿舍电脑、旧笔记本 | 3 到 10 | 3 到 10 |
| 1 到 2 核云服务器，100 Mbit 上行 | 30 | 40 |
| 4 核以上、1 Gbit | 一个进程 40 到 60（再多就换个端口多开一个进程） | 100 |

## server.cfg

第一次启动时写在服务器旁边，带注释（Docker：`/data/server.cfg`；systemd：`/var/lib/gearsmith-server/server.cfg`）。改完重启。每个值都会被夹在范围里，写错了也不会把服务器开得比上限更宽。下表由 `tools/cfg_reference.py` 从 `server_config.gd` 生成（说明是文件里的英文注释）：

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

旁边的 `bans.cfg`：`[bans]` 下面写 `addresses = ["203.0.113.9"]`，每 10 秒重读一次。启动参数：`--config=<路径>`、`--stats=<秒>`（每隔这么久打一行负载）。

## 加密和指纹

`encrypt = true`（默认）时每条连接都走 DTLS。第一次启动生成 `server.key` 和 `server.crt`，打印证书的 SHA-256 指纹。游戏第一次连某个服务器时记住它的证书，以后只认这一张（从公开列表里选的服务器，第一次连之前就按列表里的指纹记好了）。证书变了，游戏会提醒玩家，玩家点「信任」之前什么都不发。所以：`server.key` 不要给别人，更新时两个文件都留着；把指纹告诉你的玩家，让他们对得上。

## 模组

把每个模组的文件夹（里面有 `gearsmith_mod.json` 的那个）放进 `server.cfg` 旁边的 `mods/`。玩家下载前游戏会先问；模组只在这个服务器上玩时打开。只发游戏能放在沙盒里跑的东西：`gearsmith_mod.json`、`strings.csv`、`assets/` 下的 `.png` 和 `.wav`、`scripts/` 下的 `.sgd` 脚本。带 `.gd` 脚本、原生库、程序、场景或资源文件、压缩包的模组整个不发，日志里写是哪个文件。上限见上表 `[mods]`。

## 服务器列表（可选，社区自己办）

没有官方服务器列表，也没有官方服务器：服务器都是玩家自己开的。大多数服务器用不着列表：局域网里的人自己就能看到，朋友输入地址就能连。谁想给自己的圈子办一个列表，可以用 `list_worker/`（部署在自己的 Cloudflare 账号上，见 `list_worker/DEPLOY.md`）；玩家把这个列表的地址填进游戏的 `settings.cfg`（`[net]` 下的 `list_url`），服务器弹窗里才会出现「公开服务器」页签。

想进某个列表：`list_url` 写它的地址，再写 `public = true`。只写 `public = true`、没写 `list_url` 时服务器不进任何列表，日志里说一次。进了列表的服务器会生成 `id.key`（它在列表里的身份，要备份），每分钟签名报一次自己的情况，列表从公网用 TCP 连同一个端口号检查它：TCP 也要放行。列表只认报告发出来的地址，不认服务器自己说的，局域网地址一律不收。日志会写 `public list: listed as <地址>:<端口>`，或者为什么没上（`unreachable`：TCP 没放行或者在内网后面；`clock`：系统时间不对；`per_address`：一个地址最多 4 个服务器）。

`require_steam = true` 只让有正版的玩家进：游戏先从列表服务拿一张短期通行证（由 Steam 核对账号），服务器用 `pass_key` 离线核对。列表服务要有 Steam 发行商的 Web API 密钥才做得了这一步，玩家办的列表做不了，所以保持 `require_steam = false`（默认）。打开了它却没写 `list_url` 的服务器不会启动。

## 安全

- 不要用 root 或管理员运行服务器（Docker 镜像和 systemd 单元都用自己的用户）。
- `server.key`、`id.key` 不要外传；和 `server.cfg`、`bans.cfg`、`mods/` 一起备份。
- `[limits]` 里的上限（每个地址的房间数和连接数、每个玩家的带宽）是保护服务器的，宁可调低，别调高。
- `encrypt = false` 时房间里的流量是明文，游戏会把这种服务器标成没加密。
- 玩家和服务器的名字、消息两头都会去掉控制字符和标记、截到规定长度。

## 更新

停掉，只换程序文件（`gearsmith-server.exe` / `.pck` / `godot`），留着 `server.cfg`、`bans.cfg`、密钥和 `mods/`，再启动。游戏和服务器的协议版本不一样会互相拒绝：两边都要更新。

## 从源码构建

Godot 4.6.1。`export_presets.cfg` 里有「Linux x86_64」和「Windows x86_64」（专用服务器）。没有 Linux 导出模板时，用 Godot 自己的 Linux 程序改名 `godot`，再 `godot --headless --path . --export-pack "Linux x86_64" gearsmith-server.pck`。可选的列表服务在 `list_worker/`（Cloudflare Worker，见 `list_worker/DEPLOY.md`）。

## 许可证

TODO（还没定）。
