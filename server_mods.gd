extends RefCounted
## The mods a server hands to the players who come in (docs/discussions/
## 2026-12-16-open-server.md 决定四), Minecraft style: the person running
## the server drops mod folders into `mods/` beside server.cfg; every game
## that connects is told about them, asks its player, downloads what it
## lacks and plays with exactly this set while it is on the server.
##
## Only what the game runs sandboxed is handed out (docs 决定五): the mod's
## manifest, strings.csv, pictures and sounds under assets/, and sandboxed
## scripts (.sgd) under scripts/ (RelayProtocol.mod_path_ok). A mod that
## carries anything that runs outside the sandbox (.gd, a native library,
## a program, a Godot scene or resource, which can hold a script) or an
## archive is refused whole: serving it without those files would only
## hand out a broken mod, and a server must never be a way to put code on
## a player's computer. Other files (README.md, a preview picture) are
## skipped. A link anywhere in a mod refuses it (it could point outside
## the folder). Every refusal is a line in the log.
##
## `build` reads the folder: each mod's files (each at most
## Proto.MOD_FILE_MOST), within the config's limits on mods and megabytes
## (and the protocol's on files), into memory, with its sha256; the list
## the games fetch first is one blob (var_to_bytes) checked with the same
## RelayProtocol.clean_mod_list the game uses. `signature` is a cheap look
## at the folder (names, sizes, times), so the relay rebuilds only when it
## changed.

const Proto = preload("relay_protocol.gd")

## Extensions that refuse a whole mod: code, or something that can carry it.
const REFUSE := ["gd", "gdc", "gde", "gdextension", "gdnlib", "gdns", "so", "dll", "dylib", "exe", "com", "bat",
	"cmd", "sh", "ps1", "msi", "app", "apk", "pck", "jar", "py", "js", "cs", "lua", "wasm",
	"tscn", "scn", "tres", "res", "zip", "7z", "rar", "gz", "tar", "xz", "bz2"]
## Files looked at in one mod folder before it is refused as too big a tree.
const WALK_MOST := 4096
const DEPTH_MOST := 8

var folder := ""
var max_mods := 16
var max_bytes := 32 << 20
## [{"id", "version", "name", "name_zh", "name_en", "files": [[path, sha, size]], "hash", "bytes", "folder"}]
var mods: Array = []
## sha256 -> bytes, every file served and the list itself.
var files: Dictionary = {}
## The mod list's bytes and its sha256 (what the welcome names).
var blob := PackedByteArray()
var hash := ""
var total := 0
## What was refused or skipped, one line each (the relay logs them).
var lines: Array[String] = []
var signature := ""

## The welcome's "mods" ({} when there are none).
func summary() -> Dictionary:
	if mods.is_empty():
		return {}
	return {"hash": hash, "size": blob.size(), "count": mods.size(), "bytes": total}

func build() -> void:
	mods = []
	files = {}
	blob = PackedByteArray()
	hash = ""
	total = 0
	lines = []
	signature = look()
	if folder == "" or not DirAccess.dir_exists_absolute(folder):
		return
	var names := DirAccess.get_directories_at(folder)
	names.sort()
	var ids := {}
	var file_count := 0
	for name in names:
		var path := folder.path_join(name)
		var mod := _read_mod(path, name)
		if mod.is_empty():
			continue
		if ids.has(mod.id):
			_say("%s: refused, the id %s is already served by %s" % [name, mod.id, ids[mod.id]])
			continue
		if mods.size() >= max_mods:
			_say("%s: refused, the server serves at most %d mods (max_mods)" % [name, max_mods])
			continue
		if total + int(mod.bytes) > max_bytes:
			_say("%s: refused, %s would pass the %d MB the server serves (max_mb)" % [name, _mb(int(mod.bytes)), max_bytes >> 20])
			continue
		if file_count + (mod.files as Array).size() > Proto.MOD_FILES_TOTAL:
			_say("%s: refused, more than %d files in all" % [name, Proto.MOD_FILES_TOTAL])
			continue
		ids[mod.id] = name
		total += int(mod.bytes)
		file_count += (mod.files as Array).size()
		for sha: String in mod.blobs:
			files[sha] = mod.blobs[sha]
		mod.erase("blobs")
		mods.append(mod)
	_pack()

## The list blob; mods dropped from the end until it fits (it always does
## within the protocol's limits) and it reads back as the game reads it.
func _pack() -> void:
	while not mods.is_empty():
		var wire: Array = []
		for mod: Dictionary in mods:
			wire.append({"id": mod.id, "version": mod.version, "name": mod.name, "name_zh": mod.name_zh, "name_en": mod.name_en, "files": mod.files})
		blob = var_to_bytes({"mods": wire})
		if blob.size() <= Proto.MOD_LIST_MOST and not Proto.clean_mod_list(blob).is_empty():
			hash = Proto.sha256(blob)
			files[hash] = blob
			return
		var dropped: Dictionary = mods.pop_back()
		total -= int(dropped.bytes)
		_say("%s: refused, the mod list is too long with it" % dropped.folder)
	blob = PackedByteArray()
	files = {}
	total = 0

## One mod folder read in full, or {} (refused, with a line saying why).
func _read_mod(path: String, name: String) -> Dictionary:
	var dir := DirAccess.open(folder)
	if dir == null or dir.is_link(name):
		_say("%s: refused, it is a link" % name)
		return {}
	var walked := {"files": [], "links": [], "count": 0}
	_walk(path, "", 0, walked)
	if not (walked.links as Array).is_empty():
		_say("%s: refused, it holds a link (%s)" % [name, walked.links[0]])
		return {}
	if int(walked.count) > WALK_MOST:
		_say("%s: refused, more than %d files" % [name, WALK_MOST])
		return {}
	var skipped: Array = []
	var kept: Array = []
	for relative: String in walked.files:
		var extension := relative.get_extension().to_lower()
		if extension in REFUSE:
			_say("%s: refused, %s is not allowed on a server (only sandboxed .sgd scripts, pictures, sounds and text are)" % [name, relative])
			return {}
		if Proto.mod_path_ok(relative):
			kept.append(relative)
		else:
			skipped.append(relative)
	if not Proto.MOD_MANIFEST in kept:
		_say("%s: refused, no %s" % [name, Proto.MOD_MANIFEST])
		return {}
	if kept.size() > Proto.MOD_FILES_MOST:
		_say("%s: refused, more than %d files" % [name, Proto.MOD_FILES_MOST])
		return {}
	kept.sort()
	var entries: Array = []
	var blobs := {}
	var bytes_in := 0
	var manifest_bytes := PackedByteArray()
	for relative: String in kept:
		var full := path.path_join(relative)
		var file := FileAccess.open(full, FileAccess.READ)
		if file == null or file.get_length() < 1:
			_say("%s: refused, %s is empty or cannot be read" % [name, relative])
			return {}
		if file.get_length() > Proto.MOD_FILE_MOST:
			_say("%s: refused, %s is over %s" % [name, relative, _mb(Proto.MOD_FILE_MOST)])
			return {}
		var bytes := file.get_buffer(file.get_length())
		file.close()
		var sha := Proto.sha256(bytes)
		blobs[sha] = bytes
		bytes_in += bytes.size()
		entries.append([relative, sha, bytes.size()])
		if relative == Proto.MOD_MANIFEST:
			manifest_bytes = bytes
	var json := JSON.new()
	var manifest: Variant = json.data if json.parse(manifest_bytes.get_string_from_utf8()) == OK else null
	if not manifest is Dictionary:
		_say("%s: refused, %s is not a JSON object" % [name, Proto.MOD_MANIFEST])
		return {}
	var id: Variant = manifest.get("id")
	if not Proto.mod_id_ok(id):
		_say("%s: refused, its id is missing or not lower-case letters, digits, . _ -" % name)
		return {}
	var version: Variant = manifest.get("version", "")
	if not version is String or Proto.clean_text(version, 16) == "" or Proto.clean_text(version, 16) != version:
		_say("%s: refused, its version is missing or longer than 16 characters" % name)
		return {}
	if not skipped.is_empty():
		_say("%s: skipped %d file(s) a server does not hand out: %s" % [name, skipped.size(), ", ".join(PackedStringArray(skipped.slice(0, 3)))])
	return {
		"id": id, "version": version, "folder": name,
		"name": Proto.clean_text(manifest.get("name", ""), 64), "name_zh": Proto.clean_text(manifest.get("name_zh", ""), 64),
		"name_en": Proto.clean_text(manifest.get("name_en", ""), 64),
		"files": entries, "hash": Proto.mod_hash(entries), "bytes": bytes_in, "blobs": blobs,
	}

## Every file under `path` as a path relative to the mod ("/" between
## parts), hidden ones too; links are noted, never followed.
func _walk(path: String, relative: String, depth: int, walked: Dictionary) -> void:
	var dir := DirAccess.open(path)
	if dir == null or depth > DEPTH_MOST or int(walked.count) > WALK_MOST:
		return
	dir.include_hidden = true
	for file in dir.get_files():
		walked.count = int(walked.count) + 1
		var inside := file if relative == "" else relative + "/" + file
		if dir.is_link(file):
			walked.links.append(inside)
		else:
			walked.files.append(inside)
	for sub in dir.get_directories():
		var inside := sub if relative == "" else relative + "/" + sub
		if dir.is_link(sub):
			walked.links.append(inside)
			continue
		_walk(path.path_join(sub), inside, depth + 1, walked)

## Names, sizes and times of everything in the folder, hashed: changes when
## a mod is added, removed or edited.
func look() -> String:
	if folder == "" or not DirAccess.dir_exists_absolute(folder):
		return ""
	var parts := PackedStringArray()
	_look(folder, "", 0, parts)
	return Proto.sha256("\n".join(parts).to_utf8_buffer())

func _look(path: String, relative: String, depth: int, parts: PackedStringArray) -> void:
	var dir := DirAccess.open(path)
	if dir == null or depth > DEPTH_MOST + 1 or parts.size() > WALK_MOST * Proto.MOD_MOST:
		return
	dir.include_hidden = true
	for file in dir.get_files():
		var full := path.path_join(file)
		var handle := FileAccess.open(full, FileAccess.READ)
		parts.append("%s/%s|%d|%d" % [relative, file, handle.get_length() if handle != null else -1, FileAccess.get_modified_time(full)])
	for sub in dir.get_directories():
		parts.append("%s/%s/" % [relative, sub])
		if not dir.is_link(sub):
			_look(path.path_join(sub), relative + "/" + sub, depth + 1, parts)

static func _mb(bytes: int) -> String:
	return "%.1f MB" % (bytes / 1048576.0)

func _say(line: String) -> void:
	lines.append("mods: " + line)
