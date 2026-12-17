extends RefCounted
## The Steam pass (server.cfg `require_steam`, docs 决定二): the game gets a
## pass from a pass service someone runs (open_server/list_worker, POST
## /v1/pass, at server.cfg `list_url`; it needs a Steam publisher Web API
## key, so in practice servers players host leave this off) for this server
## and sends it in; this checks it offline with the service's public key
## (server.cfg `pass_key`).
## The service signs only after Steam itself said the account's ticket is
## good and, for the full game, that the account owns it. No key of ours is
## on the server: the public half cannot make passes.
##
## A pass: base64(payload) + "." + base64(RSA PKCS#1 v1.5 SHA-256 signature
## over the payload bytes); payload JSON {"v": 1, "sid": "<steam id>",
## "app", "ed", "srv": <this server's id>, "iat", "exp"} in seconds. A pass
## for another server (another "srv") is refused, so a server owner who
## sees a player's pass cannot use it anywhere else.

const Proto = preload("relay_protocol.gd")

## No built-in key: there is no official pass service. require_steam
## needs server.cfg `pass_key` (the pass_public.pem of the service at
## list_url, list_worker/tools/make_pass_key.mjs).
const PUBLIC_PEM := ""

## A pass made more than this far ahead of our clock is refused (clocks
## differ a little).
const SKEW_S := 300
## The longest a pass may be good for.
const LIFE_MOST_S := 86400

var key: CryptoKey
var server_id := ""

## Reads the key: `path` a PEM file ("" none: an error). Returns "" or
## what is wrong.
func load_key(path: String, id: String) -> String:
	server_id = id
	var pem := PUBLIC_PEM
	if path != "":
		if not FileAccess.file_exists(path):
			return "require_steam: the pass key %s does not exist" % path
		pem = FileAccess.get_file_as_string(path)
	if pem.strip_edges() == "":
		return "require_steam: set pass_key in server.cfg (the public key of the pass service at list_url)"
	key = CryptoKey.new()
	if key.load_from_string(pem, true) != OK:
		key = null
		return "require_steam: cannot read the pass key"
	return ""

## {"sid": int, "app", "ed", "exp"} for a good pass, {} otherwise.
## `now` in seconds (Unix time).
func check(value: Variant, now: int) -> Dictionary:
	if key == null or not value is String:
		return {}
	var text: String = value
	if text.length() > Proto.PASS_MOST or text.count(".") != 1:
		return {}
	var payload := Marshalls.base64_to_raw(text.get_slice(".", 0))
	var signature := Marshalls.base64_to_raw(text.get_slice(".", 1))
	if payload.is_empty() or signature.size() < 128 or signature.size() > 512:
		return {}
	var crypto := Crypto.new()
	if not crypto.verify(HashingContext.HASH_SHA256, _sha256_raw(payload), signature, key):
		return {}
	var said: Variant = JSON.parse_string(payload.get_string_from_utf8())
	if not said is Dictionary:
		return {}
	var pass_said: Dictionary = said
	if int(pass_said.get("v", 0)) != 1 or str(pass_said.get("srv", "")) != server_id or server_id == "":
		return {}
	var sid := str(pass_said.get("sid", ""))
	if sid.length() != 17 or not sid.is_valid_int():
		return {}
	var app := int(pass_said.get("app", 0)) if pass_said.get("app") is float else 0
	if not Proto.PASS_APPS.has(app):
		return {}
	var issued := int(pass_said.get("iat", 0)) if pass_said.get("iat") is float else 0
	var ends := int(pass_said.get("exp", 0)) if pass_said.get("exp") is float else 0
	if issued > now + SKEW_S or ends <= now or ends - issued > LIFE_MOST_S:
		return {}
	return {"sid": sid.to_int(), "app": app, "ed": Proto.PASS_APPS[app], "exp": ends}

static func _sha256_raw(bytes: PackedByteArray) -> PackedByteArray:
	var hashing := HashingContext.new()
	hashing.start(HashingContext.HASH_SHA256)
	hashing.update(bytes)
	return hashing.finish()
