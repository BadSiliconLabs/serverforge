#!/usr/bin/env bash
# medialink: wire the media stack together through the apps' own APIs.
#
#   - discovers each app's API key (config.xml / sabnzbd.ini)
#   - qBittorrent + SABnzbd: credentials, paths, categories, usenet providers
#   - Sonarr/Radarr/Lidarr: root folders + download clients
#   - Prowlarr: apps (so it pushes indexers to the *arrs), FlareSolverr proxy, indexers
#   - Jellyfin: first-run wizard, plugin repos + plugins, libraries
#   - asks for external indexer / usenet details and stores them root-only
#
# Everything is idempotent: re-running updates entries in place, never duplicates.
# shellcheck shell=bash

ML_DIR="${ML_DIR:-/etc/serverforge/media}"
ML_HOST="${ML_HOST:-127.0.0.1}"
ML_SLEEP="${ML_SLEEP:-2}"
ML_WAIT="${ML_WAIT:-90}"
ML_DOCKER="${ML_DOCKER:-docker}"
# the media apps are services of the compose project "media" (containers media-<app>-1): address
# them through compose, never by a bare container name
_ml_compose() { "$ML_DOCKER" compose -p media "$@"; }
ML_FAILS=0
ML_SKIPPED=()

# jq prelude: case-insensitive key lookup (Jellyfin mixes PascalCase and camelCase)
ML_JQ_G='def g($k): if type == "object" then (to_entries | map(select((.key | ascii_downcase) == $k)) | .[0].value) else null end;'

# the parts: lib/medialink/{base,downloads,arr,apps}.sh (the helpers and each app's wiring)
# shellcheck source=lib/medialink/base.sh
. "$FORGE_DIR/lib/medialink/base.sh"
# shellcheck source=lib/medialink/downloads.sh
. "$FORGE_DIR/lib/medialink/downloads.sh"
# shellcheck source=lib/medialink/arr.sh
. "$FORGE_DIR/lib/medialink/arr.sh"
# shellcheck source=lib/medialink/apps.sh
. "$FORGE_DIR/lib/medialink/apps.sh"

# ---------------------------------------------------------------- orchestration

_ml_step() {
  local label="$1"; shift
  log "configuring $label"
  if ! "$@"; then
    ML_FAILS=$((ML_FAILS + 1))
    warn "$label: step failed (details above)"
  fi
  return 0
}

_ml_plan() {
  log "[dry-run] would configure (services: $MEDIA_SERVICES):"
  local app
  for app in sonarr radarr lidarr prowlarr; do
    _ml_has "$app" && log "[dry-run]   $app: read API key from $MEDIA_CONFIG_ROOT/$app/config.xml"
  done
  log "[dry-run]   sonarr/radarr/lidarr/prowlarr: enable a web login (generated)"
  _ml_has jellyseerr && log "[dry-run]   jellyseerr: sign in via Jellyfin, sync libraries, connect Sonarr/Radarr (best effort)"
  _ml_has qbittorrent && log "[dry-run]   qbittorrent: set stored/generated web credentials + save path"
  _ml_has sabnzbd     && log "[dry-run]   sabnzbd: whitelist hostname, dirs, categories, providers from $ML_DIR/usenet.list"
  _ml_has sonarr      && log "[dry-run]   sonarr: root folder /data/tv + download clients"
  _ml_has radarr      && log "[dry-run]   radarr: root folder /data/movies + download clients"
  _ml_has prowlarr    && log "[dry-run]   prowlarr: apps, FlareSolverr proxy, indexers from $ML_DIR/indexers.list"
  _ml_has jellyfin    && log "[dry-run]   jellyfin: wizard, plugins (${JELLYFIN_PLUGINS:-}), libraries"
  [[ -f "$ML_DIR/indexers.list" ]] && log "[dry-run]   indexers file present" || log "[dry-run]   no $ML_DIR/indexers.list yet (you will be prompted)"
  [[ -f "$ML_DIR/usenet.list" ]]   && log "[dry-run]   usenet file present"   || log "[dry-run]   no $ML_DIR/usenet.list yet (you will be prompted)"
}

module_medialink() {
  cfg ARR_AUTH "forms"   # forms: their own login; sso: one login through the single sign-on (sso module)
  [[ "$ARR_AUTH" =~ ^(forms|sso)$ ]] || die "ARR_AUTH must be forms or sso"
  cfg MEDIA_ROOT "/srv/media"
  cfg MEDIA_CONFIG_ROOT "/srv/appdata"
  cfg MEDIA_SERVICES "jellyfin,sonarr,radarr,prowlarr,qbittorrent,sabnzbd"
  cfg JELLYFIN_PLUGINS "Open Subtitles,Playback Reporting"
  cfg JELLYFIN_PLUGIN_REPOS ""
  cfg JELLYFIN_INTRO_SKIPPER "no"   # yes: the Intro Skipper plugin (its own catalog): "Skip intro" in Jellyfin's players
  [[ "$JELLYFIN_INTRO_SKIPPER" =~ ^(yes|no)$ ]] || die "JELLYFIN_INTRO_SKIPPER must be yes or no"
  if [[ "$JELLYFIN_INTRO_SKIPPER" == yes ]]; then
    [[ "$JELLYFIN_PLUGIN_REPOS" == *intro-skipper.org* ]] || JELLYFIN_PLUGIN_REPOS="${JELLYFIN_PLUGIN_REPOS:+$JELLYFIN_PLUGIN_REPOS;}Intro Skipper|https://intro-skipper.org/manifest.json"
    [[ ",$JELLYFIN_PLUGINS," == *",Intro Skipper,"* ]] || JELLYFIN_PLUGINS="${JELLYFIN_PLUGINS:+$JELLYFIN_PLUGINS,}Intro Skipper"
  fi
  cfg JELLYFIN_LIBRARIES "Movies:movies:/data/movies;Shows:tvshows:/data/tv;Music:music:/data/music"
  cfg JELLYFIN_AUTO_COLLECTIONS "yes"   # films of a series go into their collection (Dune Collection), in every movie library
  cfg JELLYFIN_UI_CULTURE "en-US"
  cfg JELLYFIN_COUNTRY "US"
  cfg JELLYFIN_METADATA_LANG "en"
  cfg BAZARR_LANGUAGES "$JELLYFIN_METADATA_LANG"
  [[ "$BAZARR_LANGUAGES" =~ ^[a-z]{2}( [a-z]{2})*$ ]] || die "BAZARR_LANGUAGES: two-letter language codes separated by spaces (e.g. \"en it\")"
  cfg RECYCLARR "no"            # 1080p | 2160p: the TRaSH guides' quality profiles in Sonarr/Radarr (Recyclarr, daily)
  cfg RECYCLARR_IMAGE "ghcr.io/recyclarr/recyclarr:9"
  [[ "$RECYCLARR" =~ ^(no|1080p|2160p)$ ]] || die "RECYCLARR must be no, 1080p or 2160p"
  cfg BAZARR_PROVIDERS "auto"
  # the subtitle providers that need no account: subtitles inside the files, YIFY (films), TVsubtitles (series),
  # Subf2m (AnimeTosho is not here: in Bazarr it needs an AniDB integration as well)
  BAZARR_FREE_PROVIDERS="embeddedsubtitles yifysubtitles tvsubtitles subf2m"
  [[ "$BAZARR_PROVIDERS" =~ ^(auto|none|[a-z0-9_]+( [a-z0-9_]+)*)$ ]] || die "BAZARR_PROVIDERS: auto, none, or Bazarr provider names separated by spaces (e.g. \"opensubtitlescom yifysubtitles\")"

  ML_FAILS=0
  ML_SKIPPED=()
  declare -gA ML_KEY=()
  SAB_KEY=""

  if [[ "$DRY_RUN" == "1" ]]; then _ml_plan; return 0; fi

  if ! have jq || ! have curl; then pkg_install jq curl; fi
  _ml_load
  _ml_wizard_usenet
  _ml_wizard_indexers

  local app k
  for app in sonarr radarr lidarr prowlarr; do
    _ml_has "$app" || continue
    log "waiting for $app"
    if _ml_wait "http://$ML_HOST:$(_ml_port "$app")" && k="$(_ml_key "$app")"; then
      ML_KEY[$app]="$k"
    else
      warn "$app: not reachable or no API key yet"; ML_FAILS=$((ML_FAILS + 1))
    fi
  done

  _ml_has qbittorrent && _ml_step qbittorrent _ml_qbit
  _ml_has sabnzbd && _ml_step sabnzbd _ml_sab_setup
  for app in sonarr radarr lidarr; do
    _ml_has "$app" && [[ -n "${ML_KEY[$app]:-}" ]] || continue
    _ml_step "$app" _ml_arr "$app"
  done
  if _ml_has prowlarr && [[ -n "${ML_KEY[prowlarr]:-}" ]]; then _ml_step prowlarr _ml_prowlarr; fi
  _ml_has jellyfin && _ml_step jellyfin _ml_jellyfin
  _ml_has jellystat && _ml_has jellyfin && _ml_step jellystat _ml_jellystat
  _ml_has navidrome && _ml_step navidrome _ml_navidrome
  _ml_has audiobookshelf && _ml_step audiobookshelf _ml_audiobookshelf
  _ml_has bazarr && _ml_step bazarr _ml_bazarr
  for app in sonarr radarr lidarr prowlarr; do
    [[ -n "${ML_KEY[$app]:-}" ]] && _ml_step "$app login" _ml_arr_auth "$app"
  done
  # Recyclarr before Jellyseerr: Jellyseerr's requests then use the TRaSH profile
  [[ "$RECYCLARR" != no ]] && _ml_step recyclarr _ml_recyclarr
  _ml_has jellyseerr && _ml_step jellyseerr _ml_jellyseerr
  if _ml_has qbittorrent || _ml_has sabnzbd; then _ml_step "disk guard" _ml_diskguard; fi
  _ml_has unpackerr && _ml_step unpackerr _ml_unpackerr

  echo
  if [[ ${#ML_SKIPPED[@]} -gt 0 ]]; then
    warn "needs your input:"
    printf '  - %s\n' "${ML_SKIPPED[@]}" >&2
  fi
  ok "generated logins (qBittorrent, Jellyfin, *arr apps) are in $ML_DIR/credentials.env (root only)"
  [[ $ML_FAILS -eq 0 ]]
}
