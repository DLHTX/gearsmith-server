extends Node
## The public server list, the server's side (server.cfg `public`, docs
## 决定三; the list itself is open_server/list_worker). Off by default: a
## server on a LAN never talks to the list.
##
## With `public` on:
## - The server's own signing key, id.key beside server.cfg (RSA 2048, made
##   on first start; `load_or_make`). Its id (Proto.key_id) is the server's
##   name in the list: keep the file, or the server shows up as a new one.
##   The same key names the server in Steam passes (require_steam).
## - Every Proto.LIST_EVERY_S a signed line about the server goes to the
##   list (name, colour, message, players, lobbies, mods, encryption and
##   certificate, protocol, require_steam). The list takes the address the
##   line came from, never one the server says.
## - A tiny TCP listener on the game's port number answers the list's probe
##   (one line: Proto.PROBE_TAG and a nonce in; the nonce signed out), so the
##   list only shows servers really reachable there. At most PROBES_OPEN
##   connections at once, each closed after PROBE_WAIT_MS, at most
##   ANSWERS_PER_S signatures a second; nothing else is read or answered.

const Proto = preload("relay_protocol.gd")

const KEY_FILE := "id.key"
const PROBES_OPEN := 8
const PROBE_WAIT_MS := 3000
const LINE_MOST := 128
const ANSWERS_PER_S := 4.0
## Waits after a refusal before the next try (the list's own limits).
const RETRY_S := 120

## Lines for the console (server_main prints them).
signal logged(line: String)

var config
var relay
var key: CryptoKey
var public_pem := ""
var id := ""
## Tests shorten it.
var every_s := Proto.LIST_EVERY_S
## The list's last answer: {"status", "error", "detail"} (tests read it).
var last: Dictionary = {}
## Announcements sent and listed (tests read them).
var sent := 0
var listed := 0
var _http: HTTPRequest
var _next_at := 0
var _busy := false
var _tcp: TCPServer
var _probes: Array = []
var _answers := ANSWERS_PER_S
var _answers_at := 0
var _said := ""

## {"key", "public_pem", "id", "made"} or {"error"}: the key in `dir`, made
## when there is none. A key file that cannot be read is never replaced.
static func load_or_make(dir: String) -> Dictionary:
	var path := dir.path_join(KEY_FILE)
	var own := CryptoKey.new()
	var made := false
	if FileAccess.file_exists(path):
		if own.load(path) != OK:
			return {"error": "cannot read %s: fix it, or delete it to make a new identity (the server shows up in the list as a new one)" % path}
	else:
		own = Crypto.new().generate_rsa(2048)
		if own.save(path) != OK:
			return {"error": "cannot write %s" % path}
		made = true
	var pem := own.save_to_string(true)
	var made_id := Proto.key_id(pem)
	if made_id == "":
		return {"error": "%s is not an RSA key" % path}
	return {"key": own, "public_pem": pem, "id": made_id, "made": made}

## `own` from load_or_make. Starts announcing (and the probe listener)
## when the config is listed (public and a list_url). Returns "" or what went wrong.
func begin(with_config, with_relay, own: Dictionary) -> String:
	config = with_config
	relay = with_relay
	key = own.key
	public_pem = own.public_pem
	id = own.id
	if not config.listed():
		return ""
	_tcp = TCPServer.new()
	var error := _tcp.listen(config.port, config.bind)
	if error != OK:
		_tcp = null
		return "public: cannot listen on TCP port %d for the list's check (error %d)" % [config.port, error]
	_http = HTTPRequest.new()
	_http.timeout = 15.0
	_http.body_size_limit = 16384
	_http.request_completed.connect(_on_answer)
	add_child(_http)
	_next_at = _now()
	_log("public: announcing to %s, server id %s" % [config.list_at(), id])
	return ""

func _now() -> int:
	return Time.get_ticks_msec()

func _exit_tree() -> void:
	if _tcp != null:
		_tcp.stop()
	for probe: Dictionary in _probes:
		(probe.peer as StreamPeerTCP).disconnect_from_host()
	_probes.clear()

func _process(_delta: float) -> void:
	if _tcp == null:
		return
	_answer_probes()
	if not _busy and _now() >= _next_at:
		announce()

# ------------------------------------------------------------ announcing

## What the list shows about this server, as signed (tests read it).
func payload() -> Dictionary:
	var players := 0
	for record: Dictionary in relay.conns.values():
		if record.hello:
			players += 1
	var mods := 0
	var mod_bytes := 0
	if relay.mod_set != null:
		mods = relay.mod_set.mods.size()
		mod_bytes = int(relay.mod_set.total)
	return {
		"v": 1, "ts": int(Time.get_unix_time_from_system() * 1000.0), "port": config.port,
		"name": config.name, "color": config.name_color, "motd": config.motd,
		"players": players, "max_players": config.max_players, "lobbies": relay.lobbies.size(), "max_lobbies": config.max_lobbies,
		"lobby_size": config.lobby_size, "mods": mods, "mods_bytes": mod_bytes,
		"enc": config.encrypt, "cert": str(relay.identity.get("pem", "")) if config.encrypt else "",
		"protocol": Proto.VERSION, "steam": config.require_steam,
	}

## The signed body for `fields` ({"payload", "key", "sig"} as JSON).
func signed_body(fields: Dictionary) -> String:
	var text := JSON.stringify(fields)
	var signature := Crypto.new().sign(HashingContext.HASH_SHA256, text.sha256_buffer(), key)
	return JSON.stringify({"payload": text, "key": Marshalls.raw_to_base64(Proto.public_der(public_pem)), "sig": Marshalls.raw_to_base64(signature)})

func announce() -> void:
	if _http == null or _busy:
		return
	_busy = true
	sent += 1
	_next_at = _now() + every_s * 1000
	var error := _http.request(config.list_at() + "/v1/announce", ["Content-Type: application/json"], HTTPClient.METHOD_POST, signed_body(payload()))
	if error != OK:
		_busy = false
		_note({"status": 0, "error": "request", "detail": "error %d" % error})

func _on_answer(result: int, code: int, _headers: PackedStringArray, body: PackedByteArray) -> void:
	_busy = false
	if result != HTTPRequest.RESULT_SUCCESS:
		_note({"status": 0, "error": "network", "detail": "the list did not answer (result %d)" % result})
		return
	var said: Variant = JSON.parse_string(body.get_string_from_utf8())
	var answer: Dictionary = said if said is Dictionary else {}
	if code == 200 and answer.get("ok") == true:
		if answer.get("listed") == true:
			listed += 1
		# The list may ask for another pace (tests keep their own).
		if every_s == Proto.LIST_EVERY_S and answer.get("every") is float:
			_next_at = _now() + clampi(int(answer.every), 15, 600) * 1000
		_note({"status": 200, "error": "", "detail": "listed as %s:%d" % [str(answer.get("address", "?")), config.port]})
		return
	if code == 429 or code == 425 or code == 503:
		_next_at = maxi(_next_at, _now() + RETRY_S * 1000)
	_note({"status": code, "error": Proto.clean_text(answer.get("error", ""), 24), "detail": Proto.clean_text(answer.get("detail", ""), 200)})

## Remembers the answer; the console hears about changes only.
func _note(answer: Dictionary) -> void:
	last = answer
	var line := ("public list: " + str(answer.detail)) if int(answer.status) == 200 else "public list: not listed (%s %s) %s" % [answer.status, answer.error, answer.detail]
	if line != _said:
		_said = line
		_log(line)

# ------------------------------------------------------------ the probe

func _answer_probes() -> void:
	var now := _now()
	_answers = minf(ANSWERS_PER_S, _answers + ANSWERS_PER_S * float(now - _answers_at) / 1000.0)
	_answers_at = now
	while _tcp.is_connection_available():
		var peer := _tcp.take_connection()
		if _probes.size() >= PROBES_OPEN:
			peer.disconnect_from_host()
			continue
		_probes.append({"peer": peer, "until": now + PROBE_WAIT_MS, "text": ""})
	for probe: Dictionary in _probes.duplicate():
		var peer: StreamPeerTCP = probe.peer
		peer.poll()
		var status := peer.get_status()
		if status == StreamPeerTCP.STATUS_ERROR or status == StreamPeerTCP.STATUS_NONE or now > int(probe.until):
			_drop(probe)
			continue
		if status != StreamPeerTCP.STATUS_CONNECTED:
			continue
		var waiting := peer.get_available_bytes()
		if waiting <= 0:
			continue
		var got: Array = peer.get_partial_data(mini(waiting, LINE_MOST - str(probe.text).length()))
		if int(got[0]) != OK:
			_drop(probe)
			continue
		probe.text = str(probe.text) + (got[1] as PackedByteArray).get_string_from_ascii()
		var end := str(probe.text).find("\n")
		if end < 0:
			if str(probe.text).length() >= LINE_MOST:
				_drop(probe)
			continue
		var reply := answer_line(str(probe.text).left(end))
		if reply != "" and _answers >= 1.0:
			_answers -= 1.0
			peer.put_data(reply.to_ascii_buffer())
		_drop(probe)

## The reply to one probe line ("" none): the nonce signed with id.key.
func answer_line(line: String) -> String:
	var parts := line.strip_edges().split(" ")
	if parts.size() != 2 or parts[0] != Proto.PROBE_TAG:
		return ""
	var nonce := parts[1]
	if nonce.length() < 8 or nonce.length() > 64:
		return ""
	for c in nonce:
		if not (c >= "a" and c <= "z") and not (c >= "A" and c <= "Z") and not (c >= "0" and c <= "9"):
			return ""
	var signature := Crypto.new().sign(HashingContext.HASH_SHA256, Proto.probe_text(nonce, id).sha256_buffer(), key)
	return "%s %s\n" % [Proto.PROBE_TAG, Marshalls.raw_to_base64(signature)]

func _drop(probe: Dictionary) -> void:
	(probe.peer as StreamPeerTCP).disconnect_from_host()
	_probes.erase(probe)

func _log(line: String) -> void:
	logged.emit(line)
