extends RefCounted
## server.cfg: what the person running the server sets. Missing file: a
## commented default is written next to it and used. Every value is read
## through a clamp, so a typo cannot open the server wider than its limits.

const Proto = preload("relay_protocol.gd")

const DEFAULT_TEXT := """; GEARSMITH co-op server
; Save and restart the server after changing anything here.

[server]
name = "GEARSMITH Server"
; name colour in the server list, #rrggbb
name_color = "#ffcc44"
; one line players see when they come in
motd = ""
port = 24690
; listen on this address only ("*" = every network card)
bind = "*"
; announce the server on the local network so players there see it without typing an address
lan_broadcast = true
; encrypt every connection (DTLS). The server makes its own key and certificate
; on first start (server.key, server.crt beside this file) and prints the
; certificate's fingerprint; keep server.key secret and keep both files, or
; every player who has been here before is warned that the server changed.
encrypt = true
; show this server in a community server list (list_url below). Off by
; default, and there is no official list: a dorm LAN or friends typing the
; address never need one. On (with list_url set): the server makes its own
; signing key (id.key beside this file; keep it, it is the server's identity
; in the list) and tells the list about itself once a minute. The list takes
; the address the server's messages come from and checks the server answers
; there, so forward BOTH UDP and TCP on the port above to this computer.
public = false
; only players with a genuine copy on Steam. Needs a list service you run
; yourself (list_worker) holding a Steam publisher Web API key, its address in
; list_url and its pass key in pass_key; players need the same list address
; in their game settings. In practice off for servers players host.
require_steam = false
; the address of a server list someone runs (list_worker); "" none: never
; listed, and public = true stays unlisted
list_url = ""
; the pass service's public key, a PEM file (require_steam only)
pass_key = ""

[limits]
; lobbies open at once. Measured on one core (each lobby at its worst, 80 KB/s a guest):
; a dorm PC 3-10; a 1-2 core cloud server with 100 Mbit up about 30 encrypted, 40 not;
; more than about 50 on one server: run a second server on another port instead.
max_lobbies = 20
; players on the server at once, browsing included
max_players = 80
; players in one lobby, at most 4
lobby_size = 4
; lobbies one address may have open at once
lobbies_per_address = 4
; connections from one address (a campus or a dorm behind one router shares one)
connections_per_address = 16
; what one player may send, kilobytes a second; past it packets are dropped, far past it they are cut off
kb_per_second = 512

[mods]
; mods players download when they come in, Minecraft style: put each mod's folder
; (the one with gearsmith_mod.json in it) into this folder, beside server.cfg, and
; restart (or wait: the folder is looked at again every 10 seconds). Only what the
; game runs sandboxed is handed out: the manifest, strings.csv, .png and .wav under
; assets/, .sgd scripts under scripts/. A mod with a .gd script, a native library,
; a program, a scene or resource file, or an archive in it is refused whole (the
; log says which file). Players are asked before anything downloads, and the mods
; are on only while they play here. "" turns server mods off.
folder = "mods"
; at most this many mods (0 to 32)
max_mods = 16
; at most this many megabytes of mods in all (1 to 128)
max_mb = 32
; how fast one player downloads, kilobytes a second
kb_per_second = 256
; all downloads together, kilobytes a second, so the games in the lobbies keep
; their bandwidth (about 64 KB/s a lobby at its busiest)
total_kb_per_second = 1024
; players downloading at once; the others wait their turn
downloads = 4
"""

var name := "GEARSMITH Server"
var name_color := "#ffcc44"
var motd := ""
var port := Proto.PORT
var bind := "*"
var lan_broadcast := true
var encrypt := true
var public := false
var require_steam := false
## "" none: no list, no passes (`list_at`).
var list_url := ""
## A PEM file with the pass service's public key (require_steam);
## relative to server.cfg's folder.
var pass_key := ""
var max_lobbies := 20
var max_players := 80
var lobby_size := 4
var lobbies_per_address := 4
var connections_per_address := 16
var kb_per_second := 512
## [mods]: the folder ("" off; relative to server.cfg's folder, see
## `mods_folder_at`), the limits, the download pace.
var mods_folder := "mods"
var mods_max := 16
var mods_max_mb := 32
var mods_kb_per_second := 256
var mods_total_kb_per_second := 1024
var mods_downloads := 4

## Reads `path`; writes the default there first when it is missing (and
## `write_default`). Returns "" or what was wrong.
func load_file(path: String, write_default := true) -> String:
	if not FileAccess.file_exists(path):
		if write_default:
			var out := FileAccess.open(path, FileAccess.WRITE)
			if out != null:
				out.store_string(DEFAULT_TEXT)
				out.close()
		return load_text(DEFAULT_TEXT)
	var file := ConfigFile.new()
	var error := file.load(path)
	if error != OK:
		return "cannot read %s (error %d)" % [path, error]
	_take(file)
	return ""

func load_text(text: String) -> String:
	var file := ConfigFile.new()
	var error := file.parse(text)
	if error != OK:
		return "cannot parse config (error %d)" % error
	_take(file)
	return ""

func _take(file: ConfigFile) -> void:
	name = Proto.clean_text(file.get_value("server", "name", name), Proto.NAME_MOST)
	if name.is_empty():
		name = "GEARSMITH Server"
	var colour := Proto.clean_color(file.get_value("server", "name_color", name_color))
	name_color = colour if colour != "" else "#ffcc44"
	motd = Proto.clean_text(file.get_value("server", "motd", motd), Proto.MOTD_MOST)
	port = clampi(_int(file.get_value("server", "port", port), Proto.PORT), 1024, 65534)
	bind = str(file.get_value("server", "bind", bind)).strip_edges()
	if bind.is_empty():
		bind = "*"
	lan_broadcast = bool(file.get_value("server", "lan_broadcast", lan_broadcast))
	encrypt = bool(file.get_value("server", "encrypt", encrypt))
	public = bool(file.get_value("server", "public", public))
	require_steam = bool(file.get_value("server", "require_steam", require_steam))
	var url: Variant = file.get_value("server", "list_url", list_url)
	list_url = (url as String).strip_edges().trim_suffix("/") if url is String else ""
	if not (list_url.begins_with("https://") or list_url.begins_with("http://")) or list_url.length() > 200:
		list_url = ""
	var key_file: Variant = file.get_value("server", "pass_key", pass_key)
	pass_key = (key_file as String).strip_edges() if key_file is String else ""
	max_lobbies = clampi(_int(file.get_value("limits", "max_lobbies", max_lobbies), 20), 1, 4000)
	max_players = clampi(_int(file.get_value("limits", "max_players", max_players), 80), 2, 4000)
	lobby_size = clampi(_int(file.get_value("limits", "lobby_size", lobby_size), 4), 2, 4)
	lobbies_per_address = clampi(_int(file.get_value("limits", "lobbies_per_address", lobbies_per_address), 4), 1, 4000)
	connections_per_address = clampi(_int(file.get_value("limits", "connections_per_address", connections_per_address), 16), 1, 4000)
	kb_per_second = clampi(_int(file.get_value("limits", "kb_per_second", kb_per_second), 512), 32, 65536)
	var folder: Variant = file.get_value("mods", "folder", mods_folder)
	mods_folder = (folder as String).strip_edges() if folder is String else ""
	mods_max = clampi(_int(file.get_value("mods", "max_mods", mods_max), 16), 0, Proto.MOD_MOST)
	mods_max_mb = clampi(_int(file.get_value("mods", "max_mb", mods_max_mb), 32), 1, Proto.MOD_BYTES_MOST >> 20)
	mods_kb_per_second = clampi(_int(file.get_value("mods", "kb_per_second", mods_kb_per_second), 256), 16, 65536)
	mods_total_kb_per_second = clampi(_int(file.get_value("mods", "total_kb_per_second", mods_total_kb_per_second), 1024), 64, 262144)
	mods_downloads = clampi(_int(file.get_value("mods", "downloads", mods_downloads), 4), 1, 64)

## The mods folder as a path ("" when mods are off): relative to `base`
## (server.cfg's folder) unless it is absolute.
func mods_folder_at(base: String) -> String:
	if mods_folder == "" or mods_max == 0:
		return ""
	if mods_folder.is_absolute_path():
		return mods_folder.simplify_path()
	return base.path_join(mods_folder).simplify_path()

## The list and pass service ("" none set: nothing is listed).
func list_at() -> String:
	return list_url

## Announced to a list: `public` and a list_url (there is no official list,
## so `public` alone keeps the server unlisted; server_main says so once).
func listed() -> bool:
	return public and list_url != ""

## What stops the server from starting ("" nothing): require_steam with no
## list to hand players their passes.
func start_problem() -> String:
	if require_steam and list_url == "":
		return "require_steam needs list_url (a list service you run yourself, with a Steam publisher Web API key: list_worker/DEPLOY.md) and pass_key. Set require_steam = false otherwise."
	return ""

## One line for the log at start ("" none): public with no list to be on.
func start_note() -> String:
	if public and list_url == "":
		return "public = true but list_url is empty: there is no official server list, so this server stays unlisted (players join it on the LAN or by address). To be listed, set list_url to a list someone runs."
	return ""

## This server needs its own signing key (id.key): it is listed, or it
## checks passes (each pass names the server it is for).
func needs_id() -> bool:
	return listed() or require_steam

static func _int(value: Variant, fallback: int) -> int:
	if value is int:
		return value
	if value is float:
		return int(value)
	if value is String and (value as String).is_valid_int():
		return (value as String).to_int()
	return fallback

## What the server tells a player who comes in (and the LAN announcement).
func public_info() -> Dictionary:
	return {"name": name, "color": name_color, "motd": motd, "lobby_size": lobby_size, "max_lobbies": max_lobbies, "max_players": max_players, "enc": encrypt}
