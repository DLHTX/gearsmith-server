extends RefCounted
## The wire between a GEARSMITH game and a relay server (the open-source
## co-op server, docs/discussions/2026-12-16-open-server.md). The same file
## lives in the server (open_server/relay_protocol.gd) and in the game
## (scripts/net/relay_protocol.gd); tests/net/relay_test.gd keeps the two
## byte for byte equal. No class_name: both sides preload it.
##
## One ENet connection from each game to the server. ENet channel 0 carries
## control messages (reliable, a Dictionary with "op" made by var_to_bytes,
## never objects). Channels 1.. carry the game's own packets: the game's
## transfer channel N goes on ENet channel 1 + N, with ENet's flags for its
## transfer mode, behind a 5-byte header:
##   byte 0      transfer mode (MultiplayerPeer.TransferMode: 0 unreliable,
##               1 unreliable ordered, 2 reliable)
##   bytes 1..4  a peer id, little endian, signed: game -> server the target
##               (0 everyone else in the lobby, -id everyone but id, id one
##               peer); server -> game the sender
## Ids are the lobby's own: the lobby's host is 1, guests get random ids
## the server picks, as Godot's own peers do.
##
## Encryption (docs 决定五 加密): a server with `encrypt` on wraps the whole
## ENet connection in DTLS. Its certificate is its own (made on first start,
## kept beside server.cfg) and names TLS_HOST. The welcome carries it
## ("cert", PEM) so a game can pin it: the first connection to a server
## trusts what it is given (TLSOptions.client_unsafe) and keeps the
## certificate; every later one accepts only that certificate
## (TLSOptions.client(pinned)), so the DTLS handshake itself fails against
## anyone in the middle. A changed certificate is the player's call, as
## with SSH. `fingerprint` is what both sides show of a certificate.
##
## Server mods (docs 决定四): a server may hand out mods from its mods folder.
## Its welcome says so ("mods": {"hash", "size", "count", "bytes"}: the
## sha256 and size of its mod list, how many mods and their bytes). A game
## asks for blobs by sha256 ({"op": "mod_get", "files": [[sha, from], ...]},
## the list itself first) and the server sends them on MOD_CHANNEL, reliable,
## in chunks: 32 bytes of sha256, a u32 offset, at most MOD_CHUNK bytes. The
## server paces them per player and for all players together, so the games
## in its lobbies keep their bandwidth. The list (var_to_bytes, read by
## `clean_mod_list`) names each mod's files: paths `mod_path_ok` accepts
## only (the mod's manifest, strings.csv, assets/**.png|.wav,
## scripts/**.sgd; never .gd or anything else that runs), sha256 and size.
## Everything is checked on arrival; a blob whose sha256 differs is thrown
## away and the game does not join.

## The public list and the pass (docs 决定三, 决定二; open_server/list_worker):
## a server with `public` on signs a line about itself every LIST_EVERY_S
## with its own RSA key (id.key beside server.cfg; its id is the sha256 of
## the public key, `key_id`) and sends it to its list_url; the list answers a
## TCP probe on the game's port number to see it is really there
## (PROBE_TAG, `probe_text`). The game reads the list over HTTPS and pins
## each listed server's certificate from it. A server with `require_steam`
## says so in its welcome ("steam": true, "id": its id); the game then gets
## a pass from its list_url (a Steam Web API ticket bound to that id, checked
## by Steam) and sends {"op": "pass", "pass": ...}; nothing but "pass" and
## "ping" is taken from it before the server answers "passed".

## Bump on any incompatible change; the server turns other versions away.
## 2: DTLS, the welcome carries "enc" and "cert", the LAN line "tls".
## 3: server mods (the welcome's "mods", mod_get / mod_stop, MOD_CHANNEL).
## 4: the pass (the welcome's "steam" and "id", the "pass" / "passed" ops).
const VERSION := 4
const PORT := 24690
## The server's LAN announcement (UDP broadcast), one port above.
const LAN_PORT := 24691
const CONTROL := 0
const GAME_CHANNELS := 8
## The mod download channel, after the game's own.
const MOD_CHANNEL := 1 + GAME_CHANNELS
const CHANNELS := 2 + GAME_CHANNELS
const HEADER := 5
const MODE_UNRELIABLE := 0
const MODE_ORDERED := 1
const MODE_RELIABLE := 2
## Largest control message either side accepts, in bytes.
const MAX_CONTROL := 8192
## Largest game packet the server forwards, in bytes (a whole late-join room
## state fits; anything bigger is a broken or hostile client).
const MAX_GAME := 1 << 20
const NAME_MOST := 24
const MOTD_MOST := 160
const PASSWORD_MOST := 32
const LOBBY_NAME_MOST := 32
## The name in every server's certificate (the DTLS hostname checked
## against a pinned certificate; addresses differ, the pin is what counts).
const TLS_HOST := "gearsmith-relay"
## Largest certificate a game keeps from a welcome (a 2048-bit one is ~1.1 KB).
const CERT_MOST := 4096
## ENet's own compression on every relay connection (both ends must agree):
## none. The game's packets are compressed already (NetSession.wire), as on
## Steam, so the range coder only cost CPU: on the server it was over half
## of the time at 80 KB/s a guest (docs, 容量).
const COMPRESSION := ENetConnection.COMPRESS_NONE

## Errors the server sends ({"op": "error", "code": ...}); the game maps
## each to a line of its own.
const ERR_PROTOCOL := "PROTOCOL"
const ERR_FULL := "SERVER_FULL"
const ERR_LOBBIES_FULL := "LOBBIES_FULL"
const ERR_LOBBY_FULL := "LOBBY_FULL"
const ERR_NO_LOBBY := "NO_LOBBY"
const ERR_PASSWORD := "PASSWORD"
const ERR_BANNED := "BANNED"
const ERR_TOO_MANY := "TOO_MANY"
const ERR_BAD := "BAD_REQUEST"
const ERR_KICKED := "KICKED"
const ERR_HOST_LEFT := "HOST_LEFT"
const ERR_SLOW := "SLOW"
## A mod blob asked for is not the server's (its mods changed since the welcome).
const ERR_MOD_GONE := "MOD_GONE"
## require_steam: lobbies only after a pass; the pass was not good.
const ERR_STEAM := "STEAM_REQUIRED"
const ERR_PASS := "PASS_BAD"

## There is no official list or pass service: a list is something a
## community runs (open_server/list_worker) and both sides name it
## themselves (server.cfg `list_url`, the game's settings.cfg [net]
## list_url). "" here: with none set, nothing is listed and the game makes
## no HTTP request at all.
const LIST_URL := ""
const LIST_EVERY_S := 60
const PROBE_TAG := "GSPROBE1"
## The apps a pass may be for: the game and its demo.
const PASS_APPS := {5467120: "full", 5470870: "demo"}
## A pass longer than this is not one (a real one is about 600 bytes).
const PASS_MOST := 2048
## Server ids: 64 hex digits.
const ID_LENGTH := 64

## Server mods: the hard limits both sides keep (a server's config can only
## lower them).
const MOD_MANIFEST := "gearsmith_mod.json"
const MOD_STRINGS := "strings.csv"
const MOD_CHUNK := 8192
## Blobs one mod_get may ask for, and a player's queue at the server.
const MOD_GET_MOST := 64
const MOD_MOST := 32
const MOD_FILES_MOST := 1024
const MOD_FILES_TOTAL := 2048
## The largest single file (the game's own largest, the manifest, is 1 MB).
const MOD_FILE_MOST := 1 << 20
const MOD_BYTES_MOST := 128 << 20
## The largest mod list (2048 files at their longest fit).
const MOD_LIST_MOST := 1 << 20
const MOD_PATH_MOST := 160
const MOD_DEPTH := 6
## Names Windows will not make files of, in any folder.
const MOD_RESERVED := ["con", "prn", "aux", "nul", "com1", "com2", "com3", "com4", "com5", "com6", "com7", "com8", "com9", "lpt1", "lpt2", "lpt3", "lpt4", "lpt5", "lpt6", "lpt7", "lpt8", "lpt9"]

## A certificate in PEM -> its SHA-256 over the DER bytes, 64 hex digits
## upper case ("" when it is not one).
static func fingerprint(pem: String) -> String:
	var der := cert_der(pem)
	if der.is_empty():
		return ""
	var hashing := HashingContext.new()
	hashing.start(HashingContext.HASH_SHA256)
	hashing.update(der)
	return hashing.finish().hex_encode().to_upper()

## The DER bytes inside a PEM certificate (empty when it is not one).
static func cert_der(pem: String) -> PackedByteArray:
	if pem.length() > CERT_MOST:
		return PackedByteArray()
	var begin := pem.find("-----BEGIN CERTIFICATE-----")
	var end := pem.find("-----END CERTIFICATE-----")
	if begin < 0 or end <= begin:
		return PackedByteArray()
	var body := pem.substr(begin + 27, end - begin - 27).replace("\n", "").replace("\r", "").strip_edges()
	return Marshalls.base64_to_raw(body) if body != "" else PackedByteArray()

## "1A2B 3C4D 5E6F 7A8B": the first `groups` groups of four, for people to
## compare (the server prints all sixteen when it starts).
static func short_print(print_hex: String, groups := 4) -> String:
	var parts := PackedStringArray()
	for i in range(mini(groups, print_hex.length() / 4)):
		parts.append(print_hex.substr(i * 4, 4))
	return " ".join(parts)

## A server's id: the sha256 (hex) of its public key's DER (the body of a
## "PUBLIC KEY" PEM, as CryptoKey.save_to_string(true) writes it). "" when
## it is not one.
static func key_id(public_pem: String) -> String:
	var der := public_der(public_pem)
	return sha256(der) if der.size() >= 200 else ""

static func public_der(public_pem: String) -> PackedByteArray:
	var begin := public_pem.find("-----BEGIN PUBLIC KEY-----")
	var end := public_pem.find("-----END PUBLIC KEY-----")
	if begin < 0 or end <= begin:
		return PackedByteArray()
	var body := public_pem.substr(begin + 26, end - begin - 26).replace("\n", "").replace("\r", "").strip_edges()
	return Marshalls.base64_to_raw(body) if body != "" else PackedByteArray()

## What a server signs for the list's probe.
static func probe_text(nonce: String, id: String) -> String:
	return "gearsmith-probe|%s|%s" % [nonce, id]

## The identity a game binds its Steam Web API ticket to for one server
## (the list Worker asks Steam with the same).
static func ticket_identity(id: String) -> String:
	return "gs-" + id.left(32)

## A hex id as the list and the pass use it.
static func id_ok(value: Variant) -> bool:
	return value is String and (value as String).length() == ID_LENGTH and _sha_ok(value)

static func flags_for(mode: int) -> int:
	match mode:
		MODE_RELIABLE:
			return ENetPacketPeer.FLAG_RELIABLE
		MODE_ORDERED:
			return ENetPacketPeer.FLAG_UNRELIABLE_FRAGMENT
		_:
			return ENetPacketPeer.FLAG_UNSEQUENCED | ENetPacketPeer.FLAG_UNRELIABLE_FRAGMENT

static func game_channel(enet_channel: int) -> int:
	return enet_channel - 1

static func enet_channel(game_channel: int) -> int:
	return 1 + clampi(game_channel, 0, GAME_CHANNELS - 1)

static func pack_game(mode: int, id: int, payload: PackedByteArray) -> PackedByteArray:
	var out := PackedByteArray()
	out.resize(HEADER)
	out[0] = clampi(mode, 0, 2)
	out.encode_s32(1, id)
	out.append_array(payload)
	return out

## {"mode", "id", "payload"}, or {} for a packet too short or with a mode
## that does not exist.
static func unpack_game(bytes: PackedByteArray) -> Dictionary:
	if bytes.size() < HEADER or bytes.size() > MAX_GAME + HEADER:
		return {}
	var mode := int(bytes[0])
	if mode > MODE_RELIABLE:
		return {}
	return {"mode": mode, "id": bytes.decode_s32(1), "payload": bytes.slice(HEADER)}

static func pack_control(message: Dictionary) -> PackedByteArray:
	return var_to_bytes(message)

## The message, or {} when it is too big, not a Dictionary, or has no op.
## bytes_to_var never makes objects, so nothing in it runs code.
static func unpack_control(bytes: PackedByteArray) -> Dictionary:
	# Only a Dictionary is read at all (var_to_bytes' first word holds the
	# type), so a wrong type never reaches the decoder.
	if bytes.size() < 8 or bytes.size() > MAX_CONTROL or (bytes.decode_u32(0) & 0xFF) != TYPE_DICTIONARY:
		return {}
	var value: Variant = bytes_to_var(bytes)
	if not value is Dictionary:
		return {}
	var message: Dictionary = value
	if not message.get("op") is String:
		return {}
	return message

## Text for others to read: control characters out (no line breaks, no
## escapes), no BBCode brackets, trimmed and cut to `most` characters.
static func clean_text(value: Variant, most: int) -> String:
	var text := str(value) if value is String else ""
	var out := ""
	for i in range(text.length()):
		var code := text.unicode_at(i)
		if code < 32 or code == 127 or (code >= 0x200B and code <= 0x200F) or code == 0x2028 or code == 0x2029 or code == 0xFEFF:
			continue
		if code == 91 or code == 93:  # [ ]: no markup in anyone's name
			continue
		out += String.chr(code)
	return out.strip_edges().left(most)

## "#rrggbb" or "" when it is not one.
static func clean_color(value: Variant) -> String:
	var text := str(value).strip_edges().to_lower() if value is String else ""
	if text.length() != 7 or not text.begins_with("#"):
		return ""
	for c in text.substr(1):
		if not c in "0123456789abcdef":
			return ""
	return text

## Small values a lobby may show in the list (difficulty, started, the
## game's protocol and content fingerprint): string keys, ints, bools and
## short strings only, at most 12 of them.
static func clean_meta(value: Variant) -> Dictionary:
	var out := {}
	if not value is Dictionary:
		return out
	for key: Variant in (value as Dictionary).keys():
		if out.size() >= 12:
			break
		if not key is String or (key as String).length() > 16:
			continue
		var item: Variant = value[key]
		if item is bool or item is int:
			out[key] = item
		elif item is String:
			out[key] = clean_text(item, 64)
	return out

# ------------------------------------------------------------ server mods

## One folder or file name in a mod path: 1 to 48 of a-z 0-9 _ -, starting
## with a letter or digit, not a name Windows keeps for itself.
static func _mod_segment(text: String) -> bool:
	if text.length() < 1 or text.length() > 48 or text in MOD_RESERVED:
		return false
	for i in range(text.length()):
		var c := text.unicode_at(i)
		var alnum := (c >= 97 and c <= 122) or (c >= 48 and c <= 57)
		if not alnum and (i == 0 or (c != 95 and c != 45)):
			return false
	return true

## A path inside a mod that may be handed out: the manifest, strings.csv,
## assets/<folders>/<name>.png or .wav, scripts/<folders>/<name>.sgd (the
## game's own rules, ModAssetPolicy, without .gd). Lower case, "/" only, no
## "..", no drive, no empty or dotted part, at most MOD_DEPTH parts.
static func mod_path_ok(path: Variant) -> bool:
	if not path is String:
		return false
	var text: String = path
	if text == MOD_MANIFEST or text == MOD_STRINGS:
		return true
	if text.length() > MOD_PATH_MOST or text != text.to_lower():
		return false
	var parts := text.split("/", true)
	if parts.size() < 2 or parts.size() > MOD_DEPTH:
		return false
	var extensions: Array = []
	match parts[0]:
		"assets":
			extensions = [".png", ".wav"]
		"scripts":
			extensions = [".sgd"]
		_:
			return false
	var last := parts[parts.size() - 1]
	var stem := ""
	for extension: String in extensions:
		if last.ends_with(extension):
			stem = last.trim_suffix(extension)
	if stem == "" or not _mod_segment(stem):
		return false
	for i in range(1, parts.size() - 1):
		if not _mod_segment(parts[i]):
			return false
	return true

## A mod id as the game takes it: ^[a-z0-9][a-z0-9_.-]{2,63}$.
static func mod_id_ok(value: Variant) -> bool:
	if not value is String:
		return false
	var text: String = value
	if text.length() < 3 or text.length() > 64:
		return false
	for i in range(text.length()):
		var c := text.unicode_at(i)
		var alnum := (c >= 97 and c <= 122) or (c >= 48 and c <= 57)
		if not alnum and (i == 0 or not c in [95, 46, 45]):
			return false
	return true

static func _sha_ok(value: Variant) -> bool:
	if not value is String or (value as String).length() != 64:
		return false
	for c in (value as String):
		if not c in "0123456789abcdef":
			return false
	return true

static func sha256(bytes: PackedByteArray) -> String:
	var hashing := HashingContext.new()
	hashing.start(HashingContext.HASH_SHA256)
	# (update() with nothing prints an engine error: an empty file is fine.)
	if not bytes.is_empty():
		hashing.update(bytes)
	return hashing.finish().hex_encode()

## A mod's identity from its files ([[path, sha, size], ...] in path order):
## both sides work it out, the server never says it.
static func mod_hash(files: Array) -> String:
	var lines := PackedStringArray()
	for entry: Array in files:
		lines.append("%s\t%s\t%d" % [entry[0], entry[1], entry[2]])
	return sha256("\n".join(lines).to_utf8_buffer())

## The welcome's "mods", checked: {"hash", "size", "count", "bytes"}, {}
## for none or anything off.
static func clean_mod_summary(value: Variant) -> Dictionary:
	if not value is Dictionary:
		return {}
	var said: Dictionary = value
	for key in ["size", "count", "bytes"]:
		if not said.get(key) is int:
			return {}
	if not _sha_ok(said.get("hash")) or int(said.size) < 8 or int(said.size) > MOD_LIST_MOST:
		return {}
	if int(said.count) < 1 or int(said.count) > MOD_MOST or int(said.bytes) < 1 or int(said.bytes) > MOD_BYTES_MOST:
		return {}
	return {"hash": said.hash, "size": int(said.size), "count": int(said.count), "bytes": int(said.bytes)}

## A server's mod list (the blob whose sha256 the welcome named), checked
## through and through: {"mods": [{"id", "version", "name", "name_zh",
## "name_en", "files": [[path, sha, size], ...], "hash", "bytes"}], "bytes",
## "files"}; {} when anything in it is off (a wrong type, a path
## mod_path_ok refuses, a file twice, no manifest, over a limit): a server
## that sends that is broken or hostile, and nothing of it is used.
static func clean_mod_list(bytes: PackedByteArray) -> Dictionary:
	if bytes.size() < 8 or bytes.size() > MOD_LIST_MOST or (bytes.decode_u32(0) & 0xFF) != TYPE_DICTIONARY:
		return {}
	var value: Variant = bytes_to_var(bytes)
	if not value is Dictionary or not (value as Dictionary).get("mods") is Array:
		return {}
	var list: Array = value.mods
	if list.is_empty() or list.size() > MOD_MOST:
		return {}
	var out: Array = []
	var ids := {}
	var total := 0
	var count := 0
	for item: Variant in list:
		if not item is Dictionary:
			return {}
		var mod: Dictionary = item
		if not mod_id_ok(mod.get("id")) or ids.has(mod.id) or not mod.get("version") is String or not mod.get("files") is Array:
			return {}
		var version := clean_text(mod.version, 16)
		if version == "" or version != mod.version:
			return {}
		var files: Array = mod.files
		if files.is_empty() or files.size() > MOD_FILES_MOST:
			return {}
		var kept: Array = []
		var paths := {}
		var bytes_in := 0
		for entry: Variant in files:
			if not entry is Array or (entry as Array).size() != 3:
				return {}
			var path: Variant = entry[0]
			if not mod_path_ok(path) or paths.has(path) or not _sha_ok(entry[1]) or not entry[2] is int:
				return {}
			var size: int = entry[2]
			if size < 1 or size > MOD_FILE_MOST:
				return {}
			paths[path] = true
			bytes_in += size
			kept.append([path, entry[1], size])
		if not paths.has(MOD_MANIFEST):
			return {}
		kept.sort_custom(func(a: Array, b: Array): return a[0] < b[0])
		total += bytes_in
		count += kept.size()
		if total > MOD_BYTES_MOST or count > MOD_FILES_TOTAL:
			return {}
		ids[mod.id] = true
		var name := clean_text(mod.get("name", ""), 64)
		out.append({
			"id": mod.id, "version": version, "name": name if name != "" else str(mod.id),
			"name_zh": clean_text(mod.get("name_zh", ""), 64), "name_en": clean_text(mod.get("name_en", ""), 64),
			"files": kept, "hash": mod_hash(kept), "bytes": bytes_in,
		})
	return {"mods": out, "bytes": total, "files": count}

## A chunk of a blob for MOD_CHANNEL.
static func pack_chunk(sha: String, from: int, data: PackedByteArray) -> PackedByteArray:
	var out := sha.hex_decode()
	out.resize(36)
	out.encode_u32(32, from)
	out.append_array(data)
	return out

## {"sha", "at", "data"}, or {} for a chunk too short, too long or empty.
static func unpack_chunk(bytes: PackedByteArray) -> Dictionary:
	if bytes.size() <= 36 or bytes.size() > 36 + MOD_CHUNK:
		return {}
	return {"sha": bytes.slice(0, 32).hex_encode(), "at": int(bytes.decode_u32(32)), "data": bytes.slice(36)}
