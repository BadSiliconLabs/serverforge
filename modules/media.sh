#!/usr/bin/env bash
# media: docker compose stack for a self-hosted media server (Jellyfin + *arr + qBittorrent, Navidrome for music), apps routable through VPN tunnels.
# Requires the docker module (installed automatically if missing).
# shellcheck shell=bash
#
# Reaching it:
#   - every UI is published on 127.0.0.1 (Docker's published ports go around the firewall);
#   - JELLYFIN_BIND="lan" also publishes Jellyfin on this server's LAN address, for TVs and phones at home;
#     the Jellyfin apps there find it by themselves (a host service answers their udp/7359 broadcast,
#     open to that LAN only; JELLYFIN_DISCOVERY="no" leaves it out);
#   - JELLYFIN_DOMAIN publishes it over HTTPS through Caddy.
#
# Routing (where an app's own traffic goes out):
#   MEDIA_ROUTES="sonarr=link:wan"     sends Sonarr's own connections out through the link "wan" (NET_LINKS,
#                                      the links module: sf-links marks them for that link's routing table)
#   MEDIA_ROUTES="qbittorrent=proton"  sends qBittorrent through the tunnel "proton": a gluetun
#   container (ProtonVPN, Mullvad, PIA, ... or any WireGuard/OpenVPN server of your own) configured by
#   $TUNNELS_DIR/proton.env. The app shares the tunnel's network: if the tunnel is down, the app has
#   no connection at all (gluetun's firewall is the kill switch). Apps without a route go out directly.
#   A route to a tunnel that is not configured stops the module: the app is never started unprotected.

# the gluetun release the tunnels run (pinned: its settings change between versions)
MEDIA_GLUETUN_IMAGE_DEFAULT="qmcgaw/gluetun:v3.40.0"

# _media_tunnel_template FILE : a commented starting point for a tunnel's settings (root-only)
_media_tunnel_template() {
  install -d -m 0700 "$(dirname "$1")"
  ( umask 077; cat >"$1" <<'EOF'
# A VPN tunnel for serverforge's media apps (MEDIA_ROUTES="app=<this file's name>").
# These are gluetun settings: https://github.com/qdm12/gluetun-wiki (one page per provider).
# Uncomment ONE block and fill it in, then:  sudo ./setup.sh -c config.env -m media
# This file holds your VPN credentials: keep it root-only (chmod 600).

# --- ProtonVPN (WireGuard; key from account.protonvpn.com > WireGuard; port forwarding needs a paid plan) ---
# VPN_SERVICE_PROVIDER=protonvpn
# VPN_TYPE=wireguard
# WIREGUARD_PRIVATE_KEY=
# SERVER_COUNTRIES=Switzerland
# PORT_FORWARD_ONLY=on
# VPN_PORT_FORWARDING=on      (with qBittorrent routed here, serverforge keeps its listening port on the forwarded one)

# --- Mullvad (WireGuard) ---
# VPN_SERVICE_PROVIDER=mullvad
# VPN_TYPE=wireguard
# WIREGUARD_PRIVATE_KEY=
# WIREGUARD_ADDRESSES=10.64.0.2/32
# SERVER_CITIES=Amsterdam

# --- your own WireGuard server (a VPS, your office, serverforge's vpn module elsewhere) ---
# VPN_SERVICE_PROVIDER=custom
# VPN_TYPE=wireguard
# WIREGUARD_ENDPOINT_IP=203.0.113.10
# WIREGUARD_ENDPOINT_PORT=51820
# WIREGUARD_PUBLIC_KEY=
# WIREGUARD_PRIVATE_KEY=
# WIREGUARD_PRESHARED_KEY=
# WIREGUARD_ADDRESSES=10.8.0.5/32
EOF
  )
}

# _media_tunnel_ok FILE : the tunnel file exists and names a provider
_media_tunnel_ok() { [[ -f "$1" ]] && grep -qE '^[[:space:]]*VPN_SERVICE_PROVIDER=[^[:space:]]' "$1"; }

module_media() {
  cfg MEDIA_ROOT "/srv/media"
  cfg MEDIA_CONFIG_ROOT "/srv/appdata"
  cfg MEDIA_SERVICES "jellyfin,sonarr,radarr,prowlarr,qbittorrent,sabnzbd"
  cfg MEDIA_TZ "$TIMEZONE"
  cfg JELLYFIN_BIND "127.0.0.1"
  cfg JELLYFIN_DOMAIN ""
  cfg JELLYFIN_DISCOVERY "yes"
  [[ "$JELLYFIN_DISCOVERY" =~ ^(yes|no)$ ]] || die "JELLYFIN_DISCOVERY must be yes or no"
  cfg NAVIDROME_BIND "127.0.0.1"
  cfg NAVIDROME_DOMAIN ""
  cfg MEDIA_ROUTES ""
  cfg TUNNELS_DIR "/etc/serverforge/tunnels"
  cfg MEDIA_GLUETUN_IMAGE "$MEDIA_GLUETUN_IMAGE_DEFAULT"

  _svc_enabled() { [[ ",${MEDIA_SERVICES// /}," == *",$1,"* ]]; }
  # _img APP DEFAULT : MEDIA_IMAGE_<APP> pins an app to an image/version you trust (e.g. a known-good
  # qBittorrent), otherwise the default
  _img() { local v="MEDIA_IMAGE_${1^^}"; v="${!v:-}"; printf '%s' "${v:-$2}"; }
  # checked here, not in _img: a die inside $(...) would only end that subshell
  local iv
  for iv in $(compgen -v MEDIA_IMAGE_ || true); do
    [[ "$iv" == MEDIA_IMAGE_ ]] && continue
    [[ -z "${!iv}" || "${!iv}" =~ ^[A-Za-z0-9./:@_-]+$ ]] || die "$iv: '${!iv}' is not an image name"
  done

  local known=" jellyfin sonarr radarr lidarr prowlarr bazarr qbittorrent sabnzbd flaresolverr jellyseerr navidrome unpackerr audiobookshelf jellystat "
  local s d
  for s in ${MEDIA_SERVICES//,/ }; do
    [[ "$known" == *" $s "* ]] || die "unknown service in MEDIA_SERVICES: '$s' (known:$known)"
  done

  # ---- where Jellyfin is published ----
  [[ -z "$JELLYFIN_DOMAIN" ]] || valid_hostname "$JELLYFIN_DOMAIN" || die "JELLYFIN_DOMAIN '$JELLYFIN_DOMAIN' is not a valid domain name"
  local jf_ip nd_ip
  jf_ip="$(publish_ip "$JELLYFIN_BIND")"
  [[ -z "$NAVIDROME_DOMAIN" ]] || valid_hostname "$NAVIDROME_DOMAIN" || die "NAVIDROME_DOMAIN '$NAVIDROME_DOMAIN' is not a valid domain name"
  nd_ip="$(publish_ip "$NAVIDROME_BIND")"

  # ---- EXPOSE_<app> (links module): published on all IPv4 addresses, filtered per link by sf-links.
  # Only when the links module has the filter in place for that app; never open without it.
  local links_env="${MEDIA_LINKS_ENV:-/etc/serverforge/links/links.env}" exposed=" " var a
  for var in $(compgen -v EXPOSE_ || true); do
    a="${var#EXPOSE_}"
    [[ -n "${!var}" ]] && _svc_enabled "$a" || continue
    # shellcheck disable=SC1090
    ( set +u; . "$links_env" 2>/dev/null && [[ " ${EXPOSE:-} " == *" $a="* ]] ) \
      || die "$var is set, but the links module has not set up its filter: add 'links' to MODULES (it runs before media) and NET_LINKS"
    exposed+="$a "
  done

  # ---- routes: app -> tunnel ----
  local -A route=()
  local -A tun_ports=() tun_alias=()
  local r app tun tunnels=()
  local egress="" l
  for r in $MEDIA_ROUTES; do
    [[ "$r" =~ ^([a-z]+)=(link:[a-z][a-z0-9]{0,9}|[a-z0-9][a-z0-9-]{0,30})$ ]] || die "MEDIA_ROUTES: '$r' is not app=tunnel or app=link:NAME (e.g. qbittorrent=proton, sonarr=link:wan)"
    app="${BASH_REMATCH[1]}" tun="${BASH_REMATCH[2]}"
    [[ "$known" == *" $app "* ]] || die "MEDIA_ROUTES: unknown app '$app'"
    _svc_enabled "$app" || die "MEDIA_ROUTES: '$app' is not in MEDIA_SERVICES"
    [[ "$app" != jellystat ]] || die "MEDIA_ROUTES: jellystat only talks to Jellyfin here, it has nothing to route"
    [[ "$tun" == direct ]] && continue
    if [[ "$tun" == link:* ]]; then
      l="${tun#link:}"
      [[ " ${NET_LINKS:-} " =~ [[:space:]]$l= ]] || die "MEDIA_ROUTES: '$app=link:$l': '$l' is not one of NET_LINKS (the links module names the connections)"
      [[ ",${SF_CONFIG_MODULES:-${MODULES:-links}}," == *",links,"* ]] || die "MEDIA_ROUTES: '$app=link:$l' needs the links module (add links to MODULES)"
      egress+="$app=media-$app-1:$l "
      continue
    fi
    route[$app]="$tun"
    [[ " ${tunnels[*]} " == *" $tun "* ]] || tunnels+=("$tun")
  done
  if [[ ${#tunnels[@]} -gt 0 ]]; then mapfile -t tunnels < <(printf '%s\n' "${tunnels[@]}" | sort); fi
  # app=link:NAME: sf-links (the links module) marks those containers' connections for the link's table
  local egress_env="${LINKS_ROOT:-}/etc/serverforge/links/egress.env"
  if [[ -n "$egress" || -e "$egress_env" ]]; then
    run install -d -m 0755 "$(dirname "$egress_env")"
    write_file "$egress_env" 0644 <<EOF
# managed by serverforge (media): MEDIA_ROUTES=app=link:NAME, read by sf-links every round
EGRESS=$(printf '%q' "$(trim "$egress")")
EOF
    if [[ "$FILE_CHANGED" -eq 1 ]] && have sf-links && [[ -z "${LINKS_ROOT:-}" ]]; then run sf-links apply >/dev/null || warn "sf-links could not apply the new routes yet"; fi
  fi
  local missing=()
  for tun in "${tunnels[@]}"; do
    if ! _media_tunnel_ok "$TUNNELS_DIR/$tun.env"; then
      missing+=("$tun")
      if [[ "$DRY_RUN" != 1 && ! -e "$TUNNELS_DIR/$tun.env" ]]; then _media_tunnel_template "$TUNNELS_DIR/$tun.env"; fi
    fi
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    local apps="" a
    for a in "${!route[@]}"; do if [[ " ${missing[*]} " == *" ${route[$a]} "* ]]; then apps+=" $a"; fi; done
    if [[ "$DRY_RUN" == 1 ]]; then
      warn "tunnel(s) not configured yet: ${missing[*]} (a real run stops here until $TUNNELS_DIR/<name>.env is filled in)"
    else
      die "tunnel(s) ${missing[*]} not configured: fill in $TUNNELS_DIR/<name>.env (a commented template is there), then re-run. Not starting${apps} without its VPN."
    fi
  fi
  if [[ ${#tunnels[@]} -gt 0 && ! -e /dev/net/tun ]]; then run modprobe tun || warn "no /dev/net/tun: the VPN tunnels cannot start"; fi

  if ! have docker; then
    log "docker not found; running docker module first"
    # shellcheck disable=SC1091
    . "$FORGE_DIR/modules/docker.sh"
    module_docker
  fi

  local uid gid
  uid="${MEDIA_PUID:-$(id -u "$ADMIN_USER" 2>/dev/null || echo 1000)}"
  gid="${MEDIA_PGID:-$(id -g "$ADMIN_USER" 2>/dev/null || echo 1000)}"

  # Create what is missing and hand it to the media user. Existing directories are never re-owned:
  # a library can be terabytes, shared with other tools, or owned by someone else on purpose.
  local dirs=("$MEDIA_ROOT" "$MEDIA_ROOT"/{movies,tv,music,downloads} "$MEDIA_CONFIG_ROOT")
  _svc_enabled audiobookshelf && dirs+=("$MEDIA_ROOT/audiobooks" "$MEDIA_ROOT/podcasts")
  for s in ${MEDIA_SERVICES//,/ }; do
    [[ "$s" == "flaresolverr" ]] || dirs+=("$MEDIA_CONFIG_ROOT/$s")
  done
  _svc_enabled audiobookshelf && dirs+=("$MEDIA_CONFIG_ROOT/audiobookshelf/config" "$MEDIA_CONFIG_ROOT/audiobookshelf/metadata")
  for d in "${dirs[@]}"; do
    if [[ ! -d "$d" ]]; then
      run mkdir -p "$d"
      run chown "$uid:$gid" "$d"
    fi
  done

  local stack_dir="$MEDIA_CONFIG_ROOT/stack"
  run mkdir -p "$stack_dir"

  # medialib (when installed): the *arr apps run its hook on every import, upgrade, rename and delete
  local hookvol="" hook="${MEDIALIB_DIR:-$MEDIA_CONFIG_ROOT/medialib}/hook.sh"
  [[ -f "$hook" ]] && hookvol="      - $hook:/medialib-hook.sh:ro"

  # _net APP HOST_PORT CONTAINER_PORT [EXTRA_IP] : the app's ports, or, when it is routed, its tunnel
  # (the tunnel publishes the app's port and answers to the app's name, so nothing else changes)
  _net() {
    local a="$1" hp="$2" cp="$3" ip="${4:-}" p
    p="\"127.0.0.1:$hp:$cp\""
    [[ -n "$ip" && "$ip" != 127.0.0.1 ]] && p+=", \"$ip:$hp:$cp\""
    # exposed through the links module: every IPv4 address (IPv6 stays off), sf-links filters per link
    [[ "$exposed" == *" $a "* ]] && p="\"0.0.0.0:$hp:$cp\""
    if [[ -n "${route[$a]:-}" ]]; then
      printf '    network_mode: "service:tunnel-%s"\n    depends_on:\n      tunnel-%s:\n        condition: service_healthy\n        restart: true' "${route[$a]}" "${route[$a]}"
    else
      printf '    ports: [%s]' "$p"
    fi
  }

  local compose=""
  compose+="# managed by serverforge. Edit MEDIA_SERVICES / MEDIA_ROUTES / JELLYFIN_BIND in config and re-run to change.
name: media
x-common: &common
  restart: unless-stopped
  environment: &env
    PUID: \"$uid\"
    PGID: \"$gid\"
    TZ: \"$MEDIA_TZ\"
services:
"
  # Ports bind to 127.0.0.1 so Docker cannot bypass the firewall; expose via Caddy, the LAN bind or VPN.
  if _svc_enabled jellyfin; then compose+="  jellyfin:
    image: $(_img jellyfin lscr.io/linuxserver/jellyfin:latest)
    <<: *common
$(_net jellyfin 8096 8096 "$( [[ -z "$JELLYFIN_DOMAIN" ]] && echo "$jf_ip")")$( [[ -z "${route[jellyfin]:-}" ]] && printf '\n    hostname: %s' "$(hostname -s 2>/dev/null || echo jellyfin)" || true)
    volumes:
      - $MEDIA_CONFIG_ROOT/jellyfin:/config
      - $MEDIA_ROOT:/data
"; fi
  # hardware transcoding: an NVIDIA card through Docker's GPU request (the gpu module set up the container
  # toolkit), else the render nodes when the host has them (otherwise the container would not start)
  if _svc_enabled jellyfin && [[ "$(jq -r '.vendor // empty' "${GPU_ETC:-/etc/serverforge/gpu}/gpu.json" 2>/dev/null)" == nvidia ]]; then compose+="    deploy:
      resources:
        reservations:
          devices:
            - driver: nvidia
              count: all
              capabilities: [gpu, compute, utility, video]
"; elif _svc_enabled jellyfin && [[ -e "${MEDIA_DRI:-/dev/dri}" ]]; then compose+="    devices:
      - /dev/dri:/dev/dri
"; fi
  if _svc_enabled sonarr; then compose+="  sonarr:
    image: $(_img sonarr lscr.io/linuxserver/sonarr:latest)
    <<: *common
$(_net sonarr 8989 8989)
    volumes:
      - $MEDIA_CONFIG_ROOT/sonarr:/config
      - $MEDIA_ROOT:/data
$hookvol
"; fi
  if _svc_enabled radarr; then compose+="  radarr:
    image: $(_img radarr lscr.io/linuxserver/radarr:latest)
    <<: *common
$(_net radarr 7878 7878)
    volumes:
      - $MEDIA_CONFIG_ROOT/radarr:/config
      - $MEDIA_ROOT:/data
$hookvol
"; fi
  if _svc_enabled lidarr; then compose+="  lidarr:
    image: $(_img lidarr lscr.io/linuxserver/lidarr:latest)
    <<: *common
$(_net lidarr 8686 8686)
    volumes:
      - $MEDIA_CONFIG_ROOT/lidarr:/config
      - $MEDIA_ROOT:/data
$hookvol
"; fi
  if _svc_enabled prowlarr; then compose+="  prowlarr:
    image: $(_img prowlarr lscr.io/linuxserver/prowlarr:latest)
    <<: *common
$(_net prowlarr 9696 9696)
    volumes:
      - $MEDIA_CONFIG_ROOT/prowlarr:/config
"; fi
  if _svc_enabled bazarr; then compose+="  bazarr:
    image: $(_img bazarr lscr.io/linuxserver/bazarr:latest)
    <<: *common
$(_net bazarr 6767 6767)
    volumes:
      - $MEDIA_CONFIG_ROOT/bazarr:/config
      - $MEDIA_ROOT:/data
"; fi
  if _svc_enabled qbittorrent; then compose+="  qbittorrent:
    image: $(_img qbittorrent lscr.io/linuxserver/qbittorrent:latest)
    <<: *common
$(_net qbittorrent 8080 8080)
    environment:
      <<: *env
      WEBUI_PORT: \"8080\"
    volumes:
      - $MEDIA_CONFIG_ROOT/qbittorrent:/config
      - $MEDIA_ROOT/downloads:/data/downloads
"; fi
  if _svc_enabled sabnzbd; then compose+="  sabnzbd:
    image: $(_img sabnzbd lscr.io/linuxserver/sabnzbd:latest)
    <<: *common
$(_net sabnzbd 8085 8080)
    volumes:
      - $MEDIA_CONFIG_ROOT/sabnzbd:/config
      - $MEDIA_ROOT/downloads:/data/downloads
"; fi
  if _svc_enabled flaresolverr; then compose+="  flaresolverr:
    image: $(_img flaresolverr ghcr.io/flaresolverr/flaresolverr:latest)
    restart: unless-stopped
$(_net flaresolverr 8191 8191)
    environment:
      LOG_LEVEL: info
      TZ: \"$MEDIA_TZ\"
"; fi
  if _svc_enabled navidrome; then compose+="  navidrome:
    image: $(_img navidrome deluan/navidrome:latest)
    restart: unless-stopped
    user: \"$uid:$gid\"
$(_net navidrome 4533 4533 "$( [[ -z "$NAVIDROME_DOMAIN" ]] && echo "$nd_ip")")
    environment:
      TZ: \"$MEDIA_TZ\"
      ND_SCANSCHEDULE: \"1h\"
      ND_ENABLEINSIGHTSCOLLECTOR: \"false\"
      ND_DEFAULTREPORTREALPATH: \"false\"
    volumes:
      - $MEDIA_CONFIG_ROOT/navidrome:/data
      - $MEDIA_ROOT/music:/music:ro
"; fi
  if _svc_enabled unpackerr; then
    # its API keys come from medialink (the *arr apps create them on first start)
    if [[ ! -e "$MEDIA_CONFIG_ROOT/unpackerr/unpackerr.env" ]]; then
      run install -d -m 0755 "$MEDIA_CONFIG_ROOT/unpackerr"
      [[ "$DRY_RUN" == 1 ]] || ( umask 077; : >"$MEDIA_CONFIG_ROOT/unpackerr/unpackerr.env" )
    fi
    compose+="  unpackerr:
    image: $(_img unpackerr golift/unpackerr:latest)
    restart: unless-stopped
    user: \"$uid:$gid\"
    env_file: [\"$MEDIA_CONFIG_ROOT/unpackerr/unpackerr.env\"]
    environment:
      TZ: \"$MEDIA_TZ\"
    volumes:
      - $MEDIA_ROOT/downloads:/data/downloads
"
  fi
  if _svc_enabled audiobookshelf; then compose+="  audiobookshelf:
    image: $(_img audiobookshelf ghcr.io/advplyr/audiobookshelf:latest)
    restart: unless-stopped
    user: \"$uid:$gid\"
$(_net audiobookshelf 13378 80)
    environment:
      TZ: \"$MEDIA_TZ\"
    volumes:
      - $MEDIA_CONFIG_ROOT/audiobookshelf/config:/config
      - $MEDIA_CONFIG_ROOT/audiobookshelf/metadata:/metadata
      - $MEDIA_ROOT/audiobooks:/audiobooks
      - $MEDIA_ROOT/podcasts:/podcasts
"; fi
  # Jellystat: who watched what, and when (Jellyfin's statistics), with its own Postgres. Its database password and
  # token secret are made once, root-only (an env file, never in this file); medialink connects it to Jellyfin.
  if _svc_enabled jellystat; then
    local jsenv="$MEDIA_CONFIG_ROOT/jellystat/jellystat.env"
    run install -d -m 0755 "$MEDIA_CONFIG_ROOT/jellystat"
    run install -d -m 0700 "$MEDIA_CONFIG_ROOT/jellystat/db"
    if [[ "$DRY_RUN" != 1 && ! -s "$jsenv" ]]; then
      ( umask 077; printf 'POSTGRES_USER=jellystat\nPOSTGRES_PASSWORD=%s\nJWT_SECRET=%s\n' "$(openssl rand -hex 24)" "$(openssl rand -hex 32)" >"$jsenv" )
    fi
    compose+="  jellystat-db:
    image: $(_img jellystat_db postgres:16-alpine)
    restart: unless-stopped
    env_file: [\"$jsenv\"]
    healthcheck:
      test: [\"CMD-SHELL\", \"pg_isready -U jellystat\"]
      interval: 10s
      timeout: 5s
      retries: 10
    volumes:
      - $MEDIA_CONFIG_ROOT/jellystat/db:/var/lib/postgresql/data
  jellystat:
    image: $(_img jellystat cyfershepard/jellystat:latest)
    restart: unless-stopped
    depends_on:
      jellystat-db:
        condition: service_healthy
$(_net jellystat 3003 3000)
    env_file: [\"$jsenv\"]
    environment:
      POSTGRES_IP: jellystat-db
      POSTGRES_PORT: \"5432\"
      TZ: \"$MEDIA_TZ\"
    volumes:
      - $MEDIA_CONFIG_ROOT/jellystat/backup:/app/backend/backup-data
"
  fi
  # Jellyseerr's successor, Seerr (the same app and API; the jellyseerr image is deprecated and cannot sign in
  # to current Jellyfin). It migrates an existing Jellyseerr config by itself on first start, runs as UID 1000
  # (its config folder is handed over below) and wants an init process.
  if _svc_enabled jellyseerr; then compose+="  jellyseerr:
    image: $(_img jellyseerr ghcr.io/seerr-team/seerr:v3.5.2)
    <<: *common
    init: true
$(_net jellyseerr 5055 5055)
    volumes:
      - $MEDIA_CONFIG_ROOT/jellyseerr:/app/config
"; fi

  # each tunnel publishes the ports of the apps routed through it, and answers to their names
  # (in a fixed order, so the file only changes when the settings do)
  local port_list cport routed
  routed="$(printf '%s\n' "${!route[@]}" | sort)"
  for app in $routed; do
    tun="${route[$app]}"
    case "$app" in
      jellyfin)
        port_list="\"127.0.0.1:8096:8096\""
        if [[ -z "$JELLYFIN_DOMAIN" && "$jf_ip" != 127.0.0.1 ]]; then port_list+=", \"$jf_ip:8096:8096\""; fi ;;
      navidrome)
        port_list="\"127.0.0.1:4533:4533\""
        if [[ -z "$NAVIDROME_DOMAIN" && "$nd_ip" != 127.0.0.1 ]]; then port_list+=", \"$nd_ip:4533:4533\""; fi ;;
      sabnzbd) port_list="\"127.0.0.1:8085:8080\"" ;;
      audiobookshelf) port_list="\"127.0.0.1:13378:80\"" ;;
      *) cport="$(case "$app" in sonarr) echo 8989 ;; radarr) echo 7878 ;; lidarr) echo 8686 ;; prowlarr) echo 9696 ;;
                   bazarr) echo 6767 ;; qbittorrent) echo 8080 ;; flaresolverr) echo 8191 ;; jellyseerr) echo 5055 ;; esac)"
         port_list="\"127.0.0.1:$cport:$cport\"" ;;
    esac
    if [[ "$exposed" == *" $app "* ]]; then
      local first="${port_list%%,*}"; first="${first#\"127.0.0.1:}"
      port_list="\"0.0.0.0:$first"
    fi
    tun_ports[$tun]+="${tun_ports[$tun]:+, }$port_list"
    tun_alias[$tun]+="${tun_alias[$tun]:+, }$app"
  done
  # the port the VPN provider forwards (it changes) becomes qBittorrent's listening port: gluetun runs
  # this inside the tunnel's network, where qBittorrent answers on 127.0.0.1 (medialink lets it in)
  local pf_tun=""
  pf_tun="$(qbit_port_forwarded)" || pf_tun=""
  if [[ -n "$pf_tun" ]]; then
    write_file "$stack_dir/qbit-port.sh" 0755 <<'EOF'
#!/bin/sh
# managed by serverforge (media): gluetun runs this when the forwarded port is up (up PORT INTERFACE)
# or gone (down). qBittorrent then listens on that port, on the VPN interface only. "down" resets
# the port: without it qBittorrent does not take the same port again after a reconnect.
case "$1" in
  up)   port="$2"; ifc="${3:-tun0}"
        case "$port" in ''|*[!0-9]*) echo "sf-qbit-port: no port given" >&2; exit 1 ;; esac ;;
  down) port=0; ifc=lo ;;
  *)    echo "usage: sf-qbit-port.sh up PORT [INTERFACE] | down" >&2; exit 2 ;;
esac
i=0
while [ $i -lt 20 ]; do
  wget -qO- --post-data "json={\"listen_port\":$port,\"current_network_interface\":\"$ifc\",\"upnp\":false,\"random_port\":false}" \
    http://127.0.0.1:8080/api/v2/app/setPreferences >/dev/null 2>&1 && { echo "qBittorrent: port $port on $ifc"; exit 0; }
  [ "$1" = down ] && exit 0   # qBittorrent may be stopping too
  i=$((i + 1)); sleep 6
done
echo "sf-qbit-port: qBittorrent did not take port $port" >&2
exit 1
EOF
  fi
  for tun in "${tunnels[@]}"; do
    local inports
    inports="$(grep -oE ':[0-9]+"' <<<"${tun_ports[$tun]}" | tr -d ':"' | sort -un | paste -sd, -)"
    compose+="  tunnel-$tun:
    # VPN tunnel '$tun' ($TUNNELS_DIR/$tun.env); the apps routed through it share its network
    image: $MEDIA_GLUETUN_IMAGE
    restart: unless-stopped
    cap_add: [NET_ADMIN]
    devices: [\"/dev/net/tun:/dev/net/tun\"]
    env_file: [\"$TUNNELS_DIR/$tun.env\"]
    environment:
      TZ: \"$MEDIA_TZ\"
      FIREWALL_INPUT_PORTS: \"$inports\"$( [[ "$tun" == "$pf_tun" ]] && printf '\n      VPN_PORT_FORWARDING_UP_COMMAND: "/bin/sh /gluetun/sf-qbit-port.sh up {{PORT}} {{VPN_INTERFACE}}"\n      VPN_PORT_FORWARDING_DOWN_COMMAND: "/bin/sh /gluetun/sf-qbit-port.sh down"' || true)
    volumes:
      - $stack_dir/gluetun-auth.toml:/gluetun/auth/config.toml:ro$( [[ "$tun" == "$pf_tun" ]] && printf '\n      - %s/qbit-port.sh:/gluetun/sf-qbit-port.sh:ro' "$stack_dir" || true)
    ports: [${tun_ports[$tun]}]
    networks:
      default:
        aliases: [${tun_alias[$tun]}]
"
  done

  # gluetun's control server (inside each tunnel, never published): only the two read routes the
  # dashboard asks (where the tunnel comes out, is it up) answer without a login
  if [[ -n "$routed" ]]; then
    write_file "$stack_dir/gluetun-auth.toml" 0644 <<'EOF'
# managed by serverforge (media): who may ask gluetun's control server what
[[roles]]
name = "serverforge-status"
routes = ["GET /v1/publicip/ip", "GET /v1/vpn/status"]
auth = "none"
EOF
  fi
  # Seerr runs as its own user (UID 1000): its config folder must be its own (from Jellyseerr it was root's)
  if _svc_enabled jellyseerr; then
    run install -d -m 0755 "$MEDIA_CONFIG_ROOT/jellyseerr"
    # anything in it not Seerr's (Jellyseerr ran as root: its logs and database are root's)
    if [[ "$DRY_RUN" != 1 && -n "$(find "$MEDIA_CONFIG_ROOT/jellyseerr" ! -uid 1000 -print -quit 2>/dev/null)" ]]; then
      run chown -R 1000:1000 "$MEDIA_CONFIG_ROOT/jellyseerr"
    fi
  fi
  write_file "$stack_dir/compose.yaml" 0644 < <(printf '%s' "$compose")

  if [[ "$DRY_RUN" != "1" ]]; then
    if docker compose -f "$stack_dir/compose.yaml" config -q 2>/dev/null; then
      docker compose -f "$stack_dir/compose.yaml" up -d --remove-orphans
      ok "media stack running; UIs are bound to 127.0.0.1${JELLYFIN_DOMAIN:+, Jellyfin at https://$JELLYFIN_DOMAIN}$( [[ -z "$JELLYFIN_DOMAIN" && "$jf_ip" != 127.0.0.1 ]] && echo ", Jellyfin also at http://$jf_ip:8096")$( _svc_enabled navidrome && [[ -z "$NAVIDROME_DOMAIN" && "$nd_ip" != 127.0.0.1 ]] && echo ", Navidrome also at http://$nd_ip:4533")"
    else
      warn "generated compose file failed validation: $stack_dir/compose.yaml"
      return 1
    fi
  else
    log "[dry-run] would run: docker compose -f $stack_dir/compose.yaml up -d --remove-orphans"
  fi
  for app in $routed; do log "$app goes out through tunnel '${route[$app]}' (no tunnel, no connection)"; done

  if _svc_enabled jellyfin && [[ -n "$JELLYFIN_DOMAIN" ]]; then
    caddy_site jellyfin <<CADDY || return 1
# managed by serverforge (media)
$JELLYFIN_DOMAIN {
	reverse_proxy 127.0.0.1:8096
}
CADDY
  else
    caddy_site_remove jellyfin
  fi
  if _svc_enabled navidrome && [[ -n "$NAVIDROME_DOMAIN" ]]; then
    caddy_site navidrome <<CADDY || return 1
# managed by serverforge (media)
$NAVIDROME_DOMAIN {
	reverse_proxy 127.0.0.1:4533
}
CADDY
  else
    caddy_site_remove navidrome
  fi
  local jf_lan=""
  _svc_enabled jellyfin && [[ -z "$JELLYFIN_DOMAIN" && "$jf_ip" != 127.0.0.1 && "$JELLYFIN_DISCOVERY" == yes ]] && jf_lan="$jf_ip"
  _media_discovery "$jf_lan" || return 1
  return 0
}

# _media_discovery LAN_IP : the Jellyfin apps on the LAN find the server by themselves (UDP 7359,
# answered on the host: Docker does not pass broadcasts to a container). Empty LAN_IP takes it out.
_media_discovery() {
  local ip="$1" R="${MEDIA_SYSROOT:-}" env="${MEDIA_SYSROOT:-}/etc/serverforge/media/discovery.env" net="" old=""
  local unit="$R/etc/systemd/system/sf-jellyfin-discovery.service"
  [[ -f "$env" ]] && old="$(sed -n 's/^LAN_NET=//p' "$env")"
  if [[ -z "$ip" ]]; then
    [[ -f "$unit" ]] || return 0
    [[ -z "$R" ]] && have systemctl && run systemctl disable --now --quiet sf-jellyfin-discovery.service
    [[ -n "$old" ]] && have ufw && run ufw delete allow from "$old" to any port 7359 proto udp
    run rm -f "$unit" "$env" "$R/usr/local/sbin/sf-jellyfin-discovery"
    log "Jellyfin LAN discovery off"
    return 0
  fi
  # the LAN the address is on: only that network may ask
  net="$(ip -o -4 route show scope link 2>/dev/null | awk -v ip="$ip" '$0 ~ " src " ip "( |$)" { print $1; exit }')"
  [[ -n "$net" ]] || { warn "Jellyfin discovery: no local network found for $ip; skipped (the apps can still connect to http://$ip:8096)"; return 0; }
  local changed=0
  write_file "$R/usr/local/sbin/sf-jellyfin-discovery" 0755 <"$FORGE_DIR/media/sf-jellyfin-discovery"
  [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
  write_file "$env" 0644 <<EOF
# managed by serverforge (media): JELLYFIN_BIND / JELLYFIN_DISCOVERY in config
JF_ADDRESS=http://$ip:8096
JF_URL=http://127.0.0.1:8096
LAN_NET=$net
EOF
  [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
  write_file "$unit" 0644 <<'EOF'
# managed by serverforge (media)
[Unit]
Description=serverforge: answer the Jellyfin apps looking for a server on the LAN (udp/7359)
After=network-online.target docker.service

[Service]
EnvironmentFile=/etc/serverforge/media/discovery.env
ExecStart=/usr/local/sbin/sf-jellyfin-discovery
Restart=on-failure
DynamicUser=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
NoNewPrivileges=yes
RestrictAddressFamilies=AF_INET AF_INET6
CapabilityBoundingSet=

[Install]
WantedBy=multi-user.target
EOF
  [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
  if have ufw; then
    [[ -n "$old" && "$old" != "$net" ]] && run ufw delete allow from "$old" to any port 7359 proto udp
    run ufw allow from "$net" to any port 7359 proto udp comment 'jellyfin discovery'
  fi
  if [[ -z "$R" ]] && have systemctl; then
    [[ $changed -eq 1 ]] && run systemctl daemon-reload
    run systemctl enable --quiet sf-jellyfin-discovery.service
    if [[ $changed -eq 1 ]]; then run systemctl restart sf-jellyfin-discovery.service; else run systemctl start sf-jellyfin-discovery.service; fi
  fi
  log "Jellyfin apps on $net find the server by themselves (answers with http://$ip:8096)"
  return 0
}

# setup.sh --remove media: what is not in the recorded files (LAN discovery's firewall rule)
remove_media() { _media_discovery ""; }
