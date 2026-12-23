#!/usr/bin/env bash
# iptv: virtual live-TV channels from your Jellyfin library (Tunarr, or ErsatzTV), shown in Jellyfin Live TV.
# shellcheck shell=bash
#
# The engine runs as its own compose project ("iptv") attached to the media stack's network, so it
# reaches Jellyfin at http://jellyfin:8096 and Jellyfin reaches it as http://tunarr:8000 (or
# http://ersatztv:8409). It is not written into the media compose file because the media module
# regenerates that file on every run. The media library is mounted read-only at /data, the same
# path Jellyfin uses, so the engine plays files straight from disk with no path mapping.
# Channels and schedules are built in the engine's UI; nothing secret is stored here.

IPTV_DOCKER="${IPTV_DOCKER:-docker}"
IPTV_NETWORK="${IPTV_NETWORK:-media_default}"   # the default network of the "media" compose project
IPTV_DRI="${IPTV_DRI:-/dev/dri}"                # GPU render devices (overridable for tests)

# _iptv_engine_info ENGINE -> sets IPTV_SVC IPTV_IMAGE_DEFAULT IPTV_CPORT IPTV_CFG_MOUNT
_iptv_engine_info() {
  case "$1" in
    tunarr)
      IPTV_SVC=tunarr; IPTV_IMAGE_DEFAULT="chrisbenincasa/tunarr:latest"
      IPTV_CPORT=8000; IPTV_CFG_MOUNT=/config/tunarr ;;
    ersatztv)
      # "ErsatzTV Legacy" is the full app (UI, scheduling, Jellyfin source); it bundles the new
      # "Next" streaming engine. Pinned: ErsatzTV does not support downgrades.
      IPTV_SVC=ersatztv; IPTV_IMAGE_DEFAULT="ghcr.io/ersatztv/legacy:v26.11.3"
      IPTV_CPORT=8409; IPTV_CFG_MOUNT=/config ;;
    *) die "IPTV_ENGINE must be tunarr or ersatztv (got '$1')" ;;
  esac
}

# where the filler folder appears inside the engine container
_iptv_filler_in() { # MEDIA_ROOT FILLER_DIR
  local root="${1%/}" dir="${2%/}"
  if [[ "$dir" == "$root" || "$dir" == "$root"/* ]]; then printf '/data%s' "${dir#"$root"}"; else printf '/filler'; fi
}

module_iptv() {
  cfg MEDIA_ROOT "/srv/media"
  cfg MEDIA_CONFIG_ROOT "/srv/appdata"
  cfg MEDIA_SERVICES "jellyfin,sonarr,radarr,prowlarr,qbittorrent,sabnzbd"
  cfg MEDIA_TZ "${TIMEZONE:-UTC}"
  cfg IPTV_ENGINE "tunarr"
  cfg IPTV_CONFIG_ROOT "$MEDIA_CONFIG_ROOT/iptv"
  cfg IPTV_FILLER_DIR "$MEDIA_ROOT/filler"
  cfg IPTV_BIND "127.0.0.1"
  cfg IPTV_HW_ACCEL "yes"
  cfg IPTV_IMAGE ""
  cfg IPTV_PORT ""

  # ---- checks first: nothing changes unless the whole config makes sense
  [[ ",${MEDIA_SERVICES//[[:space:]]/}," == *",jellyfin,"* ]] \
    || die "iptv shows its channels in Jellyfin Live TV, but jellyfin is not in MEDIA_SERVICES. Add it and run: sudo ./setup.sh -m media,iptv"
  _iptv_engine_info "$IPTV_ENGINE"
  cfg IPTV_PORT "$IPTV_CPORT"
  [[ "$IPTV_PORT" =~ ^[0-9]+$ && "$IPTV_PORT" -ge 1 && "$IPTV_PORT" -le 65535 ]] || die "IPTV_PORT must be a port number (got '$IPTV_PORT')"
  local image="${IPTV_IMAGE:-$IPTV_IMAGE_DEFAULT}"
  [[ "$image" =~ ^[a-z0-9][a-z0-9._/:@-]*$ ]] || die "IPTV_IMAGE '$image' is not a valid image reference"
  local p
  for p in "$IPTV_CONFIG_ROOT" "$IPTV_FILLER_DIR" "$MEDIA_ROOT"; do
    [[ "$p" == /* && "$p" != *[[:space:]\"\'\$\`\\]* ]] || die "IPTV_CONFIG_ROOT, IPTV_FILLER_DIR and MEDIA_ROOT must be absolute paths without spaces or quotes (got '$p')"
  done
  case "$IPTV_HW_ACCEL" in yes|no) ;; *) die "IPTV_HW_ACCEL must be yes or no (got '$IPTV_HW_ACCEL')" ;; esac
  local bind
  bind="$(publish_ip "$IPTV_BIND")"
  if [[ "$bind" != "127.0.0.1" ]]; then
    warn "the $IPTV_ENGINE web UI has no login: anyone on your LAN who can reach http://$bind:$IPTV_PORT can change your channels"
  fi

  # ---- the media stack (and Docker) must be there: the engine joins its network
  local stack="$MEDIA_CONFIG_ROOT/stack/compose.yaml"
  if [[ ! -f "$stack" ]]; then
    log "the media stack is not set up yet; running the media module first"
    # shellcheck disable=SC1091
    . "$FORGE_DIR/modules/media.sh"
    module_media
  fi
  if [[ "$DRY_RUN" != "1" ]]; then
    have "$IPTV_DOCKER" || die "Docker is missing: run sudo ./setup.sh -m docker,media,iptv"
    "$IPTV_DOCKER" network inspect "$IPTV_NETWORK" >/dev/null 2>&1 \
      || die "the media stack's network '$IPTV_NETWORK' does not exist; start the stack first: sudo ./setup.sh -m media"
  fi

  # ---- folders: created ones go to the media user (existing ones are never re-owned)
  local uid gid
  uid="${MEDIA_PUID:-$(id -u "${ADMIN_USER:-}" 2>/dev/null || echo 1000)}"
  gid="${MEDIA_PGID:-$(id -g "${ADMIN_USER:-}" 2>/dev/null || echo 1000)}"
  local d
  for d in "$IPTV_CONFIG_ROOT" "$IPTV_CONFIG_ROOT/$IPTV_SVC" "$IPTV_FILLER_DIR"; do
    if [[ ! -d "$d" ]]; then
      run mkdir -p "$d"
      run chown "$uid:$gid" "$d"
    fi
  done

  # ---- engine switch: the old engine's channels stay in its own folder
  local prev=""
  [[ -r "$IPTV_CONFIG_ROOT/.engine" ]] && prev="$(<"$IPTV_CONFIG_ROOT/.engine")"
  if [[ -n "$prev" && "$prev" != "$IPTV_ENGINE" ]]; then
    warn "IPTV_ENGINE changed from $prev to $IPTV_ENGINE: the $prev container is removed, but its channels and settings stay in $IPTV_CONFIG_ROOT/$prev (set IPTV_ENGINE=$prev again to get them back). $IPTV_ENGINE starts empty: rebuild your channels there, then point Jellyfin's tuner and guide at it (see the manual steps)."
  fi

  # ---- compose file (regenerated from config every run: no duplicates, no leftovers)
  local filler_in devices="" extra=""
  filler_in="$(_iptv_filler_in "$MEDIA_ROOT" "$IPTV_FILLER_DIR")"
  [[ "$filler_in" == /filler ]] && extra+="      - \"$IPTV_FILLER_DIR:/filler:ro\"
"
  if [[ "$IPTV_HW_ACCEL" == yes ]]; then
    if [[ -e "$IPTV_DRI" ]]; then
      devices="    devices:
      - \"$IPTV_DRI:/dev/dri\"
"
    else
      log "no $IPTV_DRI on this host: $IPTV_ENGINE will transcode on the CPU"
    fi
  fi
  local tmpfs=""
  [[ "$IPTV_SVC" == ersatztv ]] && tmpfs="    tmpfs:
      - /transcode
"
  local compose_file="$IPTV_CONFIG_ROOT/compose.yaml"
  write_file "$compose_file" 0644 <<YAML
# managed by serverforge (iptv). Edit IPTV_* in config and re-run to change.
# Joins the media stack's network: Jellyfin is http://jellyfin:8096 from here,
# and Jellyfin reaches this engine as http://$IPTV_SVC:$IPTV_CPORT
name: iptv
services:
  $IPTV_SVC:
    image: $image
    restart: unless-stopped
    environment:
      TZ: "$MEDIA_TZ"
    ports: ["$bind:$IPTV_PORT:$IPTV_CPORT"]
    volumes:
      - "$IPTV_CONFIG_ROOT/$IPTV_SVC:$IPTV_CFG_MOUNT"
      - "$MEDIA_ROOT:/data:ro"
$extra$devices${tmpfs}networks:
  default:
    name: $IPTV_NETWORK
    external: true
YAML

  # restic picks this up when the backup module is on (Tunarr also keeps daily backups in there)
  backup_paths iptv "$IPTV_CONFIG_ROOT"
  backup_excludes iptv "$IPTV_CONFIG_ROOT/*/cache" "$IPTV_CONFIG_ROOT/*/logs"

  if [[ "$DRY_RUN" == "1" ]]; then
    log "[dry-run] would run: docker compose -f $compose_file up -d --remove-orphans ($IPTV_ENGINE on $bind:$IPTV_PORT)"
    return 0
  fi
  "$IPTV_DOCKER" compose -f "$compose_file" config -q || { warn "generated compose file is invalid: $compose_file"; return 1; }
  # --remove-orphans: after an engine switch the old engine's container goes (its data stays)
  "$IPTV_DOCKER" compose -f "$compose_file" up -d --remove-orphans
  printf '%s\n' "$IPTV_ENGINE" >"$IPTV_CONFIG_ROOT/.engine"

  if [[ "${IPTV_WAIT:-30}" -gt 0 ]] && ! wait_http "http://$bind:$IPTV_PORT/" "${IPTV_WAIT:-30}" 2; then
    warn "$IPTV_ENGINE is not answering on http://$bind:$IPTV_PORT yet; check: sudo docker compose -f $compose_file logs"
  fi
  ok "$IPTV_ENGINE running on http://$bind:$IPTV_PORT (Jellyfin reaches it as http://$IPTV_SVC:$IPTV_CPORT)"
  return 0
}
