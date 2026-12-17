extends SceneTree
## Checks a running server from the outside, the way a game uses it:
##   godot --headless --path open_server -s tools/smoke.gd -- --address=127.0.0.1 --port=24690
## Two clients say hello, one opens a lobby, the other lists and joins it,
## and a packet each way goes through. Prints OK and exits 0, or says what
## failed and exits 1. For people running a server, and for our own checks
## on Linux and in Docker.
##
## Encryption: DTLS by default, taking any certificate and printing the
## fingerprint the server shows (compare it with the one the server printed
## when it started). `--crt=server.crt` accepts only that certificate (what
## a game does on every visit after the first); `--plain` for a server with
## `encrypt = false`.
##
## Mods: a server that hands out mods has its list fetched (as a game does
## first), checked against the sha256 the welcome named and read with the
## game's own checks; the mods it serves are printed.

const Proto = preload("../relay_protocol.gd")

var address := "127.0.0.1"
var port := Proto.PORT
var plain := false
var pinned: X509Certificate

func _initialize() -> void:
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--address="):
			address = arg.get_slice("=", 1)
		elif arg.begins_with("--port="):
			port = arg.get_slice("=", 1).to_int()
		elif arg == "--plain":
			plain = true
		elif arg.begins_with("--crt="):
			pinned = X509Certificate.new()
			if pinned.load(arg.get_slice("=", 1)) != OK:
				printerr("FAILED: cannot read the certificate ", arg.get_slice("=", 1))
				quit(1)
				return
	call_deferred("run")

func client() -> Dictionary:
	var connection := ENetConnection.new()
	connection.create_host(1, Proto.CHANNELS)
	connection.compress(Proto.COMPRESSION)
	if not plain:
		connection.dtls_client_setup(Proto.TLS_HOST, TLSOptions.client(pinned) if pinned != null else TLSOptions.client_unsafe())
	return {"connection": connection, "peer": connection.connect_to_host(address, port, Proto.CHANNELS), "linked": false, "broken": false, "control": [], "game": [], "mod": PackedByteArray()}

func pump(one: Dictionary) -> void:
	for i in range(64):
		var event: Array = one.connection.service(0)
		match int(event[0]):
			ENetConnection.EVENT_NONE:
				return
			ENetConnection.EVENT_CONNECT:
				one.linked = true
			ENetConnection.EVENT_ERROR:
				one.broken = true
				return
			ENetConnection.EVENT_RECEIVE:
				var bytes := (event[1] as ENetPacketPeer).get_packet()
				if int(event[3]) == Proto.CONTROL:
					one.control.append(Proto.unpack_control(bytes))
				elif int(event[3]) == Proto.MOD_CHANNEL:
					var chunk := Proto.unpack_chunk(bytes)
					if not chunk.is_empty() and int(chunk.at) == (one.mod as PackedByteArray).size():
						var got: PackedByteArray = one.mod
						got.append_array(chunk.data)
						one.mod = got
				else:
					one.game.append(Proto.unpack_game(bytes))

func send(one: Dictionary, message: Dictionary) -> void:
	(one.peer as ENetPacketPeer).send(Proto.CONTROL, Proto.pack_control(message), ENetPacketPeer.FLAG_RELIABLE)

## Pumps both until `done` or about 5 seconds.
func wait(clients: Array, done: Callable) -> bool:
	for i in range(500):
		for one: Dictionary in clients:
			pump(one)
		if done.call():
			return true
		await create_timer(0.01).timeout
	return false

func said(one: Dictionary, op: String) -> Dictionary:
	for message: Dictionary in one.control:
		if str(message.get("op", "")) == op:
			return message
	return {}

func fail(why: String) -> void:
	printerr("FAILED: ", why)
	quit(1)

func run() -> void:
	var a := client()
	var b := client()
	if not await wait([a, b], func(): return (a.linked and b.linked) or a.broken or b.broken):
		return fail("no answer from %s:%d (is the server running, is UDP %d open? %s)" % [address, port, port,
			"an unencrypted server needs --plain" if not plain else "an encrypting server needs no --plain"])
	if a.broken or b.broken:
		return fail("the encryption handshake failed: the server's certificate is not the one given with --crt" if pinned != null else "the encryption handshake failed")
	send(a, {"op": "hello", "version": Proto.VERSION, "name": "smoke-a"})
	send(b, {"op": "hello", "version": Proto.VERSION, "name": "smoke-b"})
	if not await wait([a, b], func(): return not said(a, "welcome").is_empty() and not said(b, "welcome").is_empty()):
		return fail("no welcome")
	var welcome := said(a, "welcome")
	print("server: %s" % str(welcome.get("name", "")))
	if plain:
		print("connection: NOT encrypted")
	else:
		var shown := Proto.fingerprint(str(welcome.get("cert", "")))
		print("connection: encrypted (DTLS%s), certificate fingerprint %s" % [", pinned" if pinned != null else "", Proto.short_print(shown, 16) if shown != "" else "missing"])
		if shown == "":
			return fail("the server sent no certificate")
	var mods := Proto.clean_mod_summary(welcome.get("mods"))
	if mods.is_empty():
		print("mods: none")
	else:
		send(a, {"op": "mod_get", "files": [[mods.hash, 0]]})
		if not await wait([a], func(): return (a.mod as PackedByteArray).size() >= int(mods.size) or not said(a, "error").is_empty()):
			return fail("the mod list does not come")
		var list := Proto.clean_mod_list(a.mod) if Proto.sha256(a.mod) == str(mods.hash) else {}
		if list.is_empty():
			return fail("the mod list does not check out")
		var names := PackedStringArray()
		for mod: Dictionary in list.mods:
			names.append("%s %s" % [mod.id, mod.version])
		print("mods: %d, %.1f MB: %s" % [names.size(), int(list.bytes) / 1048576.0, ", ".join(names)])
	send(a, {"op": "create", "name": "smoke"})
	if not await wait([a], func(): return not said(a, "joined").is_empty() or not said(a, "error").is_empty()):
		return fail("cannot open a lobby")
	if said(a, "joined").is_empty():
		return fail("cannot open a lobby: %s" % said(a, "error").get("code", ""))
	var lobby := int(said(a, "joined").lobby)
	send(b, {"op": "join", "lobby": lobby})
	if not await wait([a, b], func(): return not said(b, "joined").is_empty() and not said(a, "peer_in").is_empty()):
		return fail("cannot join the lobby: %s" % said(b, "error").get("code", ""))
	var guest := int(said(b, "joined").you)
	(a.peer as ENetPacketPeer).send(Proto.enet_channel(0), Proto.pack_game(Proto.MODE_RELIABLE, 0, "to guest".to_utf8_buffer()), ENetPacketPeer.FLAG_RELIABLE)
	(b.peer as ENetPacketPeer).send(Proto.enet_channel(1), Proto.pack_game(Proto.MODE_UNRELIABLE, 1, "to host".to_utf8_buffer()), Proto.flags_for(Proto.MODE_UNRELIABLE))
	var through := func():
		return b.game.any(func(p): return not p.is_empty() and int(p.id) == 1 and p.payload.get_string_from_utf8() == "to guest") \
			and a.game.any(func(p): return not p.is_empty() and int(p.id) == guest and p.payload.get_string_from_utf8() == "to host")
	if not await wait([a, b], through):
		return fail("packets do not get through the lobby")
	(a.peer as ENetPacketPeer).peer_disconnect_now()
	(b.peer as ENetPacketPeer).peer_disconnect_now()
	a.connection.flush()
	b.connection.flush()
	print("OK: hello, lobby, join and packets both ways")
	quit(0)
