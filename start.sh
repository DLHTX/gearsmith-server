#!/bin/sh
# GEARSMITH co-op server for Linux. Put this next to the server and run it:
#   ./start.sh                 (extra arguments go to the server, e.g. --stats=10)
# The settings are in server.cfg beside it (written with defaults on the first
# start); bans.cfg, server.key, server.crt and the mods folder live here too.
#
# It runs whichever of these it finds here:
#   gearsmith-server.x86_64              the exported server (a .pck of the same
#                                        name beside it is loaded by itself)
#   godot + gearsmith-server.pck         Godot 4.6.1's own Linux binary running
#                                        the exported pack (no export template
#                                        needed); GODOT=/path/to/godot overrides
cd "$(dirname "$0")" || exit 1
if [ -x ./gearsmith-server.x86_64 ]; then
	exec ./gearsmith-server.x86_64 --headless -- --config=server.cfg "$@"
fi
GODOT="${GODOT:-./godot}"
if [ -f ./gearsmith-server.pck ] && [ -x "$GODOT" ]; then
	exec "$GODOT" --headless --main-pack gearsmith-server.pck -- --config=server.cfg "$@"
fi
echo "start.sh: no gearsmith-server.x86_64, and no godot + gearsmith-server.pck, in $(pwd)" >&2
exit 1
