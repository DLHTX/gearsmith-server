extends Node
## Starts the relay with server.cfg and polls it. Arguments after `--`:
##   --config=<path>   the config file (default: server.cfg in the working
##                     folder; written with defaults when missing)
##   --bans=<path>     the ban list (default: bans.cfg beside the config)
##                     (mods: server.cfg's [mods] folder, beside the config)
##   --stats=<seconds> print a line of load every that many seconds (players,
##                     lobbies, packets and KB a second in and out, packets
##                     dropped, the slowest poll)

const Relay = preload("relay_server.gd")
const Config = preload("server_config.gd")
const Identity = preload("server_identity.gd")
const Proto = preload("relay_protocol.gd")
const ListClient = preload("server_list.gd")
const PassCheck = preload("server_pass.gd")

## One Godot frame polls the relay this long (the engine's own frame work
## stays small next to it), napping IDLE_US whenever a poll found nothing.
const FRAME_US := 50000
const IDLE_US := 500

var relay: Relay
var list_client: ListClient
var _stats_every := 0
var _stats_at := 0
var _stats_last: Dictionary = {}
var _poll_most := 0
var _poll_total := 0
var _polls := 0

func _ready() -> void:
	# A packet is forwarded the moment the relay sees it, so the relay is
	# looked at all the time: each frame polls in a loop for FRAME_US,
	# napping IDLE_US only when nothing came (ENet in Godot cannot block
	# waiting for a packet). An idle server sleeps; a busy one adds well
	# under a millisecond. (A 250 fps frame cap instead added 2 to 8 ms to
	# every packet, and Godot's frame itself kept a fifth of a core busy.)
	Engine.max_fps = 0
	var args := {}
	for arg in OS.get_cmdline_user_args():
		var parts := arg.trim_prefix("--").split("=", true, 1)
		args[parts[0]] = parts[1] if parts.size() > 1 else ""
	var config_path: String = args.get("config", "server.cfg")
	var config := Config.new()
	var problem := config.load_file(config_path)
	if problem != "":
		printerr(problem)
		get_tree().quit(1)
		return
	if config.start_note() != "":
		print(config.start_note())
	if config.start_problem() != "":
		printerr(config.start_problem())
		get_tree().quit(1)
		return
	relay = Relay.new()
	relay.logged.connect(func(line: String): print("[%s] %s" % [Time.get_datetime_string_from_system(), line]))
	relay.bans_path = args.get("bans", config_path.get_base_dir().path_join("bans.cfg"))
	# Mods handed to players (server.cfg [mods]; read at start, the log
	# says what was served and what was refused and why).
	relay.mods_path = config.mods_folder_at(config_path.get_base_dir())
	var own := {}
	if config.encrypt:
		own = Identity.load_or_make(config_path.get_base_dir())
		if own.has("error"):
			printerr(own.error)
			get_tree().quit(1)
			return
		if own.made:
			print("made a new key and certificate: server.key, server.crt (keep both; keep server.key secret)")
		# Players can check this against what their game shows when it warns.
		print("certificate fingerprint (SHA-256): %s" % Proto.short_print(str(own.print), 16))
	# The server's own signing key (id.key): its name in the public list and
	# in Steam passes. Only made when one of those is on.
	var signing := {}
	if config.needs_id():
		signing = ListClient.load_or_make(config_path.get_base_dir())
		if signing.has("error"):
			printerr(signing.error)
			get_tree().quit(1)
			return
		if signing.made:
			print("made a new signing key: id.key (keep it: it is this server's identity in the public list)")
		relay.server_id = signing.id
	if config.require_steam:
		relay.pass_check = PassCheck.new()
		var key_path := config.pass_key
		if key_path != "" and not key_path.is_absolute_path():
			key_path = config_path.get_base_dir().path_join(key_path)
		var wrong := relay.pass_check.load_key(key_path, signing.id)
		if wrong != "":
			printerr(wrong)
			get_tree().quit(1)
			return
		print("require_steam: players need a Steam pass from %s" % config.list_at())
	var error := relay.start(config, own)
	if error != OK:
		printerr("cannot listen on port %d (error %d): is another server running?" % [config.port, error])
		get_tree().quit(1)
		return
	if config.listed():
		list_client = ListClient.new()
		list_client.logged.connect(func(line: String): print("[%s] %s" % [Time.get_datetime_string_from_system(), line]))
		add_child(list_client)
		var wrong := list_client.begin(config, relay, signing)
		if wrong != "":
			printerr(wrong)
			get_tree().quit(1)
			return
	print("%s: players connect to this computer's address, port %d (UDP)" % [config.name, config.port])
	_stats_every = clampi(int(args.get("stats", "0")), 0, 3600) * 1000
	_stats_at = Time.get_ticks_msec()
	_stats_last = relay.stats.duplicate()
	relay.profile = _stats_every > 0

func _process(_delta: float) -> void:
	if relay == null:
		return
	var until := Time.get_ticks_usec() + FRAME_US
	while true:
		var events := relay.poll()
		if _stats_every > 0 and events > 0:
			_poll_most = maxi(_poll_most, relay.last_work_us)
			_poll_total += relay.last_work_us
			_polls += 1
		if Time.get_ticks_usec() >= until:
			break
		if events == 0:
			OS.delay_usec(IDLE_US)
	if _stats_every > 0:
		var now := Time.get_ticks_msec()
		if now - _stats_at >= _stats_every:
			_print_stats(float(now - _stats_at) / 1000.0)
			_stats_at = now

func _print_stats(seconds: float) -> void:
	var s := relay.stats
	var d := func(key: String) -> float: return float(int(s[key]) - int(_stats_last.get(key, 0))) / seconds
	var players := 0
	for record: Dictionary in relay.conns.values():
		if record.hello:
			players += 1
	var work := float(int(s.work_us) - int(_stats_last.get("work_us", 0)))
	var service := float(int(s.service_us) - int(_stats_last.get("service_us", 0)))
	print("stats players=%d lobbies=%d in=%.0f/s %.1fKB/s out=%.0f/s %.1fKB/s mods=%.1fKB/s dropped=%d cut=%d polls=%d poll_avg=%.3fms poll_max=%.2fms mem=%.1fMB busy=%.1f%% enet=%.1f%% script=%.1f%%" % [
		players, relay.lobbies.size(), d.call("received"), d.call("bytes_in") / 1024.0, d.call("forwarded"), d.call("bytes") / 1024.0, d.call("mod_bytes") / 1024.0,
		int(s.dropped) - int(_stats_last.get("dropped", 0)), int(s.cut) - int(_stats_last.get("cut", 0)),
		_polls, float(_poll_total) / maxf(1.0, _polls) / 1000.0, _poll_most / 1000.0, OS.get_static_memory_usage() / 1048576.0,
		work / seconds / 10000.0, service / seconds / 10000.0, (work - service) / seconds / 10000.0])
	_stats_last = s.duplicate()
	_poll_most = 0
	_poll_total = 0
	_polls = 0

func _exit_tree() -> void:
	if relay != null:
		relay.stop()
