# GEARSMITH co-op server in a container. Nothing is downloaded while building:
# the build context is a folder with the exported server in it, either
#   gearsmith-server.x86_64                 (exported with the "Linux x86_64"
#                                            preset; a gearsmith-server.pck
#                                            beside it is copied too)
# or
#   godot + gearsmith-server.pck            (Godot 4.6.1's own Linux binary,
#                                            Godot_v4.6.1-stable_linux.x86_64
#                                            renamed to godot, plus the pack made
#                                            with --export-pack; no export
#                                            template needed)
# Only those three names are taken from the folder (Dockerfile.dockerignore),
# so a server.cfg or server.key lying there never ends up in the image.
#
#   godot --headless --path . --export-pack "Linux x86_64" <dir>/gearsmith-server.pck
#   cp Godot_v4.6.1-stable_linux.x86_64 <dir>/godot
#   docker build -f ./docker/Dockerfile -t gearsmith-server <dir>
#   docker run -d --init --name gearsmith -p 24690:24690/udp -p 24690:24690/tcp \
#     -v gearsmith-data:/data gearsmith-server
#
# /data holds server.cfg (written with defaults on the first start), bans.cfg,
# server.key and server.crt (made on the first start: keep the volume, or every
# player who was here before is warned that the server changed) and mods/.
# Extra arguments go to the server: docker run ... gearsmith-server --stats=10
#
# The base only needs glibc (the binary links nothing else; headless loads no
# fonts or graphics). BASE can point at another glibc image.
ARG BASE=debian:bookworm-slim
FROM ${BASE}

RUN useradd --system --uid 10690 --user-group --create-home --home-dir /home/gearsmith \
		--shell /usr/sbin/nologin gearsmith \
	&& mkdir -p /data /opt/gearsmith-server \
	&& chown gearsmith:gearsmith /data

COPY --chmod=755 . /opt/gearsmith-server/

# `run` starts whichever build the context had; `healthy` says whether the
# server holds its UDP port (the port from /data/server.cfg, default 24690).
RUN set -eu; cd /opt/gearsmith-server; \
	if [ -f gearsmith-server.x86_64 ]; then \
		printf '#!/bin/sh\nexec /opt/gearsmith-server/gearsmith-server.x86_64 --headless -- "$@"\n' > run; \
	elif [ -f godot ] && [ -f gearsmith-server.pck ]; then \
		printf '#!/bin/sh\nexec /opt/gearsmith-server/godot --headless --main-pack /opt/gearsmith-server/gearsmith-server.pck -- "$@"\n' > run; \
	else \
		echo "the build context needs gearsmith-server.x86_64, or godot and gearsmith-server.pck" >&2; exit 1; \
	fi; \
	printf '%s\n' '#!/bin/sh' \
		'port=$(sed -n "s/^[[:space:]]*port[[:space:]]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p" /data/server.cfg 2>/dev/null | head -n 1)' \
		'hex=$(printf "%04X" "${port:-24690}")' \
		'grep -q ":$hex " /proc/net/udp /proc/net/udp6' > healthy; \
	chmod 755 run healthy

USER gearsmith
ENV HOME=/home/gearsmith GODOT_SILENCE_ROOT_WARNING=1
WORKDIR /data
VOLUME /data
# 24690/udp: players (ENet, DTLS). 24690/tcp: the status answer the public
# server list checks when server.cfg has public = true.
EXPOSE 24690/udp 24690/tcp
HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 CMD ["/opt/gearsmith-server/healthy"]
STOPSIGNAL SIGTERM
ENTRYPOINT ["/opt/gearsmith-server/run", "--config=/data/server.cfg"]
