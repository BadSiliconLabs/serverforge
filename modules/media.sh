#!/usr/bin/env bash
# media: docker compose stack for a self-hosted media server (Jellyfin + *arr + qBittorrent).
# Requires the docker module (installed automatically if missing).
# shellcheck shell=bash

module_media() {
  cfg MEDIA_ROOT "/srv/media"
  cfg MEDIA_CONFIG_ROOT "/srv/appdata"
  cfg MEDIA_SERVICES "jellyfin,sonarr,radarr,prowlarr,qbittorrent,sabnzbd"
  cfg MEDIA_TZ "$TIMEZONE"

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
  local s d
  local known=" jellyfin sonarr radarr lidarr prowlarr bazarr qbittorrent sabnzbd flaresolverr jellyseerr "
  for s in ${MEDIA_SERVICES//,/ }; do
    [[ "$known" == *" $s "* ]] || die "unknown service in MEDIA_SERVICES: '$s' (known:$known)"
    [[ "$s" == "flaresolverr" ]] || dirs+=("$MEDIA_CONFIG_ROOT/$s")
  done
  for d in "${dirs[@]}"; do
    if [[ ! -d "$d" ]]; then
      run mkdir -p "$d"
      run chown "$uid:$gid" "$d"
    fi
  done

  local stack_dir="$MEDIA_CONFIG_ROOT/stack"
  run mkdir -p "$stack_dir"

  _svc_enabled() { [[ ",${MEDIA_SERVICES// /}," == *",$1,"* ]]; }

  local compose=""
  compose+="# managed by serverforge. Edit MEDIA_SERVICES in config and re-run to change.
name: media
x-common: &common
  restart: unless-stopped
  environment: &env
    PUID: \"$uid\"
    PGID: \"$gid\"
    TZ: \"$MEDIA_TZ\"
services:
"
  # Ports bind to 127.0.0.1 so Docker cannot bypass the firewall; expose via Caddy or VPN.
  if _svc_enabled jellyfin; then compose+="  jellyfin:
    image: lscr.io/linuxserver/jellyfin:latest
    <<: *common
    ports: [\"127.0.0.1:8096:8096\"]
    volumes:
      - $MEDIA_CONFIG_ROOT/jellyfin:/config
      - $MEDIA_ROOT:/data
"; fi
  # hardware transcoding device: only map it when the host has a GPU, otherwise the container will not start
  if _svc_enabled jellyfin && [[ -e /dev/dri ]]; then compose+="    devices:
      - /dev/dri:/dev/dri
"; fi
  if _svc_enabled sonarr; then compose+="  sonarr:
    image: lscr.io/linuxserver/sonarr:latest
    <<: *common
    ports: [\"127.0.0.1:8989:8989\"]
    volumes:
      - $MEDIA_CONFIG_ROOT/sonarr:/config
      - $MEDIA_ROOT:/data
"; fi
  if _svc_enabled radarr; then compose+="  radarr:
    image: lscr.io/linuxserver/radarr:latest
    <<: *common
    ports: [\"127.0.0.1:7878:7878\"]
    volumes:
      - $MEDIA_CONFIG_ROOT/radarr:/config
      - $MEDIA_ROOT:/data
"; fi
  if _svc_enabled lidarr; then compose+="  lidarr:
    image: lscr.io/linuxserver/lidarr:latest
    <<: *common
    ports: [\"127.0.0.1:8686:8686\"]
    volumes:
      - $MEDIA_CONFIG_ROOT/lidarr:/config
      - $MEDIA_ROOT:/data
"; fi
  if _svc_enabled prowlarr; then compose+="  prowlarr:
    image: lscr.io/linuxserver/prowlarr:latest
    <<: *common
    ports: [\"127.0.0.1:9696:9696\"]
    volumes:
      - $MEDIA_CONFIG_ROOT/prowlarr:/config
"; fi
  if _svc_enabled bazarr; then compose+="  bazarr:
    image: lscr.io/linuxserver/bazarr:latest
    <<: *common
    ports: [\"127.0.0.1:6767:6767\"]
    volumes:
      - $MEDIA_CONFIG_ROOT/bazarr:/config
      - $MEDIA_ROOT:/data
"; fi
  if _svc_enabled qbittorrent; then compose+="  qbittorrent:
    image: lscr.io/linuxserver/qbittorrent:latest
    <<: *common
    ports: [\"127.0.0.1:8080:8080\"]
    environment:
      <<: *env
      WEBUI_PORT: \"8080\"
    volumes:
      - $MEDIA_CONFIG_ROOT/qbittorrent:/config
      - $MEDIA_ROOT/downloads:/data/downloads
"; fi
  if _svc_enabled sabnzbd; then compose+="  sabnzbd:
    image: lscr.io/linuxserver/sabnzbd:latest
    <<: *common
    ports: [\"127.0.0.1:8085:8080\"]
    volumes:
      - $MEDIA_CONFIG_ROOT/sabnzbd:/config
      - $MEDIA_ROOT/downloads:/data/downloads
"; fi
  if _svc_enabled flaresolverr; then compose+="  flaresolverr:
    image: ghcr.io/flaresolverr/flaresolverr:latest
    restart: unless-stopped
    ports: [\"127.0.0.1:8191:8191\"]
    environment:
      LOG_LEVEL: info
      TZ: \"$MEDIA_TZ\"
"; fi
  if _svc_enabled jellyseerr; then compose+="  jellyseerr:
    image: fallenbagel/jellyseerr:latest
    <<: *common
    ports: [\"127.0.0.1:5055:5055\"]
    volumes:
      - $MEDIA_CONFIG_ROOT/jellyseerr:/app/config
"; fi

  write_file "$stack_dir/compose.yaml" 0644 < <(printf '%s' "$compose")

  if [[ "$DRY_RUN" != "1" ]]; then
    if docker compose -f "$stack_dir/compose.yaml" config -q 2>/dev/null; then
      docker compose -f "$stack_dir/compose.yaml" up -d
      ok "media stack running; UIs are bound to 127.0.0.1 (proxy via Caddy or reach through VPN/SSH tunnel)"
    else
      warn "generated compose file failed validation: $stack_dir/compose.yaml"
      return 1
    fi
  else
    log "[dry-run] would run: docker compose -f $stack_dir/compose.yaml up -d"
  fi
}
