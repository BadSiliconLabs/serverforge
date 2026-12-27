# shellcheck shell=bash
# medialink (modules/medialink.sh), part: helpers, the credential store, questions, HTTP, the *arr upsert. Sourced by the module; not run on its own.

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
    bazarr) echo 6767 ;; jellystat) echo 3003 ;;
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
