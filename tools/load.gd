extends SceneTree
## Load test for a running relay server: N lobbies of four (a host and three
## guests) as raw ENet clients, each its own connection (and its own DTLS
## session unless --plain), sending what a co-op run sends:
##   host -> everyone  15 snapshots a second, cut into chunks of at most
##                     ~1.1 KB (unreliable ordered), sized so every guest
##                     receives 20 KB/s (--worst: 80 KB/s, AGENTS.md's co-op
##                     targets: a quiet room and the whole map awake)
##   host -> everyone  ~4 reliable events a second (120 bytes)
##   guest -> host     15 inputs a second (48 bytes, unreliable)
## Payloads are random bytes (the game's own packets are already compressed).
## Every payload carries its send time, and all four players of a lobby live
## in this process, so the time through the relay is read on one clock.
##
##   godot --headless --path open_server -s tools/load.gd -- --lobbies=50 [--worst] [--plain]
##       [--address=127.0.0.1] [--port=24690] [--seconds=20] [--warmup=3] [--tag=a]
##       [--start-at=<unix time>]   (several processes: connect, then all send at once)
##
## The server needs limits that let one address in many times (every fake
## player comes from this machine): connections_per_address,
## lobbies_per_address, max_players and max_lobbies above 4N.
## Prints one line `RESULT {json}`: players connected, packets sent and
## received each way in the measured window, lost (sent to a guest and never
## seen), one-way time host -> guest and guest -> host (p50 / p95 / p99 / max,
## ms, through the relay and both ends' polling), and this process's own
## loop time (when that is long, the numbers are the generator's, not the
## server's). Several processes with different --tag can load one server.
## "MEASURE begin" / "MEASURE end" are printed when the window opens and
## closes, for a script sampling the server's CPU at the same time.

const Proto = preload("../relay_protocol.gd")

const HZ := 15
const PER_GUEST := 20480
const PER_GUEST_WORST := 81920
const CHUNK_MOST := 1100
const EVENT_EVERY := 4          # ticks between reliable events
const EVENT_SIZE := 120
const INPUT_SIZE := 48
const STAMP := 17               # kind u8, lobby u32, seq u32, time u64
const KIND_SNAP := 0
const KIND_EVENT := 1
const KIND_INPUT := 2

var address := "127.0.0.1"
var port := Proto.PORT
var lobby_count := 10
var seconds := 20.0
var warmup := 3.0
var worst := false
var plain := false
var tag := "a"
var connect_per_loop := 8
## Unix time to start sending at (several processes: all connected first,
## then all at once); 0 starts as soon as this one is seated.
var start_at := 0.0
## A client not welcomed this long after it opened is opened again (a DTLS
## handshake lost in a crowd of them; the game gives up and retries too).
const RETRY_MS := 10000

## Clients: {"c": ENetConnection, "p": ENetPacketPeer, "linked", "welcomed",
## "lobby": index, "host": bool, "vid", "joined"}
var clients: Array = []
## Lobbies: {"host": client, "guests": [client], "id", "tick_at", "seq", "input_at": [usec]}
var lobbies: Array = []
var chunk_sizes: Array = []
var filler := PackedByteArray()

var window_from := 0
var window_to := 0
var sent := {"down": 0, "up": 0, "events": 0}
var got := {"down": 0, "up": 0, "events": 0}
var down_us := PackedInt32Array()
var up_us := PackedInt32Array()
var loop_us := PackedInt32Array()
var problems := {}

func _initialize() -> void:
	for arg in OS.get_cmdline_user_args():
		var key := arg.trim_prefix("--").get_slice("=", 0)
		var value := arg.get_slice("=", 1) if arg.contains("=") else ""
		match key:
			"address": address = value
			"port": port = value.to_int()
			"lobbies": lobby_count = maxi(1, value.to_int())
			"seconds": seconds = maxf(1.0, value.to_float())
			"warmup": warmup = maxf(0.0, value.to_float())
			"worst": worst = true
			"plain": plain = true
			"tag": tag = value
			"start-at": start_at = value.to_float()
	var per_tick := (PER_GUEST_WORST if worst else PER_GUEST) / HZ
	var chunks := ceili(float(per_tick) / CHUNK_MOST)
	for i in range(chunks):
		chunk_sizes.append(maxi(STAMP, per_tick / chunks))
	filler.resize(CHUNK_MOST + 64)
	for i in range(filler.size()):
		filler[i] = randi() % 256
	call_deferred("run")

func say(problem: String) -> void:
	problems[problem] = int(problems.get(problem, 0)) + 1

# ------------------------------------------------------------ clients

func new_client(lobby: int, is_host: bool) -> Dictionary:
	var one := {"c": null, "p": null, "opened": 0, "retries": 0, "linked": false, "welcomed": false, "lobby": lobby, "host": is_host, "vid": 0, "joined": false, "peers": 0, "gone": false}
	clients.append(one)
	return one

func open(one: Dictionary) -> void:
	var connection := ENetConnection.new()
	connection.create_host(1, Proto.CHANNELS)
	connection.compress(Proto.COMPRESSION)
	if not plain:
		connection.dtls_client_setup(Proto.TLS_HOST, TLSOptions.client_unsafe())
	one.c = connection
	one.p = connection.connect_to_host(address, port, Proto.CHANNELS)
	one.opened = Time.get_ticks_msec()
	one.gone = false

## Opens again whoever has waited past RETRY_MS for a welcome.
func retry_slow() -> void:
	var now := Time.get_ticks_msec()
	for one: Dictionary in clients:
		if one.c != null and not one.welcomed and now - int(one.opened) > RETRY_MS:
			(one.c as ENetConnection).destroy()
			one.retries = int(one.retries) + 1
			say("retried")
			open(one)

func control(one: Dictionary, message: Dictionary) -> void:
	(one.p as ENetPacketPeer).send(Proto.CONTROL, Proto.pack_control(message), ENetPacketPeer.FLAG_RELIABLE)

## Reads everything waiting on one client.
func pump(one: Dictionary, now: int) -> void:
	var connection: ENetConnection = one.c
	if connection == null or one.gone:
		return
	for i in range(256):
		var event: Array = connection.service(0)
		var kind: int = event[0]
		if kind == ENetConnection.EVENT_NONE:
			return
		if kind == ENetConnection.EVENT_CONNECT:
			one.linked = true
			control(one, {"op": "hello", "version": Proto.VERSION, "name": "%s%d" % [tag, clients.find(one)]})
		elif kind == ENetConnection.EVENT_DISCONNECT or kind == ENetConnection.EVENT_ERROR:
			one.gone = true
			say("disconnected")
			return
		elif kind == ENetConnection.EVENT_RECEIVE:
			var bytes := (event[1] as ENetPacketPeer).get_packet()
			if int(event[3]) == Proto.CONTROL:
				on_control(one, Proto.unpack_control(bytes))
			else:
				on_game(one, bytes, now)

func on_control(one: Dictionary, message: Dictionary) -> void:
	match str(message.get("op", "")):
		"welcome":
			one.welcomed = true
		"joined":
			one.joined = true
			one.vid = int(message.get("you", 0))
			if one.host:
				lobbies[one.lobby].id = int(message.get("lobby", 0))
		"peer_in":
			one.peers += 1
		"error", "closed":
			say("server: %s" % str(message.get("code", "")))

## A game packet: header (5) then the stamp.
func on_game(one: Dictionary, bytes: PackedByteArray, now: int) -> void:
	if bytes.size() < Proto.HEADER + STAMP:
		say("short packet")
		return
	var kind := bytes[Proto.HEADER]
	var at := bytes.decode_s64(Proto.HEADER + 9)
	if at < window_from or at > window_to:
		return
	var took := now - at
	match kind:
		KIND_SNAP:
			got.down += 1
			down_us.append(took)
		KIND_EVENT:
			got.events += 1
		KIND_INPUT:
			got.up += 1
			up_us.append(took)

func send_game(one: Dictionary, mode: int, target: int, kind: int, lobby: int, seq: int, size: int, now: int) -> void:
	var payload := filler.slice(0, size)
	payload[0] = kind
	payload.encode_u32(1, lobby)
	payload.encode_u32(5, seq)
	payload.encode_s64(9, now)
	var channel := Proto.enet_channel(1 if kind == KIND_INPUT else 0)
	(one.p as ENetPacketPeer).send(channel, Proto.pack_game(mode, target, payload), Proto.flags_for(mode))

# ------------------------------------------------------------ run

func pump_all() -> void:
	var now := Time.get_ticks_usec()
	for one: Dictionary in clients:
		pump(one, now)

## Pumps until `done` or `ms` pass; false on timeout.
func wait_for(done: Callable, ms: int) -> bool:
	var until := Time.get_ticks_msec() + ms
	while Time.get_ticks_msec() < until:
		pump_all()
		if done.call():
			return true
		OS.delay_usec(500)
	return false

func run() -> void:
	for i in range(lobby_count):
		var lobby := {"host": new_client(i, true), "guests": [], "id": 0, "tick_at": 0, "seq": 0, "input_at": []}
		for g in range(3):
			lobby.guests.append(new_client(i, false))
		lobbies.append(lobby)
	# Connect a few at a time (a crowd arriving, not one burst of handshakes).
	var t0 := Time.get_ticks_msec()
	for i in range(0, clients.size(), connect_per_loop):
		for j in range(i, mini(i + connect_per_loop, clients.size())):
			open(clients[j])
		for k in range(4):
			pump_all()
			OS.delay_usec(500)
	var welcomed := wait_for(func():
		retry_slow()
		return clients.all(func(one): return one.welcomed), 90000)
	var connect_ms := Time.get_ticks_msec() - t0
	if not welcomed:
		return finish({"error": "not all welcomed", "connect_ms": connect_ms})
	for lobby: Dictionary in lobbies:
		control(lobby.host, {"op": "create", "name": "%s-%d" % [tag, int(lobby.host.lobby)]})
	if not wait_for(func(): return lobbies.all(func(l): return int(l.id) > 0), 30000):
		return finish({"error": "lobbies not opened", "connect_ms": connect_ms})
	for lobby: Dictionary in lobbies:
		for guest: Dictionary in lobby.guests:
			control(guest, {"op": "join", "lobby": int(lobby.id)})
	if not wait_for(func(): return lobbies.all(func(l): return int(l.host.peers) >= 3), 30000):
		return finish({"error": "guests not seated", "connect_ms": connect_ms})
	var setup_ms := Time.get_ticks_msec() - t0
	if start_at > 0.0:
		if Time.get_unix_time_from_system() > start_at:
			say("seated after the common start")
		wait_for(func(): return Time.get_unix_time_from_system() >= start_at, 600000)
	traffic()
	finish({"connect_ms": connect_ms, "setup_ms": setup_ms})

func traffic() -> void:
	var period := 1000000 / HZ
	var start := Time.get_ticks_usec()
	window_from = start + int(warmup * 1000000.0)
	window_to = window_from + int(seconds * 1000000.0)
	var stop_at := window_to + 100000
	for lobby: Dictionary in lobbies:
		lobby.tick_at = start + randi() % period
		for guest in lobby.guests:
			lobby.input_at.append(start + randi() % period)
	var said_begin := false
	var said_end := false
	while true:
		var now := Time.get_ticks_usec()
		if now > stop_at:
			break
		var counted := now >= window_from and now <= window_to
		# Marks for whoever samples the server's CPU alongside.
		if counted and not said_begin:
			said_begin = true
			print("MEASURE begin")
		if now > window_to and not said_end:
			said_end = true
			print("MEASURE end")
		for lobby: Dictionary in lobbies:
			if now >= int(lobby.tick_at):
				lobby.tick_at = int(lobby.tick_at) + period
				lobby.seq = int(lobby.seq) + 1
				var guests := 0
				for guest: Dictionary in lobby.guests:
					if not guest.gone:
						guests += 1
				for size: int in chunk_sizes:
					send_game(lobby.host, Proto.MODE_ORDERED, 0, KIND_SNAP, int(lobby.host.lobby), int(lobby.seq), size, now)
					if counted:
						sent.down += guests
				if int(lobby.seq) % EVENT_EVERY == 0:
					send_game(lobby.host, Proto.MODE_RELIABLE, 0, KIND_EVENT, int(lobby.host.lobby), int(lobby.seq), EVENT_SIZE, now)
					if counted:
						sent.events += guests
			var inputs: Array = lobby.input_at
			for g in range(inputs.size()):
				if now >= int(inputs[g]):
					inputs[g] = int(inputs[g]) + period
					send_game(lobby.guests[g], Proto.MODE_UNRELIABLE, 1, KIND_INPUT, int(lobby.host.lobby), 0, INPUT_SIZE, now)
					if counted:
						sent.up += 1
		for one: Dictionary in clients:
			pump(one, Time.get_ticks_usec())
		# No nap (a nap is a millisecond or more on Windows): the loop's whole
		# round is what a packet may wait here, and it should stay small.
		if counted:
			loop_us.append(Time.get_ticks_usec() - now)
	# What is still on its way.
	var drain_until := Time.get_ticks_msec() + 1000
	while Time.get_ticks_msec() < drain_until:
		pump_all()
		OS.delay_usec(500)

static func pct(samples: PackedInt32Array, p: float) -> float:
	if samples.is_empty():
		return -1.0
	var i := clampi(int(round(p * (samples.size() - 1))), 0, samples.size() - 1)
	return snappedf(samples[i] / 1000.0, 0.01)

func shape(samples: PackedInt32Array) -> Dictionary:
	samples.sort()
	return {"n": samples.size(), "p50": pct(samples, 0.5), "p95": pct(samples, 0.95), "p99": pct(samples, 0.99), "max": pct(samples, 1.0)}

func finish(extra: Dictionary) -> void:
	var linked := 0
	for one: Dictionary in clients:
		if one.welcomed and not one.gone:
			linked += 1
	var result := {
		"tag": tag, "lobbies": lobby_count, "worst": worst, "plain": plain, "players": linked, "seconds": seconds,
		"sent": sent, "got": got,
		"lost_down": maxi(0, int(sent.down) - int(got.down)), "lost_up": maxi(0, int(sent.up) - int(got.up)), "lost_events": maxi(0, int(sent.events) - int(got.events)),
		"guest_kbps": snappedf(float(got.down) / maxf(1.0, lobby_count * 3) / seconds * (float((PER_GUEST_WORST if worst else PER_GUEST) / HZ) / chunk_sizes.size()) / 1024.0, 0.1),
		"down_ms": shape(down_us), "up_ms": shape(up_us), "loop_ms": shape(loop_us), "problems": problems,
	}
	result.merge(extra)
	print("RESULT ", JSON.stringify(result))
	for one: Dictionary in clients:
		if one.p != null and one.linked and not one.gone:
			(one.p as ENetPacketPeer).peer_disconnect_now()
		if one.c != null:
			(one.c as ENetConnection).flush()
			(one.c as ENetConnection).destroy()
	quit(0)
