# shellcheck shell=bash
# medialink (modules/medialink.sh), part: Sonarr, Radarr, Lidarr, their logins, Jellyseerr, Prowlarr. Sourced by the module; not run on its own.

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
  if [[ "${ARR_AUTH:-forms}" == sso ]]; then
    _ml_arr_sso "$app" "$base" "$method"
    return $?
  fi
  # back from single sign-on: their own login again
  case "$method" in none|0|""|external) ;; *) log "$app: login already configured ($method)"; return 0 ;; esac
  [[ -n "${ARR_USER:-}" ]] || _ml_save ARR_USER admin
  [[ -n "${ARR_PASS:-}" ]] || _ml_save ARR_PASS "$(_ml_genpass)"
  body="$(U="$ARR_USER" P="$ARR_PASS" jq -c '. + {authenticationMethod:"forms", authenticationRequired:"enabled",
      username:$ENV.U, password:$ENV.P, passwordConfirmation:$ENV.P}' <<<"$cur")"
  _ml_api PUT "$base/config/host" "$key" "$body" >/dev/null || return 1
  ok "$app: web login enabled (user '$ARR_USER'; password in $ML_DIR/credentials.env)"
}

# _ml_arr_sso APP BASE METHOD : ARR_AUTH=sso: the app trusts the single sign-on in front of it (Authelia),
# so there is one login, not two. Only when that is safe: the sso module guards the app's local name, and
# its port answers on 127.0.0.1 only (EXPOSE_<app> unset), so the only way in from outside is through Authelia.
_ml_arr_sso() {
  local app="$1" base="$2" method="$3" f="$MEDIA_CONFIG_ROOT/$1/config.xml" exp="EXPOSE_$1"
  if [[ " $(_ml_sso_protected) " != *" $app "* ]]; then
    warn "$app: ARR_AUTH=sso, but the single sign-on does not guard it (sso and dns modules, SSO_PROTECT): it keeps its own login"
    return 0
  fi
  if [[ -n "${!exp:-}" ]]; then
    warn "$app: ARR_AUTH=sso, but $exp makes it reachable without the single sign-on: it keeps its own login"
    return 0
  fi
  [[ "$method" == external ]] && { log "$app: login through the single sign-on already"; return 0; }
  [[ -w "$f" ]] || { warn "$app: $f is not there to change"; return 1; }
  # the *arr apps take "External" only from config.xml (not through their API): change it, restart
  if grep -q '<AuthenticationMethod>' "$f"; then
    write_file "$f" 0644 < <(sed 's|<AuthenticationMethod>[^<]*</AuthenticationMethod>|<AuthenticationMethod>External</AuthenticationMethod>|' "$f")
  else
    write_file "$f" 0644 < <(sed 's|</Config>|  <AuthenticationMethod>External</AuthenticationMethod>\n</Config>|' "$f")
  fi
  [[ "$DRY_RUN" == 1 ]] && return 0
  chown --reference="$(dirname "$f")" "$f" 2>/dev/null || true
  _ml_compose restart "$app" >/dev/null 2>&1 || { warn "$app: could not restart it"; return 1; }
  _ml_wait_restart "$base/system/status?apikey=${ML_KEY[$app]}"
  ok "$app: one login, through the single sign-on (Authelia); its own login is off"
}

# _ml_sso_protected : the apps the single sign-on guards (the dns module's list)
_ml_sso_protected() {
  # shellcheck source=modules/dns.sh
  ( . "$FORGE_DIR/modules/dns.sh" && _dns_sso_protect ) 2>/dev/null || true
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
  # the TRaSH profile Recyclarr made (RECYCLARR), else the first one
  local want=""
  case "$app:${RECYCLARR:-no}" in
    sonarr:1080p) want="WEB-1080p" ;; sonarr:2160p) want="WEB-2160p" ;; radarr:1080p) want="HD Bluray + WEB" ;; radarr:2160p) want="UHD Bluray + WEB" ;;
  esac
  prof="$(jq -c --arg w "$want" '(.profiles | map(select(.name == $w)) | .[0]) // .profiles[0] // empty' <<<"$t")"; root="$(jq -c '.rootFolders[0] // empty' <<<"$t")"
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
  # (Seerr's MediaServerType: 1 Plex, 2 Jellyfin, 3 Emby; 4 is NOT_CONFIGURED, a fresh install's)
  if [[ "$(jq -r '.mediaServerType // 0' <<<"$pub")" =~ ^[123]$ ]]; then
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
