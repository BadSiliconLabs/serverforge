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

# ---------------------------------------------------------------- small helpers

_ml_has() { [[ ",${MEDIA_SERVICES// /}," == *",$1,"* ]]; }

_ml_trim() { local s="$1"; s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"; printf '%s' "$s"; }

_ml_uri() { jq -rn --arg s "$1" '$s | @uri'; }

# host-side port (published on 127.0.0.1); override with ML_PORT_<APP> (used by tests)
_ml_port() {
  local v="ML_PORT_${1^^}"
  if [[ -n "${!v:-}" ]]; then printf '%s' "${!v}"; return 0; fi
  case "$1" in
    sonarr) echo 8989 ;; radarr) echo 7878 ;; lidarr) echo 8686 ;; prowlarr) echo 9696 ;;
    qbittorrent) echo 8080 ;; sabnzbd) echo 8085 ;; jellyfin) echo 8096 ;; jellyseerr) echo 5055 ;; navidrome) echo 4533 ;; audiobookshelf) echo 13378 ;;
    bazarr) echo 6767 ;;
    *) return 1 ;;
  esac
}

# container-side port (what the other containers use on the compose network)
_ml_iport() {
  case "$1" in
    sonarr) echo 8989 ;; radarr) echo 7878 ;; lidarr) echo 8686 ;; prowlarr) echo 9696 ;;
    qbittorrent) echo 8080 ;; sabnzbd) echo 8080 ;; flaresolverr) echo 8191 ;; jellyfin) echo 8096 ;; navidrome) echo 4533 ;;
    *) return 1 ;;
  esac
}

_ml_arr_base() {
  case "$1" in
    sonarr|radarr) echo "http://$ML_HOST:$(_ml_port "$1")/api/v3" ;;
    lidarr|prowlarr) echo "http://$ML_HOST:$(_ml_port "$1")/api/v1" ;;
  esac
}

_ml_genpass() { head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n'; }

# ---------------------------------------------------------------- credential store

_ml_load() {
  local f="$ML_DIR/credentials.env"
  # shellcheck disable=SC1090
  [[ -f "$f" ]] && . "$f"
  return 0
}

# _ml_save KEY VALUE : persist to credentials.env (0600) and set in this shell
_ml_save() {
  local f="$ML_DIR/credentials.env" tmp
  install -d -m 700 "$ML_DIR"
  touch "$f"; chmod 600 "$f"
  tmp="$(mktemp)"
  grep -v "^$1=" "$f" >"$tmp" || true
  printf '%s=%q\n' "$1" "$2" >>"$tmp"
  cat "$tmp" >"$f"
  rm -f "$tmp"
  printf -v "$1" '%s' "$2"
}

_ml_has_entries() { grep -qvE '^[[:space:]]*(#|$)' "$1" 2>/dev/null; }

_ml_entries() { grep -vE '^[[:space:]]*(#|$)' "$1" 2>/dev/null || true; }

# ---------------------------------------------------------------- interactive input

_ml_interactive() {
  [[ "${ASSUME_YES:-0}" != "1" && "${ML_NONINTERACTIVE:-0}" != "1" && "$DRY_RUN" != "1" ]] || return 1
  ( : </dev/tty ) 2>/dev/null
}

_ml_yesno() { local a; read -r -p "$1 [y/N] " a </dev/tty || return 1; [[ "$a" =~ ^[Yy]$ ]]; }

# _ml_ask PROMPT [DEFAULT] [secret]
_ml_ask() {
  local p="$1" d="${2:-}" s="${3:-}" a=""
  if [[ "$s" == "secret" ]]; then
    read -r -s -p "$p: " a </dev/tty || true
    echo >/dev/tty
  else
    read -r -p "$p${d:+ [$d]}: " a </dev/tty || true
  fi
  printf '%s' "${a:-$d}"
}

_ml_ensure_file() {
  install -d -m 700 "$ML_DIR"
  [[ -f "$1" ]] || { : >"$1"; }
  chmod 600 "$1"
}

_ml_wizard_usenet() {
  _ml_has sabnzbd || return 0
  local f="$ML_DIR/usenet.list" name host port ssl conns user pass
  _ml_has_entries "$f" && return 0
  [[ -e "$ML_DIR/usenet.skip" ]] && return 0
  if ! _ml_interactive; then
    ML_SKIPPED+=("Usenet provider: add lines to $f  (name|host|port|ssl 1/0|connections|username|password)")
    return 0
  fi
  echo
  log "Usenet provider setup. Details are stored root-only in $f"
  if ! _ml_yesno "Add a Usenet provider now?"; then
    _ml_ensure_file "$ML_DIR/usenet.skip"
    log "skipped; delete $ML_DIR/usenet.skip to be asked again"
    return 0
  fi
  _ml_ensure_file "$f"
  while :; do
    host="$(_ml_ask "  server host (blank = done)")"
    [[ -z "$host" ]] && break
    name="$(_ml_ask "  display name" "$host")"
    port="$(_ml_ask "  port" "563")"
    ssl="$(_ml_ask "  use SSL? (1/0)" "1")"
    conns="$(_ml_ask "  max connections" "20")"
    user="$(_ml_ask "  username")"
    pass="$(_ml_ask "  password" "" secret)"
    if [[ "$name$host$port$ssl$conns$user" == *'|'* ]]; then
      warn "'|' is not allowed in these fields; try again"
      continue
    fi
    printf '%s|%s|%s|%s|%s|%s|%s\n' "$name" "$host" "$port" "$ssl" "$conns" "$user" "$pass" >>"$f"
    ok "saved provider '$name'"
    _ml_yesno "  Add another provider?" || break
  done
}

_ml_wizard_indexers() {
  _ml_has prowlarr || return 0
  local f="$ML_DIR/indexers.list" kind name url flags secret
  _ml_has_entries "$f" && return 0
  [[ -e "$ML_DIR/indexers.skip" ]] && return 0
  if ! _ml_interactive; then
    ML_SKIPPED+=("Indexers: add lines to $f  (type|name|url|flags|apikey-or-fields; see README)")
    return 0
  fi
  echo
  log "Indexer setup (Prowlarr). Details are stored root-only in $f"
  if ! _ml_yesno "Add indexers now?"; then
    _ml_ensure_file "$ML_DIR/indexers.skip"
    log "skipped; delete $ML_DIR/indexers.skip to be asked again"
    return 0
  fi
  _ml_ensure_file "$f"
  while :; do
    kind="$(_ml_ask "  type: newznab (usenet) / torznab (torrent) / public (built-in tracker) / definition (tracker with login) / blank=done")"
    [[ -z "$kind" ]] && break
    flags=""
    case "$kind" in
      newznab|torznab)
        name="$(_ml_ask "  name (e.g. NZBgeek)")"
        url="$(_ml_ask "  URL (e.g. https://api.nzbgeek.info)")"
        secret="$(_ml_ask "  API key" "" secret)" ;;
      public)
        name="$(_ml_ask "  Prowlarr definition name (e.g. 1337x)")"; url="-"; secret="" ;;
      definition)
        name="$(_ml_ask "  Prowlarr definition name")"; url="-"
        secret="$(_ml_ask "  fields as key=value;key=value (e.g. username=me;password=pw)" "" secret)" ;;
      *) warn "unknown type '$kind'"; continue ;;
    esac
    if _ml_has flaresolverr; then
      _ml_yesno "  Route through FlareSolverr (Cloudflare-protected sites)?" && flags="flare"
    fi
    if [[ -z "$name" || "$name$url$flags" == *'|'* ]]; then
      warn "name is required and '|' is not allowed (except in the key/fields); try again"
      continue
    fi
    printf '%s|%s|%s|%s|%s\n' "$kind" "$name" "${url:--}" "$flags" "$secret" >>"$f"
    ok "saved indexer '$name'"
  done
}

# ---------------------------------------------------------------- HTTP

# _ml_http METHOD URL HEADER_LINES [JSON_BODY] : body on stdout; non-2xx -> warn + return 1.
# Headers go through a 0600 temp file and bodies through stdin so secrets never hit argv.
_ml_http() {
  local method="$1" url="$2" headers="$3" data="${4:-}" tmp hdr code
  tmp="$(mktemp)"; hdr="$(mktemp)"; chmod 600 "$hdr"
  printf '%s\n' "$headers" >"$hdr"
  local args=(-sS -o "$tmp" -w '%{http_code}' --max-time 90 -X "$method" -H "@$hdr" -H 'Content-Type: application/json')
  if [[ -n "$data" ]]; then
    code="$(printf '%s' "$data" | curl "${args[@]}" --data-binary @- "$url" || true)"
  else
    code="$(curl "${args[@]}" "$url" </dev/null || true)"
  fi
  if [[ "$code" =~ ^2 ]]; then
    cat "$tmp"; rm -f "$tmp" "$hdr"; return 0
  fi
  warn "$method ${url%%\?*} -> HTTP ${code:-000}: $(head -c 400 "$tmp" | tr '\n' ' ')"
  rm -f "$tmp" "$hdr"
  return 1
}

_ml_api() { _ml_http "$1" "$2" "X-Api-Key: $3" "${4:-}"; }

_ml_wait() {
  local i
  for ((i = 0; i < ML_WAIT; i++)); do
    curl -s -o /dev/null --max-time 3 "$1" && return 0
    sleep "$ML_SLEEP"
  done
  return 1
}

# wait for a restarting service: first for it to go away, then to come back
_ml_wait_restart() {
  local i
  for ((i = 0; i < 15; i++)); do
    curl -s -o /dev/null --max-time 2 "$1" || break
    sleep "$ML_SLEEP"
  done
  _ml_wait "$1"
}

# API key from <app>/config.xml, waiting for the app to create it
_ml_key() {
  local f="$MEDIA_CONFIG_ROOT/$1/config.xml" k i
  for ((i = 0; i < ML_WAIT; i++)); do
    if [[ -r "$f" ]]; then
      k="$(sed -n '/<ApiKey>/{s:.*<ApiKey>\(.*\)</ApiKey>.*:\1:p;q}' "$f")"
      [[ -n "$k" ]] && { printf '%s' "$k"; return 0; }
    fi
    sleep "$ML_SLEEP"
  done
  return 1
}

# ---------------------------------------------------------------- generic *arr "schema upsert"
#
# _ml_upsert BASE KEY ENDPOINT SELECTOR NAME VALS_JSON [EXTRA_JSON]
#   SELECTOR  impl:<Implementation>  or  def:<definitionName>
# Builds the object from the app's own /schema (so it is always valid for that version),
# fills fields by name, then POSTs (new) or PUTs (same name already exists).
_ml_upsert() {
  local base="$1" key="$2" ep="$3" sel="$4" name="$5" vals="$6" extra="${7:-}"
  [[ -n "$extra" ]] || extra='{}'
  local kind="${sel%%:*}" val="${sel#*:}" schema body existing id
  schema="$(_ml_api GET "$base/$ep/schema" "$key")" || return 1
  body="$(VALS="$vals" EXTRA="$extra" jq -c --arg kind "$kind" --arg val "$val" --arg name "$name" '
      ($ENV.VALS | fromjson) as $vals
      | ($ENV.EXTRA | fromjson) as $extra
      | [ .[] | select(if $kind == "def"
                       then ((.definitionName // "") | ascii_downcase) == ($val | ascii_downcase)
                       else .implementation == $val end) ] as $c
      | (( $c | map(select(((.fields // []) | map(select(.name == "baseUrl") | (.value // "")) | .[0] // "") == "")) | .[0]) // $c[0]) as $s
      | if $s == null then error("no schema entry for " + $kind + ":" + $val) else $s end
      | .name = $name
      | .fields |= map(. as $f | if ($vals | has($f.name)) then .value = $vals[$f.name] else . end)
      | . + $extra' <<<"$schema")" || { warn "cannot build $ep '$name': '$val' not offered by this app version"; return 1; }
  existing="$(_ml_api GET "$base/$ep" "$key")" || return 1
  id="$(jq -r --arg n "$name" '[.[] | select(.name == $n)][0].id // empty' <<<"$existing")"
  if [[ -n "$id" ]]; then
    body="$(jq -c --argjson id "$id" '.id = $id' <<<"$body")"
    _ml_api PUT "$base/$ep/$id" "$key" "$body" >/dev/null || return 1
    log "updated $ep '$name'"
  else
    _ml_api POST "$base/$ep" "$key" "$body" >/dev/null || return 1
    log "added $ep '$name'"
  fi
}

# ---------------------------------------------------------------- qBittorrent

# success: qBittorrent 4.x answers "Ok.", 5.x an empty 204; both set the session cookie (SID / QBT_SID_<port>)
_ml_qbit_login() { # base jar user pass
  local body code out
  body="$(mktemp)"
  code="$(U="$3" P="$4" jq -jn '"username=\($ENV.U | @uri)&password=\($ENV.P | @uri)"' \
    | curl -sS --max-time 15 -o "$body" -w '%{http_code}' -c "$2" -H "Referer: $1" --data-binary @- "$1/api/v2/auth/login" || true)"
  out="$(cat "$body")"; rm -f "$body"
  [[ "$out" == "Ok." ]] && return 0
  [[ "$code" =~ ^2 && "$out" != "Fails." ]] && grep -q 'SID' "$2" 2>/dev/null
}

_ml_qbit() {
  local base jar tmp_pw cand prefs
  base="http://$ML_HOST:$(_ml_port qbittorrent)"
  jar="$(mktemp)"
  _ml_wait "$base" || { warn "qBittorrent did not come up"; rm -f "$jar"; return 1; }

  [[ -n "${QBIT_USER:-}" ]] || _ml_save QBIT_USER admin
  [[ -n "${QBIT_PASS:-}" ]] || _ml_save QBIT_PASS "$(_ml_genpass)"

  if _ml_qbit_login "$base" "$jar" "$QBIT_USER" "$QBIT_PASS"; then
    log "qBittorrent: stored credentials already work"
  else
    tmp_pw="$(_ml_compose logs --no-log-prefix qbittorrent 2>&1 | grep -i 'temporary password' | tail -n1 | sed 's/.*: *//' | tr -d '\r' || true)"
    local ok_login=0
    for cand in "$tmp_pw" adminadmin; do
      [[ -n "$cand" ]] || continue
      if _ml_qbit_login "$base" "$jar" admin "$cand"; then ok_login=1; break; fi
    done
    if [[ $ok_login -ne 1 ]]; then
      warn "qBittorrent: cannot log in. Set QBIT_USER/QBIT_PASS in $ML_DIR/credentials.env to the real values and re-run."
      rm -f "$jar"; return 1
    fi
    prefs="$(U="$QBIT_USER" P="$QBIT_PASS" jq -jn '
        {web_ui_username: $ENV.U, web_ui_password: $ENV.P, save_path: "/data/downloads", temp_path_enabled: false}
        | "json=" + (tojson | @uri)')"
    printf '%s' "$prefs" | curl -sS --fail --max-time 20 -b "$jar" -H "Referer: $base" \
      --data-binary @- "$base/api/v2/app/setPreferences" >/dev/null \
      || { warn "qBittorrent: could not apply preferences"; rm -f "$jar"; return 1; }
    ok "qBittorrent: credentials and save path configured"
  fi
  _ml_qbit_limits "$base" "$jar" || { rm -f "$jar"; return 1; }
  rm -f "$jar"
}

# speed limits, a slow-hours schedule and seeding limits, from QBIT_* settings; only what you set is
# changed (an empty setting leaves qBittorrent's own value alone)
_ml_qbit_limits() {
  local base="$1" jar="$2" p='{}' from to
  _kb() { [[ "$1" =~ ^[0-9]+$ ]] || { warn "$2 must be a number of KB/s (0 = unlimited)"; return 1; }; echo $(( $1 * 1024 )); }
  if [[ -n "${QBIT_DL_LIMIT_KB:-}" ]]; then p="$(jq -c --argjson v "$(_kb "$QBIT_DL_LIMIT_KB" QBIT_DL_LIMIT_KB)" '.dl_limit = $v' <<<"$p")" || return 1; fi
  if [[ -n "${QBIT_UP_LIMIT_KB:-}" ]]; then p="$(jq -c --argjson v "$(_kb "$QBIT_UP_LIMIT_KB" QBIT_UP_LIMIT_KB)" '.up_limit = $v' <<<"$p")" || return 1; fi
  if [[ -n "${QBIT_SLOW_HOURS:-}" ]]; then
    [[ "$QBIT_SLOW_HOURS" =~ ^([0-2][0-9]):([0-5][0-9])-([0-2][0-9]):([0-5][0-9])$ ]] || { warn "QBIT_SLOW_HOURS must look like 08:00-23:00"; return 1; }
    from="${BASH_REMATCH[1]}:${BASH_REMATCH[2]}" to="${BASH_REMATCH[3]}:${BASH_REMATCH[4]}"
    p="$(jq -c --argjson fh "$((10#${from%:*}))" --argjson fm "$((10#${from#*:}))" --argjson th "$((10#${to%:*}))" --argjson tm "$((10#${to#*:}))" \
         --argjson dl "$(_kb "${QBIT_SLOW_DL_KB:-0}" QBIT_SLOW_DL_KB)" --argjson ul "$(_kb "${QBIT_SLOW_UP_KB:-0}" QBIT_SLOW_UP_KB)" \
         '. + {scheduler_enabled: true, schedule_from_hour: $fh, schedule_from_min: $fm, schedule_to_hour: $th, schedule_to_min: $tm,
               scheduler_days: 0, alt_dl_limit: $dl, alt_up_limit: $ul}' <<<"$p")" || return 1
  fi
  if [[ -n "${QBIT_SEED_RATIO:-}" ]]; then
    [[ "$QBIT_SEED_RATIO" =~ ^[0-9]+(\.[0-9]+)?$ ]] || { warn "QBIT_SEED_RATIO must be a number like 2 or 1.5"; return 1; }
    p="$(jq -c --argjson r "$QBIT_SEED_RATIO" '. + {max_ratio_enabled: true, max_ratio: $r}' <<<"$p")"
  fi
  if [[ -n "${QBIT_SEED_DAYS:-}" ]]; then
    [[ "$QBIT_SEED_DAYS" =~ ^[0-9]+$ ]] || { warn "QBIT_SEED_DAYS must be a number of days"; return 1; }
    p="$(jq -c --argjson m "$(( QBIT_SEED_DAYS * 1440 ))" '. + {max_seeding_time_enabled: true, max_seeding_time: $m}' <<<"$p")"
  fi
  if [[ -n "${QBIT_SEED_RATIO:-}${QBIT_SEED_DAYS:-}" ]]; then
    case "${QBIT_SEED_DONE:-stop}" in
      stop) p="$(jq -c '.max_ratio_act = 0' <<<"$p")" ;;
      remove) p="$(jq -c '.max_ratio_act = 1' <<<"$p")" ;;
      *) warn "QBIT_SEED_DONE must be stop or remove"; return 1 ;;
    esac
  fi
  # a forwarded VPN port: gluetun sets the listening port from inside the tunnel, on 127.0.0.1, which
  # only gluetun and qBittorrent share (requests from the host arrive through Docker, not from there)
  if qbit_port_forwarded >/dev/null; then
    p="$(jq -c '. + {bypass_local_auth: true, upnp: false, random_port: false}' <<<"$p")"
  fi
  [[ "$p" == '{}' ]] && return 0
  printf 'json=%s' "$(jq -rn --arg j "$p" '$j | @uri')" | curl -sS --fail --max-time 20 -b "$jar" -H "Referer: $base" \
    --data-binary @- "$base/api/v2/app/setPreferences" >/dev/null || { warn "qBittorrent: could not set the speed/seeding limits"; return 1; }
  log "qBittorrent: limits set ($(jq -r 'keys | join(", ")' <<<"$p"))"
}

# ---------------------------------------------------------------- SABnzbd

# _ml_sab MODE [key=value ...] : SABnzbd API call; config goes through stdin (nothing in argv)
_ml_sab() {
  local cfgtxt kv esc
  cfgtxt=$'silent\nshow-error\nfail\nmax-time = 30\nget\n'
  for kv in "apikey=$SAB_KEY" "output=json" "mode=$1" "${@:2}"; do
    esc="${kv//\\/\\\\}"; esc="${esc//\"/\\\"}"
    cfgtxt+="data-urlencode = \"$esc\""$'\n'
  done
  cfgtxt+="url = \"http://$ML_HOST:$(_ml_port sabnzbd)/api\""$'\n'
  curl -K - <<<"$cfgtxt"
}

_ml_sab_set() { # section keyword [key=value ...]
  local out
  out="$(_ml_sab set_config "section=$1" "keyword=$2" "${@:3}")" || { warn "SABnzbd set_config $1/$2 failed"; return 1; }
  if jq -e '(.error // empty) != empty or (.status == false)' <<<"$out" >/dev/null 2>&1; then
    warn "SABnzbd rejected $1/$2: $(jq -r '.error // "status false"' <<<"$out")"
    return 1
  fi
}

_ml_sab_key() {
  local f="$MEDIA_CONFIG_ROOT/sabnzbd/sabnzbd.ini" k i
  for ((i = 0; i < ML_WAIT; i++)); do
    if [[ -r "$f" ]]; then
      k="$(awk -F' *= *' '/^api_key/ {print $2; exit}' "$f" | tr -d '\r')"
      [[ -n "$k" ]] && { printf '%s' "$k"; return 0; }
    fi
    sleep "$ML_SLEEP"
  done
  return 1
}

_ml_sab_setup() {
  local base cur wl cat name host port ssl conns user pass
  base="http://$ML_HOST:$(_ml_port sabnzbd)"
  _ml_wait "$base" || { warn "SABnzbd did not come up"; return 1; }
  SAB_KEY="$(_ml_sab_key)" || { warn "SABnzbd API key not found in sabnzbd.ini"; return 1; }

  # other containers reach SABnzbd as http://sabnzbd:8080; its host check must allow that name
  cur="$(_ml_sab get_config section=misc keyword=host_whitelist)" || return 1
  wl="$(jq -r '[.. | objects | .host_whitelist? // empty] | .[0] // ""' <<<"$cur")"
  if [[ ",$wl," != *",sabnzbd,"* ]]; then
    _ml_sab_set misc host_whitelist "value=${wl:+$wl,}sabnzbd" || return 1
    log "SABnzbd: whitelisted hostname 'sabnzbd', restarting container"
    _ml_compose restart sabnzbd >/dev/null 2>&1 || warn "could not restart sabnzbd; restart it manually"
    _ml_wait_restart "$base" || return 1
  fi

  _ml_sab_set misc complete_dir "value=/data/downloads/usenet/complete" || return 1
  _ml_sab_set misc download_dir "value=/data/downloads/usenet/incomplete" || return 1

  for cat in sonarr radarr lidarr; do
    _ml_has "$cat" || continue
    _ml_sab_set categories "$cat" "name=$cat" "dir=$cat" || return 1
  done

  local f="$ML_DIR/usenet.list" n=0
  while IFS='|' read -r name host port ssl conns user pass; do
    name="$(_ml_trim "$name")"; host="$(_ml_trim "$host")"
    [[ -n "$name" && -n "$host" ]] || continue
    _ml_sab_set servers "$name" "name=$name" "displayname=$name" "host=$host" "port=${port:-563}" \
      "ssl=${ssl:-1}" "connections=${conns:-20}" "username=$user" "password=$pass" "enable=1" || return 1
    log "SABnzbd: usenet provider '$name' configured"
    n=$((n + 1))
  done < <(_ml_entries "$f")
  [[ $n -gt 0 ]] || ML_SKIPPED+=("SABnzbd has no usenet provider (add one to $f, then re-run)")
  return 0
}

# ---------------------------------------------------------------- Sonarr / Radarr / Lidarr

_ml_rootfolder() { # app path
  local base key list qp mp body
  base="$(_ml_arr_base "$1")"; key="${ML_KEY[$1]}"
  list="$(_ml_api GET "$base/rootfolder" "$key")" || return 1
  if jq -e --arg p "$2" 'any(.[]; (.path | rtrimstr("/")) == ($p | rtrimstr("/")))' <<<"$list" >/dev/null; then
    return 0
  fi
  if [[ "$1" == "lidarr" ]]; then
    qp="$(_ml_api GET "$base/qualityprofile" "$key")" || return 1
    mp="$(_ml_api GET "$base/metadataprofile" "$key")" || return 1
    body="$(jq -nc --arg p "$2" --argjson q "$(jq '.[0].id' <<<"$qp")" --argjson m "$(jq '.[0].id' <<<"$mp")" \
      '{name:"Music", path:$p, defaultQualityProfileId:$q, defaultMetadataProfileId:$m, defaultMonitorOption:"all", defaultNewItemMonitorOption:"all"}')"
  else
    body="$(jq -nc --arg p "$2" '{path:$p}')"
  fi
  _ml_api POST "$base/rootfolder" "$key" "$body" >/dev/null || return 1
  log "$1: root folder $2 added"
}

_ml_arr_clients() { # app
  local app="$1" base key vals
  base="$(_ml_arr_base "$app")"; key="${ML_KEY[$app]}"
  if _ml_has qbittorrent; then
    vals="$(U="$QBIT_USER" P="$QBIT_PASS" C="$app" jq -nc --argjson port "$(_ml_iport qbittorrent)" \
      '{host:"qbittorrent", port:$port, useSsl:false, username:$ENV.U, password:$ENV.P,
        tvCategory:$ENV.C, movieCategory:$ENV.C, musicCategory:$ENV.C, category:$ENV.C}')"
    _ml_upsert "$base" "$key" downloadclient "impl:QBittorrent" "qBittorrent" "$vals" || return 1
  fi
  if _ml_has sabnzbd && [[ -n "${SAB_KEY:-}" ]]; then
    vals="$(K="$SAB_KEY" C="$app" jq -nc --argjson port "$(_ml_iport sabnzbd)" \
      '{host:"sabnzbd", port:$port, useSsl:false, apiKey:$ENV.K,
        tvCategory:$ENV.C, movieCategory:$ENV.C, musicCategory:$ENV.C, category:$ENV.C}')"
    _ml_upsert "$base" "$key" downloadclient "impl:Sabnzbd" "SABnzbd" "$vals" || return 1
  fi
}

_ml_arr() {
  local app="$1"
  case "$app" in
    sonarr) _ml_rootfolder sonarr /data/tv ;;
    radarr) _ml_rootfolder radarr /data/movies ;;
    lidarr) _ml_rootfolder lidarr /data/music ;;
  esac || return 1
  _ml_arr_clients "$app" || return 1
  _ml_arr_medialib "$app"
}

# medialib: a "Custom Script" connection that tells the catalog about every import, upgrade, rename
# and delete (the script is mounted at /medialib-hook.sh by the media module). It subscribes to the
# file events this app version supports, read from the app's own schema.
_ml_arr_medialib() {
  local app="$1" key base schema extra
  [[ -x "${MEDIALIB_DIR:-${MEDIA_CONFIG_ROOT:-/srv/appdata}/medialib}/hook.sh" ]] || return 0
  key="$(_ml_key "$app")" || return 1
  base="$(_ml_arr_base "$app")"
  schema="$(_ml_api GET "$base/notification/schema" "$key")" || return 1
  extra="$(jq -c '[.[] | select(.implementation == "CustomScript")][0] // {} | to_entries
      | map(select(.key | test("^on(Download|Upgrade|Rename|ImportComplete|ReleaseImport|TrackRetag|.*Delete.*)$")))
      | map({key: .key, value: true}) | from_entries' <<<"$schema")"
  _ml_upsert "$base" "$key" notification impl:CustomScript "medialib" '{"path":"/medialib-hook.sh","arguments":""}' "$extra"
}


# ---------------------------------------------------------------- *arr web login
#
# A fresh Sonarr/Radarr/Lidarr/Prowlarr has NO login: anyone who reaches the port controls it.
# Turn on forms authentication with one generated login (shared by the four apps, kept in credentials.env).
# An app that already has authentication configured is left alone. The API key keeps working.
_ml_arr_auth() { # app
  local app="$1" base key cur method body
  base="$(_ml_arr_base "$app")"; key="${ML_KEY[$app]}"
  cur="$(_ml_api GET "$base/config/host" "$key")" || return 1
  method="$(jq -r '(.authenticationMethod // "none") | tostring | ascii_downcase' <<<"$cur")"
  case "$method" in none|0|"") ;; *) log "$app: login already configured ($method)"; return 0 ;; esac
  [[ -n "${ARR_USER:-}" ]] || _ml_save ARR_USER admin
  [[ -n "${ARR_PASS:-}" ]] || _ml_save ARR_PASS "$(_ml_genpass)"
  body="$(U="$ARR_USER" P="$ARR_PASS" jq -c '. + {authenticationMethod:"forms", authenticationRequired:"enabled",
      username:$ENV.U, password:$ENV.P, passwordConfirmation:$ENV.P}' <<<"$cur")"
  _ml_api PUT "$base/config/host" "$key" "$body" >/dev/null || return 1
  ok "$app: web login enabled (user '$ARR_USER'; password in $ML_DIR/credentials.env)"
}

# ---------------------------------------------------------------- Jellyseerr (best effort)
#
# Jellyseerr has no official automation, so this drives its own web API the way its setup wizard does:
# sign in with the Jellyfin admin, sync libraries, connect Sonarr/Radarr, mark setup finished.
# Anything that fails is reported and left for the manual step. Needs the Jellyfin admin in credentials.env.
_ml_js() { # METHOD PATH [JSON]  (uses $ML_JS_JAR)
  local m="$1" path="$2" data="${3:-}" tmp code
  tmp="$(mktemp)"
  local args=(-sS -o "$tmp" -w '%{http_code}' --max-time 60 -X "$m" -b "$ML_JS_JAR" -c "$ML_JS_JAR" -H 'Content-Type: application/json')
  if [[ -n "$data" ]]; then
    code="$(printf '%s' "$data" | curl "${args[@]}" --data-binary @- "$ML_JS_BASE$path" || true)"
  else
    code="$(curl "${args[@]}" "$ML_JS_BASE$path" </dev/null || true)"
  fi
  if [[ "$code" =~ ^2 ]]; then cat "$tmp"; rm -f "$tmp"; return 0; fi
  warn "jellyseerr $m $path -> HTTP ${code:-000}: $(head -c 300 "$tmp" | tr '\n' ' ')"
  rm -f "$tmp"; return 1
}

_ml_jellyseerr_arr() { # radarr|sonarr
  local app="$1" t body prof root
  t="$(AK="${ML_KEY[$app]}" jq -nc --arg h "$app" --argjson p "$(_ml_iport "$app")" '{hostname:$h, port:$p, apiKey:$ENV.AK, useSsl:false, baseUrl:""}')"
  t="$(_ml_js POST "/api/v1/settings/$app/test" "$t")" || return 1
  prof="$(jq -c '.profiles[0] // empty' <<<"$t")"; root="$(jq -c '.rootFolders[0] // empty' <<<"$t")"
  [[ -n "$prof" && -n "$root" ]] || { warn "jellyseerr: $app returned no quality profile or root folder"; return 1; }
  body="$(AK="${ML_KEY[$app]}" jq -nc --arg n "${app^}" --arg h "$app" --argjson p "$(_ml_iport "$app")" --argjson prof "$prof" --argjson root "$root" \
    '{name:$n, hostname:$h, port:$p, apiKey:$ENV.AK, useSsl:false, baseUrl:"",
      activeProfileId:$prof.id, activeProfileName:$prof.name, activeDirectory:$root.path,
      is4k:false, isDefault:true, minimumAvailability:"released", enableSeasonFolders:true, syncEnabled:false, preventSearch:false}')"
  _ml_js POST "/api/v1/settings/$app" "$body" >/dev/null || return 1
  log "jellyseerr: connected to $app"
}

_ml_jellyseerr() {
  ML_JS_BASE="http://$ML_HOST:$(_ml_port jellyseerr)"; ML_JS_JAR="$(mktemp)"; chmod 600 "$ML_JS_JAR"
  local pub body libs ids rc=0
  _ml_wait "$ML_JS_BASE/api/v1/status" || { warn "Jellyseerr did not come up"; rm -f "$ML_JS_JAR"; return 1; }
  pub="$(curl -sS --max-time 20 "$ML_JS_BASE/api/v1/settings/public")" || { rm -f "$ML_JS_JAR"; return 1; }
  if [[ "$(jq -r '.initialized // false' <<<"$pub")" == "true" ]]; then log "jellyseerr: already set up"; rm -f "$ML_JS_JAR"; return 0; fi
  if ! _ml_has jellyfin || [[ -z "${JF_USER:-}" || -z "${JF_PASS:-}" ]]; then
    ML_SKIPPED+=("Jellyseerr: needs the Jellyfin admin (JF_USER/JF_PASS in $ML_DIR/credentials.env); finish its wizard by hand or add them and re-run")
    rm -f "$ML_JS_JAR"; return 0
  fi
  body="$(U="$JF_USER" P="$JF_PASS" jq -nc --argjson port "$(_ml_iport jellyfin)" \
    '{username:$ENV.U, password:$ENV.P, hostname:"jellyfin", port:$port, useSsl:false, urlBase:"", email:"admin@localhost", serverType:2}')"
  # serverType 2 = Jellyfin: Seerr (Jellyseerr's successor) otherwise takes the server for Emby and fails.
  # Once a server is set (an earlier, unfinished run), a sign-in must not name it again: just the login
  if [[ "$(jq -r '.mediaServerType // 0' <<<"$pub")" != 0 ]]; then
    body="$(U="$JF_USER" P="$JF_PASS" jq -nc '{username:$ENV.U, password:$ENV.P}')"
  fi
  { _ml_js POST /api/v1/auth/jellyfin "$body" >/dev/null || rc=1; }
  if [[ $rc -eq 0 ]]; then
    # Seerr: POST .../library/sync, then each library enabled with a PUT; older Jellyseerr: GET ?sync / ?enable
    if libs="$(_ml_js POST /api/v1/settings/jellyfin/library/sync '{}' 2>/dev/null)"; then
      local lid
      for lid in $(jq -r '.[].id' <<<"$libs"); do
        _ml_js PUT "/api/v1/settings/jellyfin/library/$(_ml_uri "$lid")" '{"enabled":true}' >/dev/null || rc=1
      done
    else
      libs="$(_ml_js GET "/api/v1/settings/jellyfin/library?sync=true")" || rc=1
      if [[ $rc -eq 0 ]]; then
        ids="$(jq -r '[.[].id] | join(",")' <<<"$libs")"
        [[ -z "$ids" ]] || _ml_js GET "/api/v1/settings/jellyfin/library?enable=$(_ml_uri "$ids")" >/dev/null || rc=1
      fi
    fi
  fi
  if [[ $rc -eq 0 ]]; then
    local a
    for a in radarr sonarr; do
      _ml_has "$a" && [[ -n "${ML_KEY[$a]:-}" ]] && { _ml_jellyseerr_arr "$a" || rc=1; }
    done
  fi
  [[ $rc -eq 0 ]] && { _ml_js POST /api/v1/settings/initialize >/dev/null || rc=1; }
  rm -f "$ML_JS_JAR"
  if [[ $rc -eq 0 ]]; then ok "jellyseerr: set up (sign in with your Jellyfin admin)"; return 0; fi
  ML_SKIPPED+=("Jellyseerr: automatic setup did not finish; open it and complete the wizard (Jellyfin host 'jellyfin' port 8096, Sonarr/Radarr hosts as container names)")
  return 0
}

# ---------------------------------------------------------------- Prowlarr

_ml_prowlarr_apps() {
  local base key app vals
  base="$(_ml_arr_base prowlarr)"; key="${ML_KEY[prowlarr]}"
  for app in sonarr radarr lidarr; do
    _ml_has "$app" && [[ -n "${ML_KEY[$app]:-}" ]] || continue
    vals="$(K="${ML_KEY[$app]}" jq -nc \
      --arg pu "http://prowlarr:$(_ml_iport prowlarr)" --arg bu "http://$app:$(_ml_iport "$app")" \
      '{prowlarrUrl:$pu, baseUrl:$bu, apiKey:$ENV.K}')"
    _ml_upsert "$base" "$key" applications "impl:${app^}" "${app^}" "$vals" '{"syncLevel":"fullSync"}' || return 1
  done
}

FLARE_TAG_ID=""
_ml_prowlarr_flare() {
  _ml_has flaresolverr || return 0
  local base key tags
  base="$(_ml_arr_base prowlarr)"; key="${ML_KEY[prowlarr]}"
  tags="$(_ml_api GET "$base/tag" "$key")" || return 1
  FLARE_TAG_ID="$(jq -r '[.[] | select(.label == "flaresolverr")][0].id // empty' <<<"$tags")"
  if [[ -z "$FLARE_TAG_ID" ]]; then
    FLARE_TAG_ID="$(_ml_api POST "$base/tag" "$key" '{"label":"flaresolverr"}' | jq -r '.id')" || return 1
  fi
  _ml_upsert "$base" "$key" indexerProxy "impl:FlareSolverr" "FlareSolverr" \
    "$(jq -nc --arg h "http://flaresolverr:$(_ml_iport flaresolverr)/" '{host:$h, requestTimeout:60}')" \
    "$(jq -nc --argjson t "$FLARE_TAG_ID" '{tags:[$t]}')" || return 1
}

_ml_prowlarr_indexers() {
  local f="$ML_DIR/indexers.list" base key pid kind name url flags secret vals extra tags sel n=0 bad=0
  base="$(_ml_arr_base prowlarr)"; key="${ML_KEY[prowlarr]}"
  pid="$(_ml_api GET "$base/appprofile" "$key" | jq -r '.[0].id // 1')" || return 1
  while IFS='|' read -r kind name url flags secret; do
    kind="$(_ml_trim "$kind")"; name="$(_ml_trim "$name")"; url="$(_ml_trim "$url")"; flags="$(_ml_trim "$flags")"
    [[ -n "$kind" && -n "$name" ]] || continue
    tags='[]'
    if [[ "$flags" == *flare* ]]; then
      if [[ -n "$FLARE_TAG_ID" ]]; then tags="[$FLARE_TAG_ID]"
      else warn "indexer '$name' wants FlareSolverr but the service is not enabled"; fi
    fi
    extra="$(jq -nc --argjson p "$pid" --argjson t "$tags" '{enable:true, appProfileId:$p, priority:25, tags:$t}')"
    case "$kind" in
      newznab|torznab)
        [[ -n "$url" && "$url" != "-" && -n "$secret" ]] || { warn "indexer '$name': URL and API key are required"; bad=$((bad + 1)); continue; }
        sel="impl:${kind^}"
        vals="$(U="$url" K="$secret" jq -nc '{baseUrl:$ENV.U, apiKey:$ENV.K}')" ;;
      public)
        sel="def:$name"
        vals='{}'
        [[ -n "$url" && "$url" != "-" ]] && vals="$(U="$url" jq -nc '{baseUrl:$ENV.U}')" ;;
      definition)
        sel="def:$name"
        vals="$(F="$secret" jq -nc '$ENV.F | split(";") | map(select(length > 0) | capture("^(?<k>[^=]+)=(?<v>.*)$")) | map({(.k): .v}) | add // {}')" ;;
      *) warn "indexer '$name': unknown type '$kind' (use newznab, torznab, public or definition)"; bad=$((bad + 1)); continue ;;
    esac
    if _ml_upsert "$base" "$key" indexer "$sel" "$name" "$vals" "$extra"; then n=$((n + 1)); else bad=$((bad + 1)); fi
  done < <(_ml_entries "$f")
  [[ $n -gt 0 || $bad -gt 0 ]] || ML_SKIPPED+=("Prowlarr has no indexers (add some to $f, then re-run)")
  [[ $bad -eq 0 ]]
}

_ml_prowlarr() {
  _ml_prowlarr_apps && _ml_prowlarr_flare && _ml_prowlarr_indexers
}

# ---------------------------------------------------------------- Jellyfin

_ml_jellyfin() {
  local base pub wiz H0 HT tok body cfgjson changed=0 rn ru
  base="http://$ML_HOST:$(_ml_port jellyfin)"
  _ml_wait "$base/System/Info/Public" || { warn "Jellyfin did not come up"; return 1; }
  pub="$(curl -sS --max-time 20 "$base/System/Info/Public")" || return 1
  wiz="$(jq -r "$ML_JQ_G"' (g("startupwizardcompleted")) // false' <<<"$pub")"
  H0='Authorization: MediaBrowser Client="serverforge", Device="serverforge", DeviceId="serverforge", Version="1.0"'

  if [[ "$wiz" != "true" ]]; then
    [[ -n "${JF_USER:-}" ]] || _ml_save JF_USER admin
    [[ -n "${JF_PASS:-}" ]] || _ml_save JF_PASS "$(_ml_genpass)"
    log "Jellyfin: running first-run wizard (admin user '$JF_USER')"
    body="$(jq -nc --arg c "${JELLYFIN_UI_CULTURE:-en-US}" --arg k "${JELLYFIN_COUNTRY:-US}" --arg l "${JELLYFIN_METADATA_LANG:-en}" \
      '{UICulture:$c, MetadataCountryCode:$k, PreferredMetadataLanguage:$l}')"
    _ml_http POST "$base/Startup/Configuration" "$H0" "$body" >/dev/null || return 1
    _ml_http GET "$base/Startup/User" "$H0" >/dev/null || true
    body="$(U="$JF_USER" P="$JF_PASS" jq -nc '{Name:$ENV.U, Password:$ENV.P}')"
    _ml_http POST "$base/Startup/User" "$H0" "$body" >/dev/null || return 1
    _ml_http POST "$base/Startup/RemoteAccess" "$H0" '{"EnableRemoteAccess":true,"EnableAutomaticPortMapping":false}' >/dev/null || return 1
    _ml_http POST "$base/Startup/Complete" "$H0" >/dev/null || return 1
  elif [[ -z "${JF_USER:-}" || -z "${JF_PASS:-}" ]]; then
    ML_SKIPPED+=("Jellyfin was already set up by hand: put JF_USER and JF_PASS (an admin) in $ML_DIR/credentials.env to let serverforge install plugins and libraries")
    return 0
  fi

  body="$(U="$JF_USER" P="$JF_PASS" jq -nc '{Username:$ENV.U, Pw:$ENV.P}')"
  tok="$(_ml_http POST "$base/Users/AuthenticateByName" "$H0" "$body" | jq -r "$ML_JQ_G"' g("accesstoken") // empty')" || tok=""
  [[ -n "$tok" ]] || { warn "Jellyfin: login as '$JF_USER' failed"; return 1; }
  HT="$H0, Token=\"$tok\""

  # --- third-party plugin repositories ("Name|URL" separated by ';')
  if [[ -n "${JELLYFIN_PLUGIN_REPOS:-}" ]]; then
    cfgjson="$(_ml_http GET "$base/System/Configuration" "$HT")" || return 1
    while IFS='|' read -r rn ru; do
      rn="$(_ml_trim "$rn")"; ru="$(_ml_trim "$ru")"
      [[ -n "$rn" && -n "$ru" ]] || continue
      if ! jq -e --arg u "$ru" 'any(.PluginRepositories[]?; .Url == $u)' <<<"$cfgjson" >/dev/null; then
        cfgjson="$(jq -c --arg n "$rn" --arg u "$ru" '.PluginRepositories += [{Name:$n, Url:$u, Enabled:true}]' <<<"$cfgjson")"
        changed=1; log "Jellyfin: plugin repository '$rn' added"
      fi
    done < <(tr ';' '\n' <<<"$JELLYFIN_PLUGIN_REPOS")
    if [[ $changed -eq 1 ]]; then
      _ml_http POST "$base/System/Configuration" "$HT" "$cfgjson" >/dev/null || return 1
    fi
  fi

  # --- plugins
  local installed pkgs p info guid ver need_restart=0 failed=0
  installed="$(_ml_http GET "$base/Plugins" "$HT")" || return 1
  pkgs="$(_ml_http GET "$base/Packages" "$HT")" || return 1
  while IFS= read -r p; do
    p="$(_ml_trim "$p")"; [[ -n "$p" ]] || continue
    if jq -e --arg n "$p" "$ML_JQ_G"' any(.[]; (g("name") // "" | ascii_downcase) == ($n | ascii_downcase))' <<<"$installed" >/dev/null 2>&1; then
      log "Jellyfin: plugin '$p' already installed"; continue
    fi
    info="$(jq -c --arg n "$p" "$ML_JQ_G"'
        [.[] | select((g("name") // "" | ascii_downcase) == ($n | ascii_downcase))][0] // empty
        | {name: g("name"), guid: g("guid"),
           version: ((g("versions") // []) | max_by(g("timestamp") // g("version") // "") | g("version"))}' <<<"$pkgs")"
    if [[ -z "$info" || "$(jq -r '.version // empty' <<<"$info")" == "" ]]; then
      warn "Jellyfin: plugin '$p' not found in any configured repository"; failed=$((failed + 1)); continue
    fi
    guid="$(jq -r '.guid' <<<"$info")"; ver="$(jq -r '.version' <<<"$info")"
    if _ml_http POST "$base/Packages/Installed/$(_ml_uri "$p")?assemblyGuid=$guid&version=$(_ml_uri "$ver")" "$HT" >/dev/null; then
      log "Jellyfin: plugin '$p' $ver installed"; need_restart=1
    else
      failed=$((failed + 1))
    fi
  done < <(tr ',' '\n' <<<"${JELLYFIN_PLUGINS:-}")
  if [[ $need_restart -eq 1 ]]; then
    log "Jellyfin: restarting to activate plugins"
    _ml_http POST "$base/System/Restart" "$HT" >/dev/null || warn "restart request failed; restart the jellyfin container manually"
    _ml_wait_restart "$base/System/Info/Public" || { warn "Jellyfin did not come back after restart"; return 1; }
  fi

  # --- libraries ("Name:type:path" separated by ';')
  local vf ln lt lp
  vf="$(_ml_http GET "$base/Library/VirtualFolders" "$HT")" || return 1
  while IFS=':' read -r ln lt lp; do
    ln="$(_ml_trim "$ln")"; lt="$(_ml_trim "$lt")"; lp="$(_ml_trim "$lp")"
    [[ -n "$ln" && -n "$lt" && -n "$lp" ]] || continue
    if jq -e --arg n "$ln" "$ML_JQ_G"' any(.[]; g("name") == $n)' <<<"$vf" >/dev/null; then continue; fi
    if _ml_http POST "$base/Library/VirtualFolders?name=$(_ml_uri "$ln")&collectionType=$(_ml_uri "$lt")&paths=$(_ml_uri "$lp")&refreshLibrary=false" "$HT" '{"LibraryOptions":{}}' >/dev/null; then
      log "Jellyfin: library '$ln' ($lp) added"
    else
      failed=$((failed + 1))
    fi
  done < <(tr ';' '\n' <<<"${JELLYFIN_LIBRARIES:-}")
  _ml_jellyfin_hw "$base" "$HT" || failed=$((failed + 1))
  _ml_http POST "$base/Library/Refresh" "$HT" >/dev/null || true
  [[ $failed -eq 0 ]]
}

# Unpackerr: the *arr apps' addresses and API keys, so it unpacks archived downloads for them to import
_ml_unpackerr() {
  local f="${MEDIA_CONFIG_ROOT:-/srv/appdata}/unpackerr/unpackerr.env" body="" app up
  for app in sonarr radarr lidarr; do
    _ml_has "$app" && [[ -n "${ML_KEY[$app]:-}" ]] || continue
    up="${app^^}"
    body+="UN_${up}_0_URL=http://$app:$(_ml_iport "$app")
UN_${up}_0_API_KEY=${ML_KEY[$app]}
UN_${up}_0_PATHS_0=/data/downloads
"
  done
  [[ -n "$body" ]] || { log "unpackerr: no Sonarr/Radarr/Lidarr to work for"; return 0; }
  install -d -m 0755 "$(dirname "$f")"
  write_file "$f" 0600 <<<"# managed by serverforge (medialink): API keys, root-only
$body"
  if [[ "$FILE_CHANGED" -eq 1 && "$DRY_RUN" != 1 ]]; then
    "$ML_DOCKER" compose -f "${MEDIA_CONFIG_ROOT:-/srv/appdata}/stack/compose.yaml" up -d --force-recreate unpackerr >/dev/null 2>&1 \
      || { warn "unpackerr: could not restart it with its keys"; return 1; }
    log "unpackerr: connected to $(grep -o '^UN_[A-Z]*_0_URL' "$f" | sed 's/UN_\(.*\)_0_URL/\1/' | tr 'A-Z\n' 'a-z ' | sed 's/ $//')"
  fi
}

# sf-diskguard: pause the downloads before the media disk fills up (MEDIA_MIN_FREE_GB, 0 = off),
# resume them when there is room; it reads the logins from credentials.env, so it lives here.
_ml_diskguard() {
  local R="${ML_SYSROOT:-}" min="${MEDIA_MIN_FREE_GB:-20}" changed=0
  [[ "$min" =~ ^[0-9]+$ ]] || { warn "MEDIA_MIN_FREE_GB must be a number of GB (0 = off)"; return 1; }
  write_file "$R/usr/local/sbin/sf-diskguard" 0755 <"$FORGE_DIR/media/sf-diskguard"
  write_file "$R/etc/serverforge/media/diskguard.env" 0600 <<EOF
# managed by serverforge (medialink)
MEDIA_ROOT=$(printf '%q' "${MEDIA_ROOT:-/srv/media}")
MIN_FREE_GB=$min
CREDS=$(printf '%q' "$ML_DIR/credentials.env")
QBIT_URL=http://$ML_HOST:$(_ml_port qbittorrent)
SAB_URL=http://$ML_HOST:$(_ml_port sabnzbd)
SAB_INI=$(printf '%q' "${MEDIA_CONFIG_ROOT:-/srv/appdata}/sabnzbd/sabnzbd.ini")
EOF
  write_file "$R/etc/systemd/system/sf-diskguard.service" 0644 <<'EOF'
# managed by serverforge (medialink)
[Unit]
Description=serverforge: pause downloads before the media disk fills up

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/sf-diskguard
EOF
  [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
  write_file "$R/etc/systemd/system/sf-diskguard.timer" 0644 <<'EOF'
# managed by serverforge (medialink)
[Unit]
Description=serverforge: check the media disk every 5 minutes

[Timer]
OnBootSec=3min
OnUnitActiveSec=5min

[Install]
WantedBy=timers.target
EOF
  [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
  if [[ -z "$R" ]] && have systemctl; then
    [[ $changed -eq 1 ]] && run systemctl daemon-reload
    run systemctl enable --now --quiet sf-diskguard.timer
  fi
  return 0
}

# Bazarr (subtitles): connected to Sonarr and Radarr, and, the first time (no languages profile yet), a
# profile "serverforge" with BAZARR_LANGUAGES as the default for series and movies. The subtitle
# providers stay yours to pick: most want an account of your own. Bazarr takes form fields named
# settings-<section>-<key>, like its own web UI sends them.
_ml_bazarr() {
  local base yaml="$MEDIA_CONFIG_ROOT/bazarr/config/config.yaml" key="" i hdr pairs profiles out
  base="http://$ML_HOST:$(_ml_port bazarr)"
  _ml_wait "$base/" || { warn "Bazarr did not come up"; return 1; }
  for ((i = 0; i < ML_WAIT; i++)); do
    key="$(sed -n '/^auth:/,/^[^ ]/s/^  apikey: *//p' "$yaml" 2>/dev/null | tr -d "\"' ")"
    [[ -n "$key" ]] && break; sleep "$ML_SLEEP"
  done
  [[ -n "$key" ]] || { warn "Bazarr: no API key in $yaml"; return 1; }
  pairs='[]'
  local app
  for app in sonarr radarr; do
    _ml_has "$app" && [[ -n "${ML_KEY[$app]:-}" ]] || continue
    pairs="$(AK="${ML_KEY[$app]}" jq -c --arg a "$app" --arg p "$(_ml_iport "$app")" \
      '. + [["settings-general-use_\($a)", "true"], ["settings-\($a)-ip", $a], ["settings-\($a)-port", $p],
            ["settings-\($a)-base_url", "/"], ["settings-\($a)-ssl", "false"], ["settings-\($a)-apikey", $ENV.AK]]' <<<"$pairs")"
  done
  profiles="$(_ml_http GET "$base/api/system/languages/profiles" "X-API-KEY: $key")" || return 1
  if [[ "$(jq 'length' <<<"$profiles")" == 0 ]]; then
    # ISO 639-1 codes; the profile asks for each of them, normal subtitles (not forced, not hearing-impaired)
    pairs="$(jq -c --arg l "$BAZARR_LANGUAGES" '($l | split(" ") | map(select(. != ""))) as $langs
      | . + ($langs | map(["languages-enabled", .]))
          + [["languages-profiles", ([{profileId: 1, name: "serverforge", cutoff: null, mustContain: [], mustNotContain: [], originalFormat: false,
               items: ($langs | to_entries | map({id: (.key + 1), language: .value, audio_exclude: "False", audio_only_include: "False", hi: "False", forced: "False"}))}] | tojson)],
             ["settings-general-serie_default_enabled", "true"], ["settings-general-serie_default_profile", "1"],
             ["settings-general-movie_default_enabled", "true"], ["settings-general-movie_default_profile", "1"]]' <<<"$pairs")"
    log "bazarr: languages profile 'serverforge' ($BAZARR_LANGUAGES) for new series and movies"
  else
    log "bazarr: keeping your languages profiles"
  fi
  [[ "$(jq 'length' <<<"$pairs")" -gt 0 ]] || return 0
  # form-encoded, on stdin (the API keys never reach a command line)
  hdr="$(mktemp)"; chmod 600 "$hdr"; printf 'X-API-KEY: %s\n' "$key" >"$hdr"
  out="$(jq -r 'map("\(.[0] | @uri)=\(.[1] | @uri)") | join("&")' <<<"$pairs" \
    | curl -sS -o /dev/null -w '%{http_code}' --max-time 60 -X POST -H "@$hdr" -H 'Content-Type: application/x-www-form-urlencoded' --data-binary @- "$base/api/system/settings" || true)"
  rm -f "$hdr"
  [[ "$out" == 204 || "$out" == 200 ]] || { warn "bazarr: saving the settings failed (HTTP ${out:-000})"; return 1; }
  log "bazarr: connected to$(_ml_has sonarr && echo " sonarr")$(_ml_has radarr && echo " radarr")"
}

# Navidrome: the admin account (first start only) and, with Lidarr, its Subsonic connection so new
# albums show up right after import instead of at the next scheduled scan.
# Audiobookshelf: its root account (a fresh install gives it to whoever opens it first), and libraries
# for audiobooks and podcasts. The login goes to credentials.env (ABS_USER, ABS_PASS) like the others.
_ml_audiobookshelf() {
  local base st body tok libs
  base="http://$ML_HOST:$(_ml_port audiobookshelf)"
  _ml_wait "$base/status" || { warn "Audiobookshelf did not come up"; return 1; }
  [[ -n "${ABS_USER:-}" ]] || _ml_save ABS_USER root
  [[ -n "${ABS_PASS:-}" ]] || _ml_save ABS_PASS "$(_ml_genpass)"
  st="$(_ml_http GET "$base/status" "Accept: application/json")" || return 1
  body="$(U="$ABS_USER" P="$ABS_PASS" jq -nc '{username: $ENV.U, password: $ENV.P}')"
  if [[ "$(jq -r '.isInit' <<<"$st")" == false ]]; then
    _ml_http POST "$base/init" "Accept: application/json" "$(jq -c '{newRoot: .}' <<<"$body")" >/dev/null || return 1
    ok "Audiobookshelf: root account '$ABS_USER' created"
  fi
  tok="$(_ml_http POST "$base/login" "Accept: application/json" "$body" 2>/dev/null | jq -r '.user.accessToken // .user.token // empty')" || tok=""
  if [[ -z "$tok" ]]; then
    ML_SKIPPED+=("Audiobookshelf was set up by hand: put its root login in $ML_DIR/credentials.env (ABS_USER, ABS_PASS) so serverforge (and the app) can use it")
    return 0
  fi
  libs="$(_ml_http GET "$base/api/libraries" "Authorization: Bearer $tok")" || return 1
  local name path kind
  while read -r name path kind; do
    jq -e --arg p "$path" '[(.libraries // .)[] | .folders[]?.fullPath] | index($p)' <<<"$libs" >/dev/null && continue
    _ml_http POST "$base/api/libraries" "Authorization: Bearer $tok" \
      "$(jq -nc --arg n "$name" --arg p "$path" --arg k "$kind" '{name: $n, folders: [{fullPath: $p}], mediaType: $k}')" >/dev/null || return 1
    log "Audiobookshelf: library $name ($path) added"
  done <<'LIBS'
Audiobooks /audiobooks book
Podcasts /podcasts podcast
LIBS
  return 0
}

_ml_navidrome() {
  local base body code out
  base="http://$ML_HOST:$(_ml_port navidrome)"
  _ml_wait "$base/app/" || { warn "Navidrome did not come up"; return 1; }
  [[ -n "${ND_USER:-}" ]] || _ml_save ND_USER admin
  [[ -n "${ND_PASS:-}" ]] || _ml_save ND_PASS "$(_ml_genpass)"
  body="$(U="$ND_USER" P="$ND_PASS" jq -nc '{username: $ENV.U, password: $ENV.P}')"
  out="$(mktemp)"
  code="$(printf '%s' "$body" | curl -sS -o "$out" -w '%{http_code}' --max-time 20 -H 'Content-Type: application/json' --data-binary @- "$base/auth/login" || true)"
  if [[ "$code" == 200 ]]; then
    log "Navidrome: stored login works"
  else
    code="$(printf '%s' "$body" | curl -sS -o "$out" -w '%{http_code}' --max-time 20 -H 'Content-Type: application/json' --data-binary @- "$base/auth/createAdmin" || true)"
    if [[ "$code" =~ ^2 ]]; then
      ok "Navidrome: admin '$ND_USER' created"
    else
      rm -f "$out"
      ML_SKIPPED+=("Navidrome already has an admin serverforge did not create: put ND_USER and ND_PASS (that admin) in $ML_DIR/credentials.env so Lidarr can tell it about new music")
      return 0
    fi
  fi
  rm -f "$out"
  if _ml_has lidarr; then
    local key lbase schema extra vals
    key="$(_ml_key lidarr)" || return 1
    lbase="$(_ml_arr_base lidarr)"
    schema="$(_ml_api GET "$lbase/notification/schema" "$key")" || return 1
    extra="$(jq -c '[.[] | select(.implementation == "Subsonic")][0] // {} | to_entries
        | map(select(.key | test("^on(ReleaseImport|Upgrade|Rename|TrackRetag|.*Delete.*)$")))
        | map({key: .key, value: true}) | from_entries' <<<"$schema")"
    vals="$(U="$ND_USER" P="$ND_PASS" jq -nc --argjson port "$(_ml_iport navidrome)" \
      '{host: "navidrome", port: $port, useSsl: false, urlBase: "", username: $ENV.U, password: $ENV.P, notify: false, updateLibrary: true}')"
    _ml_upsert "$lbase" "$key" notification impl:Subsonic "Navidrome" "$vals" "$extra" || return 1
  fi
}

# Jellyfin hardware transcoding, from what the gpu module found (gpu.json): Intel QuickSync, VA-API or NVIDIA NVENC,
# exactly the codecs the GPU decodes and encodes, low-power encoders where the HuC can run.
# Only fields this Jellyfin version has are changed (JELLYFIN_HW_ACCEL=no leaves it alone).
_ml_jellyfin_hw() {
  local base="$1" HT="$2" gj="${GPU_ETC:-/etc/serverforge/gpu}/gpu.json" cur new
  [[ "${JELLYFIN_HW_ACCEL:-auto}" == no ]] && return 0
  if [[ ! -r "$gj" ]]; then
    log "Jellyfin: no GPU recorded, transcoding stays on the CPU (the gpu module sets it up when there is one)"
    return 0
  fi
  cur="$(_ml_http GET "$base/System/Configuration/encoding" "$HT")" || return 1
  new="$(jq -c --slurpfile g "$gj" '
    ($g[0]) as $g
    | def on(l; c): ((l // []) | index(c)) != null;
    ({h264: "h264", hevc: "hevc", mpeg2: "mpeg2video", vc1: "vc1", vp8: "vp8", vp9: "vp9", av1: "av1"}) as $names
    | (($g.vendor == "intel") and ($g.huc != "off")) as $lp
    | ({HardwareAccelerationType: $g.method} + (if $g.method == "nvenc" then {} else {VaapiDevice: $g.device, QsvDevice: $g.device} end)
       + {EnableHardwareEncoding: true,
       HardwareDecodingCodecs: ([$g.decode[]? | $names[.] // empty] | unique),
       EnableDecodingColorDepth10Hevc: on($g.decode; "hevc10"),
       EnableDecodingColorDepth10Vp9: on($g.decode; "vp9_10"),
       AllowHevcEncoding: on($g.encode; "hevc"),
       AllowAv1Encoding: on($g.encode; "av1"),
       EnableIntelLowPowerH264HwEncoder: ($lp and on($g.lowpower; "h264")),
       EnableIntelLowPowerHevcHwEncoder: ($lp and on($g.lowpower; "hevc")),
       EnableTonemapping: on($g.decode; "hevc10")}) as $want
    | reduce ($want | to_entries[]) as $e (.; if has($e.key) then .[$e.key] = $e.value else . end)' <<<"$cur")" \
    || { warn "Jellyfin: could not read $gj"; return 1; }
  if [[ "$(jq -S . <<<"$cur")" == "$(jq -S . <<<"$new")" ]]; then
    log "Jellyfin: hardware transcoding already set ($(jq -r .method "$gj"))"
    return 0
  fi
  _ml_http POST "$base/System/Configuration/encoding" "$HT" "$new" >/dev/null || return 1
  log "Jellyfin: hardware transcoding on: $(jq -r '(.method | ascii_upcase) + " on " + .model + ", decodes " + (.decode | join(" ")) + ", encodes " + (.encode | join(" "))' "$gj")"
}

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
  cfg MEDIA_ROOT "/srv/media"
  cfg MEDIA_CONFIG_ROOT "/srv/appdata"
  cfg MEDIA_SERVICES "jellyfin,sonarr,radarr,prowlarr,qbittorrent,sabnzbd"
  cfg JELLYFIN_PLUGINS "Open Subtitles,Playback Reporting"
  cfg JELLYFIN_PLUGIN_REPOS ""
  cfg JELLYFIN_LIBRARIES "Movies:movies:/data/movies;Shows:tvshows:/data/tv;Music:music:/data/music"
  cfg JELLYFIN_UI_CULTURE "en-US"
  cfg JELLYFIN_COUNTRY "US"
  cfg JELLYFIN_METADATA_LANG "en"
  cfg BAZARR_LANGUAGES "$JELLYFIN_METADATA_LANG"
  [[ "$BAZARR_LANGUAGES" =~ ^[a-z]{2}( [a-z]{2})*$ ]] || die "BAZARR_LANGUAGES: two-letter language codes separated by spaces (e.g. \"en it\")"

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
  _ml_has navidrome && _ml_step navidrome _ml_navidrome
  _ml_has audiobookshelf && _ml_step audiobookshelf _ml_audiobookshelf
  _ml_has bazarr && _ml_step bazarr _ml_bazarr
  for app in sonarr radarr lidarr prowlarr; do
    [[ -n "${ML_KEY[$app]:-}" ]] && _ml_step "$app login" _ml_arr_auth "$app"
  done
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
