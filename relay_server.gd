extends RefCounted
## The relay: lobbies and forwarding (docs/discussions/2026-12-16-open-server.md
## 决定一). The game's logic runs in each lobby's host, exactly as in a Steam
## room; this only says who is in which lobby and moves their packets.
##
## Every player keeps one ENet connection here. A lobby's host sends one
## copy of a packet for everyone (target 0) and the server fans it out, so
## the host uploads once instead of once per guest.
##
## Guards (决定五): connections per address, players on the server, lobbies
## per address, a hello within HELLO_WAIT, a byte and packet budget per
## connection (over it packets drop; far over it the connection is cut and
## its address shut out for SHUT_OUT_MS), control messages checked by
## RelayProtocol and nothing read as objects, a ban list by address.
##
## Server mods (决定四, server_mods.gd): with `mods_path` set, the mods in
## that folder are read at start and again when the folder changes (looked
## at every MOD_LOOK_MS); the welcome names their list. A player asks for
## blobs by sha256 (mod_get, at most Proto.MOD_GET_MOST waiting at once)
## and gets them in chunks on Proto.MOD_CHANNEL, paced: each player at
## most `mods_kb_per_second`, all players together at most
## `mods_total_kb_per_second`, and only `mods_downloads` players at a time
## (the others wait their turn), so lobbies playing keep their bandwidth.
##
## Call `start` once and `poll` often (server_main.gd polls in a loop and
## naps only when nothing came; tests poll it inside their own frames).

const Proto = preload("relay_protocol.gd")
const Config = preload("server_config.gd")
const Identity = preload("server_identity.gd")
const ModSet = preload("server_mods.gd")
const PassCheck = preload("server_pass.gd")

const HELLO_WAIT_MS := 5000
## require_steam: a player welcomed must bring its pass within this long (a
## Steam ticket and one HTTPS request: a few seconds).
const PASS_WAIT_MS := 30000
const SHUT_OUT_MS := 60000
## Control messages a connection may send: a second's worth, and a burst.
const CONTROL_RATE := 20.0
const CONTROL_BURST := 40.0
## Game packets a second a connection may send (a lobby host at 15 snapshots
## a second plus events and fx sends far fewer).
const PACKET_RATE := 3000.0
## Drops past the budget before the connection is cut.
const STRIKES_OUT := 400
var strikes_out := STRIKES_OUT
const LAN_EVERY_MS := 2000
const LIST_MOST := 200
const MOD_LOOK_MS := 10000

var config: Config
var connection: ENetConnection
## With `encrypt`: {"key", "cert", "pem", "print"} (server_identity.gd).
var identity: Dictionary = {}
## ENetPacketPeer -> connection record (see _record).
var conns: Dictionary = {}
## lobby id -> {"id", "name", "password", "size", "host": peer, "members": {vid: peer}, "meta", "address"}
var lobbies: Dictionary = {}
## address -> ms until which it is shut out.
var shut_out: Dictionary = {}
var banned: Dictionary = {}
var bans_path := ""
var _bans_mtime := 0
var _bans_checked := 0
var _next_lobby := 0
var _lan: PacketPeerUDP
var _lan_at := 0
var _timers_at := -1000
## Tests move the clock instead of waiting.
var time_offset := 0
## The mods folder ("" no server mods; server_main sets it from server.cfg).
var mods_path := ""
var mod_set: ModSet
var _mod_looked := 0
## Players with blobs to send, in the order they asked (the first
## `mods_downloads` are served, round robin).
var _mod_line: Array = []
## Bytes all downloads together may still send now, and when it was filled.
var _mod_budget := 0.0
var _mod_filled := 0
## Counters for logs and tests.
var stats := {"dropped": 0, "cut": 0, "refused": 0, "forwarded": 0, "bytes": 0, "received": 0, "bytes_in": 0, "service_us": 0, "work_us": 0, "mod_bytes": 0, "mod_chunks": 0, "passes": 0, "pass_bad": 0}
## Time ENet's service (receiving, DTLS, sending what was queued) apart from
## the script's own work (stats.service_us / work_us; server_main --stats).
var profile := false
## The last poll's time at work (server_main's stats).
var last_work_us := 0
## This server's id (its signing key, id.key; server_main sets it when the
## server is public or checks passes), "" none.
var server_id := ""
## require_steam: the pass checker (server_pass.gd, its key loaded).
var pass_check: PassCheck
## Lines for the console (server_main prints them; tests read them).
signal logged(line: String)

func _now() -> int:
	return Time.get_ticks_msec() + time_offset

## `own` is the server's identity for DTLS (server_identity.gd); with
## `encrypt` on and none given a temporary one is made (tests; server_main
## always passes the one kept beside server.cfg).
func start(with: Config, own: Dictionary = {}) -> Error:
	config = with
	connection = ENetConnection.new()
	# A few seats over max_players, so a player past the limit can still be
	# told the server is full before it is let go.
	var error := connection.create_host_bound(config.bind, config.port, config.max_players + 8, Proto.CHANNELS)
	if error != OK:
		connection = null
		return error
	identity = {}
	if config.encrypt:
		identity = own if own.has("key") and own.has("cert") else Identity.make()
		error = connection.dtls_server_setup(TLSOptions.server(identity.key, identity.cert))
		if error != OK:
			connection.destroy()
			connection = null
			return error
	connection.compress(Proto.COMPRESSION)
	_next_lobby = randi_range(1000, 9000)
	if config.lan_broadcast:
		_lan = PacketPeerUDP.new()
		_lan.set_broadcast_enabled(true)
		if _lan.set_dest_address("255.255.255.255", Proto.LAN_PORT) != OK:
			_lan = null
	_log("listening on %s:%d, at most %d lobbies and %d players, %s" % [config.bind, config.port, config.max_lobbies, config.max_players, "encrypted" if config.encrypt else "NOT encrypted"])
	_load_mods()
	return OK

func stop() -> void:
	if connection == null:
		return
	for peer: ENetPacketPeer in conns.keys():
		peer.peer_disconnect_now()
	conns.clear()
	lobbies.clear()
	_mod_line.clear()
	connection.destroy()
	connection = null
	if _lan != null:
		_lan.close()
		_lan = null

## Everything waiting, forwarded; returns how many ENet events there were
## (server_main sleeps a little only when there were none).
func poll() -> int:
	if connection == null:
		return 0
	var work_from := Time.get_ticks_usec()
	var events := 0
	for i in range(4096):
		var event: Array
		if profile:
			var before := Time.get_ticks_usec()
			event = connection.service(0)
			stats.service_us += Time.get_ticks_usec() - before
		else:
			event = connection.service(0)
		var now := _now()
		var kind: int = event[0]
		if kind == ENetConnection.EVENT_NONE:
			break
		events += 1
		var peer: ENetPacketPeer = event[1]
		match kind:
			ENetConnection.EVENT_CONNECT:
				_on_connect(peer, now)
			ENetConnection.EVENT_DISCONNECT:
				_on_disconnect(peer)
			ENetConnection.EVENT_RECEIVE:
				var bytes := peer.get_packet()
				stats.received += 1
				stats.bytes_in += bytes.size()
				if conns.has(peer):
					_on_receive(peer, int(event[3]), bytes, now)
			ENetConnection.EVENT_ERROR:
				_log("enet error")
				break
	if not _mod_line.is_empty():
		_serve_mods(_now())
	var now := _now()
	# The timers (hello deadlines, shut-outs, LAN, bans) ten times a second,
	# not on every poll: a busy server polls thousands of times a second.
	if now - _timers_at >= 100 or now < _timers_at:
		_timers_at = now
		_sweep(now)
		_announce(now)
		_reload_bans(now)
		_look_at_mods(now)
	last_work_us = Time.get_ticks_usec() - work_from
	if profile:
		stats.work_us += last_work_us
	return events

# ------------------------------------------------------------ connections

func _record(peer: ENetPacketPeer, now: int) -> Dictionary:
	return {
		"peer": peer, "address": peer.get_remote_address(), "since": now,
		"hello": false, "name": "", "lobby": 0, "vid": 0,
		"bytes": float(config.kb_per_second) * 2048.0, "packets": PACKET_RATE, "control": CONTROL_BURST,
		"at": now, "strikes": 0, "leaving": false,
		"mod_queue": [], "mod_budget": 0.0, "mod_at": now,
		"passed": false, "steam": 0,
	}

func _on_connect(peer: ENetPacketPeer, now: int) -> void:
	var address := peer.get_remote_address()
	if banned.has(address) or int(shut_out.get(address, 0)) > now:
		stats.refused += 1
		_refuse(peer, Proto.ERR_BANNED)
		return
	var same := 0
	for record: Dictionary in conns.values():
		if record.address == address:
			same += 1
	if same >= config.connections_per_address:
		stats.refused += 1
		_refuse(peer, Proto.ERR_TOO_MANY)
		return
	if conns.size() >= config.max_players:
		stats.refused += 1
		_refuse(peer, Proto.ERR_FULL)
		return
	conns[peer] = _record(peer, now)

## Says why and lets the connection go once that has left.
func _refuse(peer: ENetPacketPeer, code: String) -> void:
	_send_control(peer, {"op": "error", "code": code, "fatal": true})
	peer.peer_disconnect_later()

func _cut(peer: ENetPacketPeer, code: String, shut := false) -> void:
	var record: Dictionary = conns.get(peer, {})
	if record.is_empty() or record.leaving:
		return
	record.leaving = true
	stats.cut += 1
	_mod_line.erase(peer)
	if shut:
		shut_out[record.address] = _now() + SHUT_OUT_MS
	_leave_lobby(peer, "")
	_log("cut %s (%s)" % [record.address, code])
	_refuse(peer, code)

func _on_disconnect(peer: ENetPacketPeer) -> void:
	if not conns.has(peer):
		return
	_leave_lobby(peer, "")
	_mod_line.erase(peer)
	conns.erase(peer)

func _sweep(now: int) -> void:
	for peer: ENetPacketPeer in conns.keys():
		var record: Dictionary = conns[peer]
		if not record.hello and not record.leaving and now - int(record.since) > HELLO_WAIT_MS:
			_cut(peer, Proto.ERR_BAD)
		elif config.require_steam and record.hello and not record.passed and not record.leaving and now - int(record.since) > PASS_WAIT_MS:
			_cut(peer, Proto.ERR_STEAM)
	for address: String in shut_out.keys():
		if int(shut_out[address]) <= now:
			shut_out.erase(address)

# ------------------------------------------------------------ receiving

func _refill(record: Dictionary, now: int) -> void:
	var seconds := maxf(0.0, float(now - int(record.at)) / 1000.0)
	record.at = now
	var byte_rate := float(config.kb_per_second) * 1024.0
	record.bytes = minf(byte_rate * 2.0, float(record.bytes) + byte_rate * seconds)
	record.packets = minf(PACKET_RATE * 2.0, float(record.packets) + PACKET_RATE * seconds)
	record.control = minf(CONTROL_BURST, float(record.control) + CONTROL_RATE * seconds)

func _on_receive(peer: ENetPacketPeer, channel: int, bytes: PackedByteArray, now: int) -> void:
	var record: Dictionary = conns[peer]
	if record.leaving:
		return
	_refill(record, now)
	if channel == Proto.CONTROL:
		record.control = float(record.control) - 1.0
		if float(record.control) < 0.0:
			_cut(peer, Proto.ERR_SLOW, true)
			return
		var message := Proto.unpack_control(bytes)
		if message.is_empty():
			_cut(peer, Proto.ERR_BAD)
			return
		_on_control(peer, record, message)
		return
	# (nothing comes from a game on the mod channel: dropped with the rest)
	if channel < 1 or channel > Proto.GAME_CHANNELS or not record.hello or int(record.lobby) == 0:
		return
	record.bytes = float(record.bytes) - bytes.size()
	record.packets = float(record.packets) - 1.0
	if float(record.bytes) < 0.0 or float(record.packets) < 0.0:
		stats.dropped += 1
		record.strikes = int(record.strikes) + 1
		if int(record.strikes) > strikes_out:
			_cut(peer, Proto.ERR_SLOW, true)
		return
	# The packet goes on as it came with the target in its header turned
	# into the sender's id: no copy and nothing made, as this runs for every
	# packet (RelayProtocol.unpack_game's checks, in place).
	if bytes.size() < Proto.HEADER or bytes.size() > Proto.MAX_GAME + Proto.HEADER or bytes[0] > Proto.MODE_RELIABLE:
		_cut(peer, Proto.ERR_BAD)
		return
	var target := bytes.decode_s32(1)
	var from := int(record.vid)
	bytes.encode_s32(1, from)
	_forward(record, channel, int(bytes[0]), from, target, bytes)

func _forward(record: Dictionary, channel: int, mode: int, from: int, target: int, out: PackedByteArray) -> void:
	var lobby: Dictionary = lobbies.get(int(record.lobby), {})
	if lobby.is_empty():
		return
	var members: Dictionary = lobby.members
	var flags := Proto.flags_for(mode)
	var sent := 0
	for vid: int in members:
		if vid == from or (target > 0 and vid != target) or (target < 0 and vid == -target):
			continue
		var to: ENetPacketPeer = members[vid]
		if to.get_state() != ENetPacketPeer.STATE_CONNECTED:
			continue
		to.send(channel, out, flags)
		sent += 1
	stats.forwarded += sent
	stats.bytes += sent * out.size()

# ------------------------------------------------------------ control

func _send_control(peer: ENetPacketPeer, message: Dictionary) -> void:
	# A peer that has just gone (two leaving at once) takes nothing more.
	if peer.get_state() != ENetPacketPeer.STATE_CONNECTED:
		return
	peer.send(Proto.CONTROL, Proto.pack_control(message), ENetPacketPeer.FLAG_RELIABLE)

func _error(peer: ENetPacketPeer, code: String, about := "") -> void:
	_send_control(peer, {"op": "error", "code": code, "about": about})

func _on_control(peer: ENetPacketPeer, record: Dictionary, message: Dictionary) -> void:
	var op: String = message.op
	if not record.hello:
		if op != "hello":
			_cut(peer, Proto.ERR_BAD)
			return
		if int(message.get("version", 0)) != Proto.VERSION:
			stats.refused += 1
			record.leaving = true
			_refuse(peer, Proto.ERR_PROTOCOL)
			return
		record.hello = true
		record.name = Proto.clean_text(message.get("name", ""), Proto.NAME_MOST)
		var info := config.public_info()
		info["op"] = "welcome"
		info["version"] = Proto.VERSION
		# The certificate the game pins (over DTLS already: a game on its
		# first visit keeps it, later visits accept only it).
		if config.encrypt:
			info["cert"] = str(identity.get("pem", ""))
		if mod_set != null and not mod_set.mods.is_empty():
			info["mods"] = mod_set.summary()
		if server_id != "":
			info["id"] = server_id
		# require_steam: nothing but the pass (and pings) until it is good.
		info["steam"] = config.require_steam
		_send_control(peer, info)
		return
	if config.require_steam and not record.passed:
		match op:
			"pass":
				_take_pass(peer, record, message)
			"ping":
				_send_control(peer, {"op": "pong", "t": int(message.get("t", 0))})
			_:
				_error(peer, Proto.ERR_STEAM, op.left(16))
		return
	match op:
		"list":
			_send_control(peer, {"op": "lobbies", "items": _listing()})
		"create":
			_create(peer, record, message)
		"join":
			_join(peer, record, message)
		"leave":
			_leave_lobby(peer, "")
		"kick":
			_kick(peer, record, message)
		"update":
			var lobby: Dictionary = lobbies.get(int(record.lobby), {})
			if not lobby.is_empty() and lobby.host == peer:
				lobby.meta = Proto.clean_meta(message.get("meta", {}))
		"ping":
			_send_control(peer, {"op": "pong", "t": int(message.get("t", 0))})
		"mod_get":
			_mod_get(peer, record, message)
		"mod_stop":
			(record.mod_queue as Array).clear()
			_mod_line.erase(peer)
		_:
			_error(peer, Proto.ERR_BAD, op.left(16))

## A pass (server_pass.gd): good -> "passed"; anything else cuts the
## connection (the game asks the pass service again next time).
func _take_pass(peer: ENetPacketPeer, record: Dictionary, message: Dictionary) -> void:
	var good := pass_check.check(message.get("pass"), int(Time.get_unix_time_from_system()) + time_offset / 1000) if pass_check != null else {}
	if good.is_empty():
		stats.pass_bad += 1
		_cut(peer, Proto.ERR_PASS)
		return
	record.passed = true
	record.steam = int(good.sid)
	stats.passes += 1
	_send_control(peer, {"op": "passed", "ed": str(good.ed)})

func _listing() -> Array:
	var items := []
	for lobby: Dictionary in lobbies.values():
		if items.size() >= LIST_MOST:
			break
		var host_record: Dictionary = conns.get(lobby.host, {})
		items.append({
			"id": lobby.id, "name": lobby.name, "players": lobby.members.size(), "size": lobby.size,
			"locked": not str(lobby.password).is_empty(), "host": str(host_record.get("name", "")), "meta": lobby.meta,
		})
	return items

func _create(peer: ENetPacketPeer, record: Dictionary, message: Dictionary) -> void:
	if int(record.lobby) != 0:
		_error(peer, Proto.ERR_BAD, "create")
		return
	if lobbies.size() >= config.max_lobbies:
		_error(peer, Proto.ERR_LOBBIES_FULL)
		return
	var mine := 0
	for lobby: Dictionary in lobbies.values():
		if lobby.address == record.address:
			mine += 1
	if mine >= config.lobbies_per_address:
		_error(peer, Proto.ERR_TOO_MANY)
		return
	var name := Proto.clean_text(message.get("name", ""), Proto.LOBBY_NAME_MOST)
	if name.is_empty():
		name = str(record.name) if str(record.name) != "" else "Lobby"
	var size := clampi(int(message.get("size", config.lobby_size)) if message.get("size") is int else config.lobby_size, 2, config.lobby_size)
	_next_lobby += 1
	var lobby := {
		"id": _next_lobby, "name": name, "password": Proto.clean_text(message.get("password", ""), Proto.PASSWORD_MOST),
		"size": size, "host": peer, "members": {1: peer}, "meta": Proto.clean_meta(message.get("meta", {})), "address": record.address,
	}
	lobbies[lobby.id] = lobby
	record.lobby = lobby.id
	record.vid = 1
	_send_control(peer, {"op": "joined", "lobby": lobby.id, "you": 1, "host": true, "size": size})
	_log("lobby %d opened by %s (%d open)" % [lobby.id, record.address, lobbies.size()])

func _join(peer: ENetPacketPeer, record: Dictionary, message: Dictionary) -> void:
	if int(record.lobby) != 0:
		_error(peer, Proto.ERR_BAD, "join")
		return
	var lobby: Dictionary = lobbies.get(int(message.get("lobby", 0)) if message.get("lobby") is int else 0, {})
	if lobby.is_empty():
		_error(peer, Proto.ERR_NO_LOBBY)
		return
	if lobby.members.size() >= int(lobby.size):
		_error(peer, Proto.ERR_LOBBY_FULL)
		return
	if str(lobby.password) != "" and Proto.clean_text(message.get("password", ""), Proto.PASSWORD_MOST) != str(lobby.password):
		_error(peer, Proto.ERR_PASSWORD)
		return
	var vid := 0
	while vid < 2 or lobby.members.has(vid):
		vid = randi_range(2, 0x7FFFFFFF)
	lobby.members[vid] = peer
	record.lobby = lobby.id
	record.vid = vid
	_send_control(peer, {"op": "joined", "lobby": lobby.id, "you": vid, "host": false, "size": lobby.size})
	_send_control(lobby.host, {"op": "peer_in", "id": vid})

func _kick(peer: ENetPacketPeer, record: Dictionary, message: Dictionary) -> void:
	var lobby: Dictionary = lobbies.get(int(record.lobby), {})
	if lobby.is_empty() or lobby.host != peer:
		return
	var vid := int(message.get("id", 0)) if message.get("id") is int else 0
	if vid <= 1 or not lobby.members.has(vid):
		return
	_leave_lobby(lobby.members[vid], Proto.ERR_KICKED)

## Takes the peer out of its lobby. The host leaving closes the lobby: the
## game cannot go on without it. `code` "" for a peer that left itself.
func _leave_lobby(peer: ENetPacketPeer, code: String) -> void:
	var record: Dictionary = conns.get(peer, {})
	if record.is_empty() or int(record.lobby) == 0:
		return
	var lobby: Dictionary = lobbies.get(int(record.lobby), {})
	record.lobby = 0
	var vid := int(record.vid)
	record.vid = 0
	if lobby.is_empty():
		return
	if lobby.host == peer:
		lobbies.erase(lobby.id)
		for other_vid: int in lobby.members.keys():
			var other: ENetPacketPeer = lobby.members[other_vid]
			if other == peer:
				continue
			var other_record: Dictionary = conns.get(other, {})
			if not other_record.is_empty():
				other_record.lobby = 0
				other_record.vid = 0
			_send_control(other, {"op": "closed", "code": Proto.ERR_HOST_LEFT})
		_log("lobby %d closed (%d open)" % [lobby.id, lobbies.size()])
		return
	lobby.members.erase(vid)
	if code != "":
		_send_control(peer, {"op": "closed", "code": code})
	_send_control(lobby.host, {"op": "peer_out", "id": vid})

# ------------------------------------------------------------ mods

func _load_mods() -> void:
	mod_set = null
	if mods_path == "" or config.mods_max == 0:
		return
	if not DirAccess.dir_exists_absolute(mods_path):
		DirAccess.make_dir_recursive_absolute(mods_path)
	var built := ModSet.new()
	built.folder = mods_path
	built.max_mods = config.mods_max
	built.max_bytes = config.mods_max_mb << 20
	built.build()
	mod_set = built
	for line in built.lines:
		_log(line)
	var names := PackedStringArray()
	for mod: Dictionary in built.mods:
		names.append("%s %s" % [mod.id, mod.version])
	_log("mods: serving %d (%.1f MB) from %s%s" % [built.mods.size(), built.total / 1048576.0, mods_path, (": " + ", ".join(names)) if not names.is_empty() else ""])

## The folder changed: read again. A player half way through the old set
## is told its blobs are gone (it asks the player to connect again).
func _look_at_mods(now: int) -> void:
	if mod_set == null or now - _mod_looked < MOD_LOOK_MS:
		return
	_mod_looked = now
	if mod_set.look() == mod_set.signature:
		return
	var before := mod_set.hash
	_load_mods()
	if mod_set.hash == before:
		return
	for peer: ENetPacketPeer in _mod_line.duplicate():
		var record: Dictionary = conns.get(peer, {})
		if not record.is_empty():
			(record.mod_queue as Array).clear()
			_error(peer, Proto.ERR_MOD_GONE)
	_mod_line.clear()

## {"op": "mod_get", "files": [[sha, from], ...]}: blobs of the current set
## only, from a byte inside them; at most MOD_GET_MOST waiting.
func _mod_get(peer: ENetPacketPeer, record: Dictionary, message: Dictionary) -> void:
	var wanted: Variant = message.get("files")
	if mod_set == null or not wanted is Array or (wanted as Array).size() > Proto.MOD_GET_MOST:
		_error(peer, Proto.ERR_BAD, "mod_get")
		return
	var queue: Array = record.mod_queue
	for entry: Variant in wanted:
		if not entry is Array or (entry as Array).size() != 2 or not entry[0] is String or not entry[1] is int:
			_error(peer, Proto.ERR_BAD, "mod_get")
			return
		var bytes: Variant = mod_set.files.get(entry[0])
		if bytes == null:
			_error(peer, Proto.ERR_MOD_GONE)
			return
		if int(entry[1]) < 0 or int(entry[1]) >= (bytes as PackedByteArray).size():
			_error(peer, Proto.ERR_BAD, "mod_get")
			return
		if queue.size() >= Proto.MOD_GET_MOST:
			_error(peer, Proto.ERR_BAD, "mod_get")
			return
		queue.append([entry[0], int(entry[1])])
	if not queue.is_empty() and not peer in _mod_line:
		if _mod_line.is_empty():
			_mod_filled = _now()
		_mod_line.append(peer)

## Sends what the budgets allow: the first `mods_downloads` players in line
## a chunk each in turn, while each one's own budget and the shared one last.
func _serve_mods(now: int) -> void:
	var total_rate := float(config.mods_total_kb_per_second) * 1024.0
	_mod_budget = minf(maxf(total_rate * 0.1, Proto.MOD_CHUNK), _mod_budget + total_rate * maxf(0.0, now - _mod_filled) / 1000.0)
	_mod_filled = now
	var rate := float(config.mods_kb_per_second) * 1024.0
	var serving: Array = []
	for peer: ENetPacketPeer in _mod_line:
		if serving.size() >= config.mods_downloads:
			break
		var record: Dictionary = conns.get(peer, {})
		if record.is_empty() or peer.get_state() != ENetPacketPeer.STATE_CONNECTED:
			continue
		record.mod_budget = minf(maxf(rate * 0.1, Proto.MOD_CHUNK), float(record.mod_budget) + rate * maxf(0.0, now - int(record.mod_at)) / 1000.0)
		record.mod_at = now
		serving.append(peer)
	var sent := true
	while sent and _mod_budget > 0.0:
		sent = false
		for peer: ENetPacketPeer in serving:
			var record: Dictionary = conns.get(peer, {})
			var queue: Array = record.get("mod_queue", [])
			if queue.is_empty() or float(record.mod_budget) <= 0.0 or _mod_budget <= 0.0:
				continue
			var head: Array = queue[0]
			var bytes: PackedByteArray = mod_set.files.get(head[0], PackedByteArray())
			var from := int(head[1])
			var piece := bytes.slice(from, mini(from + Proto.MOD_CHUNK, bytes.size()))
			if piece.is_empty():
				queue.pop_front()
				continue
			peer.send(Proto.MOD_CHANNEL, Proto.pack_chunk(str(head[0]), from, piece), ENetPacketPeer.FLAG_RELIABLE)
			record.mod_budget = float(record.mod_budget) - piece.size()
			_mod_budget -= piece.size()
			stats.mod_bytes += piece.size()
			stats.mod_chunks += 1
			sent = true
			if from + piece.size() >= bytes.size():
				queue.pop_front()
			else:
				head[1] = from + piece.size()
	for peer: ENetPacketPeer in _mod_line.duplicate():
		var record: Dictionary = conns.get(peer, {})
		if record.is_empty() or (record.mod_queue as Array).is_empty():
			_mod_line.erase(peer)

# ------------------------------------------------------------ LAN and bans

func _announce(now: int) -> void:
	if _lan == null or now - _lan_at < LAN_EVERY_MS:
		return
	_lan_at = now
	var players := 0
	for record: Dictionary in conns.values():
		if record.hello:
			players += 1
	_lan.put_packet(var_to_bytes({"gs": Proto.VERSION, "name": config.name, "color": config.name_color, "port": config.port, "players": players, "lobbies": lobbies.size(), "max_lobbies": config.max_lobbies, "tls": config.encrypt}))

## bans.cfg next to server.cfg: [bans] addresses = ["1.2.3.4", ...].
## Read again when it changes (checked every 10 s), so a ban needs no restart.
func _reload_bans(now: int) -> void:
	if bans_path.is_empty() or now - _bans_checked < 10000:
		return
	_bans_checked = now
	if not FileAccess.file_exists(bans_path):
		banned.clear()
		return
	var mtime := FileAccess.get_modified_time(bans_path)
	if mtime == _bans_mtime:
		return
	_bans_mtime = mtime
	var file := ConfigFile.new()
	if file.load(bans_path) != OK:
		_log("cannot read %s" % bans_path)
		return
	banned.clear()
	var list: Variant = file.get_value("bans", "addresses", [])
	if list is Array:
		for address: Variant in list:
			if address is String:
				banned[(address as String).strip_edges()] = true
	for peer: ENetPacketPeer in conns.keys():
		if banned.has(conns[peer].address):
			_cut(peer, Proto.ERR_BANNED)
	_log("%d banned addresses" % banned.size())

func _log(line: String) -> void:
	logged.emit(line)
