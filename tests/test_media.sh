#!/usr/bin/env bash
# modules/media.sh: the compose file it writes. Jellyfin published on the LAN or through Caddy,
# apps routed through VPN tunnels (gluetun), and refusing to start an app whose tunnel is missing.
# Docker is a stub; where a real `docker compose` exists, the generated files are validated with it.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
REAL_DOCKER="$(command -v docker || true)"
mkdir -p "$T/bin" "$T/caddy/conf.d"
cat >"$T/bin/docker" <<EOS
#!/usr/bin/env bash
echo "\$*" >>"$T/docker.log"
exit 0
EOS
printf '#!/bin/sh\nexit 0\n' >"$T/bin/caddy"; printf '#!/bin/sh\necho "systemctl $*" >>"%s/docker.log"\n' "$T" >"$T/bin/systemctl"
chmod +x "$T/bin/"*
printf 'import %s/caddy/conf.d/*.caddy\n' "$T" >"$T/caddy/Caddyfile"

# run_media [VAR=value ...] : module_media in a scratch tree; the compose file ends up in $C
C="$T/appdata/stack/compose.yaml"
run_media() (
  set -Eeuo pipefail
  export PATH="$T/bin:$PATH" DRY_RUN=0 ASSUME_YES=1 FORGE_DIR="$HERE" BACKUP_DIR="$T/backups" CADDY_DIR="$T/caddy"
  ADMIN_USER="$(id -un)"
  export MEDIA_ROOT="$T/media" MEDIA_CONFIG_ROOT="$T/appdata" TUNNELS_DIR="$T/tunnels" ADMIN_USER TIMEZONE=UTC
  export MEDIA_SERVICES="jellyfin,sonarr,qbittorrent,prowlarr" CURRENT_MODULE=media
  for kv in "$@"; do export "${kv?}"; done
  # shellcheck disable=SC1091
  . "$HERE/lib/common.sh"; detect_os
  # shellcheck disable=SC1091
  . "$HERE/modules/media.sh"
  module_media
)
# yq-free checks: the block of one service in the compose file
svc() { awk -v s="  $1:" '$0 == s { f = 1; print; next } f && /^  [a-z]/ { exit } f { print }' "$C"; }
validate() {
  if [[ -n "$REAL_DOCKER" ]] && "$REAL_DOCKER" compose version >/dev/null 2>&1; then
    "$REAL_DOCKER" compose -f "$C" config -q 2>"$T/cfg.err" && ok "$1: docker compose accepts it" || { bad "$1: docker compose rejects it"; cat "$T/cfg.err"; }
  fi
}

echo "== default: everything on localhost, nothing routed"
set +e; run_media >"$T/run1.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "default run failed"; tail "$T/run1.log"; }
grep -qx "    hostname: $(hostname -s)" <<<"$(svc jellyfin)" && ok "Jellyfin named after the server (what the apps show)" || bad "jellyfin hostname"
grep -qx '    ports: \["127.0.0.1:8096:8096"\]' <<<"$(svc jellyfin)" && ok "Jellyfin on 127.0.0.1 only" || bad "jellyfin ports: $(svc jellyfin | grep ports)"
! grep -q 'tunnel-\|network_mode' "$C" && ok "no tunnels" || bad "tunnel without a route"
validate "default"

echo "== JELLYFIN_BIND: TVs and phones on the LAN"
set +e; run_media JELLYFIN_BIND=192.168.1.20 >"$T/run2.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "LAN run failed"; tail "$T/run2.log"; }
grep -qx '    ports: \["127.0.0.1:8096:8096", "192.168.1.20:8096:8096"\]' <<<"$(svc jellyfin)" && ok "Jellyfin on localhost and the LAN address" || bad "jellyfin ports: $(svc jellyfin | grep ports)"
grep -qx '    ports: \["127.0.0.1:8989:8989"\]' <<<"$(svc sonarr)" && ok "the other apps stay on localhost" || bad "sonarr ports"
grep -q "Jellyfin also at http://192.168.1.20:8096" "$T/run2.log" && ok "says where to find it" || bad "no address in the log"
echo "== Jellyfin discovery on the LAN (udp/7359, answered on the host)"
cat >"$T/bin/ip" <<'EOS'
#!/bin/sh
case "$*" in *"route show"*) echo "192.168.1.0/24 dev eth0 proto kernel scope link src 192.168.1.20" ;; esac
EOS
printf '#!/bin/sh\necho "ufw $*" >>"%s/docker.log"\n' "$T" >"$T/bin/ufw"; chmod +x "$T/bin/ip" "$T/bin/ufw"
: >"$T/docker.log"; set +e; run_media JELLYFIN_BIND=192.168.1.20 MEDIA_SYSROOT="$T/sys" >"$T/rd.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "discovery run failed"; tail "$T/rd.log"; }
grep -qx 'JF_ADDRESS=http://192.168.1.20:8096' "$T/sys/etc/serverforge/media/discovery.env" && [[ -x "$T/sys/usr/local/sbin/sf-jellyfin-discovery" ]] \
  && grep -q '^DynamicUser=yes' "$T/sys/etc/systemd/system/sf-jellyfin-discovery.service" && ok "discovery: responder, settings and a locked-down unit" || bad "discovery files"
grep -qx 'ufw allow from 192.168.1.0/24 to any port 7359 proto udp comment jellyfin discovery' "$T/docker.log" && ok "discovery: udp/7359 open to the LAN only" || bad "ufw: $(grep ufw "$T/docker.log")"
: >"$T/docker.log"; run_media JELLYFIN_BIND=192.168.1.20 JELLYFIN_DISCOVERY=no MEDIA_SYSROOT="$T/sys" >/dev/null 2>&1
[[ ! -e "$T/sys/etc/systemd/system/sf-jellyfin-discovery.service" ]] && grep -qx 'ufw delete allow from 192.168.1.0/24 to any port 7359 proto udp' "$T/docker.log" \
  && ok "JELLYFIN_DISCOVERY=no takes it out, firewall rule too" || bad "discovery not removed: $(cat "$T/docker.log")"
run_media MEDIA_SYSROOT="$T/sys" >/dev/null 2>&1; [[ ! -e "$T/sys/etc/serverforge/media/discovery.env" ]] && ok "Jellyfin on localhost only: no discovery" || bad "discovery without LAN"
rm -f "$T/bin/ip" "$T/bin/ufw"
set +e; run_media JELLYFIN_BIND=0.0.0.0 >"$T/run3.log" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -q "internet" "$T/run3.log" && ok "0.0.0.0 refused (Docker would bypass the firewall)" || bad "0.0.0.0 accepted"

echo "== Jellyseerr is Seerr now"
set +e; run_media MEDIA_SERVICES="jellyfin,sonarr,jellyseerr" >"$T/js.log" 2>&1; rc=$?; set -e
js="$(svc jellyseerr)"
[[ $rc -eq 0 ]] && grep -q 'image: ghcr.io/seerr-team/seerr:v3' <<<"$js" && grep -q 'init: true' <<<"$js" && grep -q '"127.0.0.1:5055:5055"' <<<"$js" \
  && ok "jellyseerr runs Seerr (its maintained successor), pinned, with an init process, same port" || bad "jellyseerr: rc=$rc $js $(tail -3 "$T/js.log")"

echo "== JELLYFIN_DOMAIN: HTTPS through Caddy"
set +e; run_media JELLYFIN_DOMAIN=watch.example.com >"$T/run4.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "domain run failed"; tail "$T/run4.log"; }
grep -q 'reverse_proxy 127.0.0.1:8096' "$T/caddy/conf.d/jellyfin.caddy" 2>/dev/null && grep -q '^watch.example.com {' "$T/caddy/conf.d/jellyfin.caddy" && ok "Caddy site for the domain" || bad "no Caddy site"
set +e; run_media >"$T/run5.log" 2>&1; set -e
[[ ! -e "$T/caddy/conf.d/jellyfin.caddy" ]] && ok "site removed again when the domain is unset" || bad "stale Caddy site"

echo "== routes: a tunnel that is not configured stops the module (fail closed)"
cp "$C" "$T/before.yaml"; : >"$T/docker.log"
set +e; run_media MEDIA_ROUTES="qbittorrent=proton" >"$T/run6.log" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -q "Not starting qbittorrent without its VPN" "$T/run6.log" && ok "refused, and says why" || { bad "ran without a tunnel (rc=$rc)"; tail "$T/run6.log"; }
cmp -s "$C" "$T/before.yaml" && ! grep -q "up -d" "$T/docker.log" && ok "compose file and containers untouched" || bad "changed things anyway"
[[ "$(stat -c %a "$T/tunnels/proton.env")" == 600 ]] && grep -q 'VPN_SERVICE_PROVIDER=protonvpn' "$T/tunnels/proton.env" && ok "root-only template written to fill in" || bad "no template"

echo "== routes: qbittorrent through 'proton', sonarr through 'home'"
printf 'VPN_SERVICE_PROVIDER=protonvpn\nVPN_TYPE=wireguard\nWIREGUARD_PRIVATE_KEY=x\n' >"$T/tunnels/proton.env"
printf 'VPN_SERVICE_PROVIDER=custom\nVPN_TYPE=wireguard\n' >"$T/tunnels/home.env"
set +e; run_media MEDIA_ROUTES="qbittorrent=proton sonarr=home prowlarr=direct" >"$T/run7.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "routed run failed"; tail "$T/run7.log"; }
q="$(svc qbittorrent)"
grep -q 'network_mode: "service:tunnel-proton"' <<<"$q" && ! grep -q 'ports:' <<<"$q" && ok "qbittorrent shares the tunnel's network, no ports of its own" || bad "qbittorrent: $q"
grep -q 'condition: service_healthy' <<<"$q" && grep -q 'restart: true' <<<"$q" && ok "starts after the tunnel is up, restarts with it" || bad "depends_on"
p="$(svc tunnel-proton)"
A="$T/appdata/stack/gluetun-auth.toml"
grep -q "$A:/gluetun/auth/config.toml:ro" <<<"$p" && grep -qx 'routes = \["GET /v1/publicip/ip", "GET /v1/vpn/status"\]' "$A" && grep -qx 'auth = "none"' "$A" \
  && ok "gluetun control server: only the two read routes open (dashboard), nothing else" || bad "gluetun auth: $(cat "$A" 2>&1)"
grep -q 'image: qmcgaw/gluetun:v' <<<"$p" && grep -q 'cap_add: \[NET_ADMIN\]' <<<"$p" && grep -q "env_file: \[\"$T/tunnels/proton.env\"\]" <<<"$p" && ok "tunnel: pinned gluetun, NET_ADMIN, its settings file" || bad "tunnel-proton: $p"
! grep -q 'VPN_PORT_FORWARDING_UP_COMMAND' "$C" && ok "no port forwarding asked: no port command" || bad "port command without forwarding"
printf 'VPN_SERVICE_PROVIDER=protonvpn\nVPN_TYPE=wireguard\nWIREGUARD_PRIVATE_KEY=x\nVPN_PORT_FORWARDING=on\n' >"$T/tunnels/proton.env"
set +e; run_media MEDIA_ROUTES="qbittorrent=proton sonarr=home" >/dev/null 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || bad "port forwarding run failed"
pp="$(svc tunnel-proton)"; ph="$(svc tunnel-home)"
grep -q 'VPN_PORT_FORWARDING_UP_COMMAND: "/bin/sh /gluetun/sf-qbit-port.sh up {{PORT}} {{VPN_INTERFACE}}"' <<<"$pp" && grep -q 'VPN_PORT_FORWARDING_DOWN_COMMAND: "/bin/sh /gluetun/sf-qbit-port.sh down"' <<<"$pp" && grep -q "$T/appdata/stack/qbit-port.sh:/gluetun/sf-qbit-port.sh:ro" <<<"$pp" \
  && ! grep -q PORT_FORWARDING_UP <<<"$ph" && ok "forwarded port: the tunnel qBittorrent uses sets its listening port (only that one)" || bad "pf: $pp"
mkdir -p "$T/pfbin"; printf '#!/bin/sh\necho "$*" >>"%s/wget.log"\n' "$T" >"$T/pfbin/wget"; chmod +x "$T/pfbin/wget"
PATH="$T/pfbin:$PATH" sh "$T/appdata/stack/qbit-port.sh" up 51413 tun0 >/dev/null
grep -q 'listen_port":51413,"current_network_interface":"tun0","upnp":false,"random_port":false' "$T/wget.log" && grep -q 'http://127.0.0.1:8080/api/v2/app/setPreferences' "$T/wget.log" \
  && ok "up: the forwarded port, on the VPN interface, no UPnP, no random port" || bad "script: $(cat "$T/wget.log")"
PATH="$T/pfbin:$PATH" sh "$T/appdata/stack/qbit-port.sh" down >/dev/null
grep -q 'listen_port":0,"current_network_interface":"lo"' "$T/wget.log" && ok "down: port reset (qBittorrent takes it again after a reconnect)" || bad "down: $(tail -1 "$T/wget.log")"
set +e; sh "$T/appdata/stack/qbit-port.sh" up "" >/dev/null 2>&1; rc=$?; set -e; [[ $rc -ne 0 ]] && ok "no port: refused" || bad "empty port accepted"
printf 'VPN_SERVICE_PROVIDER=protonvpn\nVPN_TYPE=wireguard\nWIREGUARD_PRIVATE_KEY=x\n' >"$T/tunnels/proton.env"
set +e; run_media MEDIA_ROUTES="qbittorrent=proton sonarr=home" >"$T/pf-off.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "run after port forwarding off failed"; tail -5 "$T/pf-off.log"; }
grep -q 'ports: \["127.0.0.1:8080:8080"\]' <<<"$p" && grep -q 'aliases: \[qbittorrent\]' <<<"$p" && grep -q 'FIREWALL_INPUT_PORTS: "8080"' <<<"$p" \
  && ok "tunnel publishes qBittorrent's UI and answers to its name (the *arrs still reach qbittorrent:8080)" || bad "tunnel ports/alias: $p"
grep -q 'network_mode: "service:tunnel-home"' <<<"$(svc sonarr)" && grep -q 'aliases: \[sonarr\]' <<<"$(svc tunnel-home)" && ok "a second tunnel for another app" || bad "tunnel-home"
grep -q 'ports: \["127.0.0.1:9696:9696"\]' <<<"$(svc prowlarr)" && ok "'direct' leaves an app as it is" || bad "prowlarr"
grep -q "qbittorrent goes out through tunnel 'proton'" "$T/run7.log" && ok "the log says where each app goes out" || bad "no routing log"
grep -q "up -d --remove-orphans" "$T/docker.log" && ok "old containers removed when routes change" || bad "no --remove-orphans"
validate "routed"
cp "$C" "$T/routed.yaml"
set +e; run_media MEDIA_ROUTES="sonarr=home qbittorrent=proton" >"$T/order.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "reordered routes run failed"; tail -5 "$T/order.log"; }
cmp -s "$C" "$T/routed.yaml" && ok "same routes in another order: same file (no needless restarts)" || bad "file changed with the order"

echo "== a routed Jellyfin keeps its LAN address (published by the tunnel)"
# not in an "||" list: there bash ignores errexit, and a module that dies on it would look fine
set +e; run_media MEDIA_ROUTES="jellyfin=proton" JELLYFIN_BIND=192.168.1.20 >"$T/rj.log" 2>&1; rc=$?; set -e
[[ $rc -eq 0 ]] && ok "routed Jellyfin: the module runs to the end under errexit" || { bad "routed jellyfin run failed"; tail -3 "$T/rj.log"; }
grep -q 'ports: \["127.0.0.1:8096:8096", "192.168.1.20:8096:8096"\]' <<<"$(svc tunnel-proton)" && ok "tunnel publishes both addresses" || bad "routed jellyfin ports: $(svc tunnel-proton | grep ports)"

echo "== pinning an app's image"
set +e; run_media MEDIA_IMAGE_QBITTORRENT="lscr.io/linuxserver/qbittorrent:4.6.7" >/dev/null 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || bad "pinned run failed"
grep -q 'image: lscr.io/linuxserver/qbittorrent:4.6.7' <<<"$(svc qbittorrent)" && grep -q 'image: lscr.io/linuxserver/sonarr:latest' <<<"$(svc sonarr)" && ok "MEDIA_IMAGE_QBITTORRENT pins qBittorrent, the rest unchanged" || bad "pin: $(svc qbittorrent | grep image)"
set +e; run_media MEDIA_IMAGE_SONARR='x; rm -rf /' >/dev/null 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && ok "a malformed image name is refused" || bad "malformed image accepted"

echo "== Navidrome (music for phones)"
set +e; run_media MEDIA_SERVICES="jellyfin,lidarr,navidrome" NAVIDROME_BIND=192.168.1.20 >"$T/nd.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "navidrome run failed"; tail "$T/nd.log"; }
n="$(svc navidrome)"
grep -q "user: \"$(id -u):$(id -g)\"" <<<"$n" && grep -q "      - $T/media/music:/music:ro" <<<"$n" && ok "runs as the media user, music read-only" || bad "navidrome: $n"
grep -q 'ports: \["127.0.0.1:4533:4533", "192.168.1.20:4533:4533"\]' <<<"$n" && ok "on localhost and the LAN address" || bad "navidrome ports"
grep -q 'ND_ENABLEINSIGHTSCOLLECTOR: "false"' <<<"$n" && ok "usage statistics to the Navidrome project off" || bad "insights collector"
validate "with Navidrome"
run_media MEDIA_SERVICES="jellyfin,navidrome" NAVIDROME_DOMAIN=music.example.com >/dev/null 2>&1
grep -q '^music.example.com {' "$T/caddy/conf.d/navidrome.caddy" 2>/dev/null && grep -q 'reverse_proxy 127.0.0.1:4533' "$T/caddy/conf.d/navidrome.caddy" && ok "NAVIDROME_DOMAIN: Caddy site" || bad "navidrome caddy"
run_media >/dev/null 2>&1
[[ ! -e "$T/caddy/conf.d/navidrome.caddy" ]] && ok "site removed with Navidrome" || bad "stale navidrome site"

echo "== Unpackerr and Audiobookshelf"
set +e; run_media MEDIA_SERVICES="jellyfin,sonarr,unpackerr,audiobookshelf" >"$T/ua.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "run failed"; tail "$T/ua.log"; }
[[ "$(stat -c %a "$T/appdata/unpackerr/unpackerr.env" 2>/dev/null)" == 600 ]] && grep -q "env_file: \[\"$T/appdata/unpackerr/unpackerr.env\"\]" <<<"$(svc unpackerr)" \
  && ok "unpackerr: a root-only settings file for its keys (medialink fills it in)" || bad "unpackerr: $(svc unpackerr)"
grep -q 'ports: \["127.0.0.1:13378:80"\]' <<<"$(svc audiobookshelf)" && grep -q "      - $T/media/audiobooks:/audiobooks" <<<"$(svc audiobookshelf)" && [[ -d "$T/media/podcasts" ]] \
  && ok "audiobookshelf: localhost port, audiobooks and podcasts folders" || bad "audiobookshelf: $(svc audiobookshelf)"
set +e; run_media MEDIA_SERVICES="jellyfin,jellystat" >"$T/js.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "jellystat run failed"; tail "$T/js.log"; }
js_env="$T/appdata/jellystat/jellystat.env"
grep -q 'ports: \["127.0.0.1:3003:3000"\]' <<<"$(svc jellystat)" && grep -q "condition: service_healthy" <<<"$(svc jellystat)" && grep -q "pg_isready" <<<"$(svc jellystat-db)" \
  && [[ "$(stat -c %a "$js_env")" == 600 ]] && grep -qE '^POSTGRES_PASSWORD=[0-9a-f]{48}$' "$js_env" && grep -qE '^JWT_SECRET=[0-9a-f]{64}$' "$js_env" \
  && ! grep -q "$(sed -n 's/^POSTGRES_PASSWORD=//p' "$js_env")" "$T/appdata/stack/compose.yaml" \
  && ok "jellystat: localhost port, starts once its Postgres answers, secrets in a 0600 env file (not in the compose file)" || bad "jellystat: $(svc jellystat) $(ls -l "$js_env" 2>&1)"
pw1="$(cat "$js_env")"; run_media MEDIA_SERVICES="jellyfin,jellystat" >/dev/null 2>&1; [[ "$(cat "$js_env")" == "$pw1" ]] && ok "jellystat: its secrets made once (a re-run keeps them)" || bad "jellystat secrets changed"
set +e; run_media MEDIA_SERVICES="jellyfin,jellystat" MEDIA_ROUTES="jellystat=proton" >"$T/jsr.log" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -q "jellystat only talks to Jellyfin" "$T/jsr.log" && ok "jellystat through a tunnel: refused (nothing to route)" || bad "jellystat routed: rc=$rc"
validate "with Unpackerr and Audiobookshelf"
set +e; run_media MEDIA_SERVICES="jellyfin,audiobookshelf" MEDIA_ROUTES="audiobookshelf=proton" >/dev/null 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || bad "routed audiobookshelf run failed"
grep -q 'ports: \["127.0.0.1:13378:80"\]' <<<"$(svc tunnel-proton)" && ok "a routed audiobookshelf keeps its 13378:80 mapping" || bad "routed abs ports: $(svc tunnel-proton | grep ports)"

echo "== medialib installed: the *arr apps get its hook"
mkdir -p "$T/appdata/medialib" && printf '#!/bin/sh\n' >"$T/appdata/medialib/hook.sh"
set +e; run_media >/dev/null 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || bad "run with medialib failed"
grep -q "      - $T/appdata/medialib/hook.sh:/medialib-hook.sh:ro" <<<"$(svc sonarr)" && ok "hook mounted into Sonarr" || bad "no hook in sonarr"
! grep -q "medialib-hook" <<<"$(svc jellyfin)$(svc qbittorrent)" && ok "only the *arr apps get it" || bad "hook mounted elsewhere"
validate "with the medialib hook"
rm -rf "${T:?}/appdata/medialib"

echo "== bad routes"
for r in "qbittorrent" "qbittorrent=Proton" "nosuchapp=proton" "radarr=proton"; do
  set +e; run_media MEDIA_ROUTES="$r" >"$T/bad.log" 2>&1; rc=$?; set -e
  [[ $rc -ne 0 ]] && grep -q "MEDIA_ROUTES" "$T/bad.log" && ok "refused: $r" || bad "accepted: $r"
done

echo "== the GPU for Jellyfin"
mkdir -p "$T/gpu" "$T/dri"
echo '{"vendor":"nvidia","method":"nvenc","device":"/dev/nvidia0"}' >"$T/gpu/gpu.json"
set +e; run_media GPU_ETC="$T/gpu" MEDIA_DRI="$T/dri" >"$T/gpu1.log" 2>&1; rc=$?; set -e
j="$(svc jellyfin)"
[[ $rc -eq 0 ]] && grep -q "driver: nvidia" <<<"$j" && grep -q "capabilities: \[gpu, compute, utility, video\]" <<<"$j" && ! grep -q "/dev/dri" <<<"$j" \
  && ok "an NVIDIA card: Jellyfin gets it through Docker's GPU request, not /dev/dri" || bad "nvidia compose: $j"
echo '{"vendor":"intel","method":"qsv","device":"/dev/dri/renderD128"}' >"$T/gpu/gpu.json"
run_media GPU_ETC="$T/gpu" MEDIA_DRI="$T/dri" >/dev/null 2>&1; j="$(svc jellyfin)"
grep -q -- "- /dev/dri:/dev/dri" <<<"$j" && ! grep -q "driver: nvidia" <<<"$j" && ok "Intel/AMD: the render nodes" || bad "dri compose: $j"
rm -f "$T/gpu/gpu.json"; run_media GPU_ETC="$T/gpu" MEDIA_DRI="$T/no-dri" >/dev/null 2>&1; j="$(svc jellyfin)"
! grep -qE "/dev/dri|nvidia" <<<"$j" && ok "no GPU: nothing mapped (the container would not start)" || bad "no-gpu compose: $j"

echo "== an app out through a link (MEDIA_ROUTES app=link:NAME)"
set +e; run_media MEDIA_ROUTES="sonarr=link:wan" NET_LINKS="lan=wlan0 wan=eth0" MODULES="links,media" LINKS_ROOT="$T/lr" >"$T/eg1.log" 2>&1; rc=$?; set -e
[[ $rc -eq 0 ]] && grep -qx "EGRESS=sonarr=media-sonarr-1:wan" "$T/lr/etc/serverforge/links/egress.env" && ! grep -q "network_mode" <<<"$(svc sonarr)" \
  && ok "Sonarr's container handed to sf-links for the wan link (no tunnel, its own network)" || { bad "egress: rc=$rc"; tail -3 "$T/eg1.log"; }
set +e; run_media MEDIA_ROUTES="sonarr=link:wifi" NET_LINKS="lan=wlan0 wan=eth0" MODULES="links,media" LINKS_ROOT="$T/lr" >"$T/eg2.log" 2>&1; r1=$?
run_media MEDIA_ROUTES="sonarr=link:wan" NET_LINKS="lan=wlan0 wan=eth0" MODULES="media" LINKS_ROOT="$T/lr" >"$T/eg3.log" 2>&1; r2=$?; set -e
[[ $r1 -ne 0 && $r2 -ne 0 ]] && grep -q "'wifi' is not one of NET_LINKS" "$T/eg2.log" && grep -q "needs the links module" "$T/eg3.log" \
  && ok "refused: a link that is not in NET_LINKS, or without the links module" || bad "egress checks"
run_media NET_LINKS="lan=wlan0 wan=eth0" MODULES="links,media" LINKS_ROOT="$T/lr" >/dev/null 2>&1
grep -qx "EGRESS=''" "$T/lr/etc/serverforge/links/egress.env" && ok "taken out of MEDIA_ROUTES: sf-links forgets it" || bad "egress not cleared: $(cat "$T/lr/etc/serverforge/links/egress.env")"

[[ $fail -eq 0 ]] && echo "MEDIA TESTS PASSED" || { echo "MEDIA TESTS FAILED"; exit 1; }
