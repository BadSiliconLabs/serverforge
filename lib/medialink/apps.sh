# shellcheck shell=bash
# medialink (modules/medialink.sh), part: Jellyfin (and its hardware transcoding), Unpackerr, the disk guard, Bazarr, Audiobookshelf, Navidrome, Jellystat. Sourced by the module; not run on its own.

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
  local vf ln lt lp auto=true id opts
  is_true "${JELLYFIN_AUTO_COLLECTIONS:-yes}" || auto=false
  vf="$(_ml_http GET "$base/Library/VirtualFolders" "$HT")" || return 1
  # films of a series in their collection (TMDB's: "Dune Collection"), in every movie library, also ones made by hand
  while IFS=$'\t' read -r id ln; do
    [[ -n "$id" ]] || continue
    opts="$(jq -c --arg i "$id" --argjson a "$auto" "$ML_JQ_G"' [.[] | select(g("itemid") == $i)][0] | g("libraryoptions") | .AutomaticallyAddToCollection = $a' <<<"$vf")"
    if _ml_http POST "$base/Library/VirtualFolders/LibraryOptions" "$HT" "$(jq -nc --arg i "$id" --argjson o "$opts" '{Id: $i, LibraryOptions: $o}')" >/dev/null; then
      log "Jellyfin: '$ln': films $( [[ $auto == true ]] && echo "go into their collections by themselves" || echo "no longer put into collections")"
    else
      failed=$((failed + 1))
    fi
  done < <(jq -r --argjson a "$auto" "$ML_JQ_G"' .[] | select(g("collectiontype") == "movies" and ((g("libraryoptions") | .AutomaticallyAddToCollection // false) != $a)) | [g("itemid"), g("name")] | @tsv' <<<"$vf")
  while IFS=':' read -r ln lt lp; do
    ln="$(_ml_trim "$ln")"; lt="$(_ml_trim "$lt")"; lp="$(_ml_trim "$lp")"
    [[ -n "$ln" && -n "$lt" && -n "$lp" ]] || continue
    if jq -e --arg n "$ln" "$ML_JQ_G"' any(.[]; g("name") == $n)' <<<"$vf" >/dev/null; then continue; fi
    if _ml_http POST "$base/Library/VirtualFolders?name=$(_ml_uri "$ln")&collectionType=$(_ml_uri "$lt")&paths=$(_ml_uri "$lp")&refreshLibrary=false" "$HT" \
         "$(jq -nc --argjson a "$auto" --arg t "$lt" '{LibraryOptions: (if $t == "movies" then {AutomaticallyAddToCollection: $a} else {} end)}')" >/dev/null; then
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

# Recyclarr: the TRaSH guides' quality profiles and custom formats in Sonarr and Radarr (RECYCLARR=1080p or 2160p),
# synced now and then every day by its own container. The configs are Recyclarr's own templates (recyclarr config
# create), with only the address and the API key filled in (the key from a 0600 env file, never in the YAML); once
# written they are yours to edit: later runs leave them alone.
_ml_recyclarr() {
  local dir="${MEDIA_CONFIG_ROOT:-/srv/appdata}/recyclarr" env="$ML_DIR/recyclarr.env" app tpl tpls=() body="" f k uid t
  for app in sonarr radarr; do
    _ml_has "$app" && [[ -n "${ML_KEY[$app]:-}" ]] || continue
    case "$app:$RECYCLARR" in
      sonarr:1080p) tpl=sonarr-web-1080p ;; sonarr:2160p) tpl=sonarr-web-2160p ;;
      radarr:1080p) tpl=hd-bluray-web ;; radarr:2160p) tpl=uhd-bluray-web ;;
    esac
    tpls+=("$app:$tpl"); body+="${app^^}_API_KEY=${ML_KEY[$app]}
"
  done
  [[ ${#tpls[@]} -gt 0 ]] || { log "recyclarr: no Sonarr or Radarr to set up"; return 0; }
  install -d -m 0755 "$dir" "$dir/configs"
  # its own server (inside the container) wants a key of its own, generated once and kept
  local rk; rk="$(sed -n 's/^RECYCLARR_API_KEY=//p' "$env" 2>/dev/null)"; rk="${rk:-$(gen_secret 32)}"
  write_file "$env" 0600 <<<"# managed by serverforge (medialink): the API keys Recyclarr uses, root-only
RECYCLARR_API_KEY=$rk
$body"
  uid="$(stat -c %u "$dir")"
  # each app's config, once, from Recyclarr's template; the address and the key (as an environment variable) filled in
  for t in "${tpls[@]}"; do
    app="${t%%:*}"; tpl="${t#*:}"; f="$dir/configs/$tpl.yml"
    [[ -s "$f" ]] && continue
    if [[ "$DRY_RUN" == 1 ]]; then log "[dry-run] would write the $app config from Recyclarr's $tpl template"; continue; fi
    "$ML_DOCKER" run --rm -u "$uid" -v "$dir:/config" "$RECYCLARR_IMAGE" recyclarr config create -t "$tpl" >/dev/null 2>&1 && [[ -s "$f" ]] \
      || { warn "recyclarr: could not create the $app config from its $tpl template"; return 1; }
    k="${app^^}_API_KEY"
    sed -i -E "s#^( +base_url:).*#\1 http://$app:$(_ml_iport "$app")#; s#^( +api_key:).*#\1 !env_var $k#" "$f"
    grep -q "!env_var $k" "$f" || { warn "recyclarr: the $tpl template has no api_key line to fill in"; return 1; }
    log "recyclarr: $app gets the TRaSH profile '$tpl' ($f, yours to adjust)"
  done
  # every day (Recyclarr 9 reads its schedule from settings.yml); a settings.yml of yours is left alone
  [[ -s "$dir/settings.yml" ]] && ! grep -q "managed by serverforge" "$dir/settings.yml" || write_file "$dir/settings.yml" 0644 <<'EOF'
# managed by serverforge (medialink): sync every day. Remove this line to make the file yours.
server:
  schedule:
    cron: "@daily"
EOF
  write_file "$dir/compose.yaml" 0644 <<EOF
# managed by serverforge (medialink): Recyclarr syncs the TRaSH guides into Sonarr/Radarr every day
name: recyclarr
services:
  recyclarr:
    image: $RECYCLARR_IMAGE
    restart: unless-stopped
    user: "$uid"
    env_file: ["$env"]
    environment:
      TZ: "${MEDIA_TZ:-${TIMEZONE:-UTC}}"
    volumes:
      - $dir:/config
    networks: [media]
networks:
  media:
    name: media_default
    external: true
EOF
  [[ "$DRY_RUN" == 1 ]] && return 0
  "$ML_DOCKER" compose -f "$dir/compose.yaml" up -d >/dev/null 2>&1 || { warn "recyclarr: could not start it"; return 1; }
  local out rc _i
  for _i in $(seq 1 "${ML_WAIT:-30}"); do      # its server inside the container takes a moment to listen
    rc=0; out="$("$ML_DOCKER" compose -f "$dir/compose.yaml" exec -T recyclarr recyclarr sync 2>&1)" || rc=$?
    [[ $rc -ne 0 ]] && grep -q "Unable to reach the Recyclarr server" <<<"$out" || break
    sleep "${ML_SLEEP:-2}"
  done
  [[ $rc -eq 0 ]] || { warn "recyclarr: the first sync failed: $(tail -n 3 <<<"$out" | tr '\n' ' ')"; return 1; }
  log "recyclarr: synced the TRaSH profiles into $(printf '%s ' "${tpls[@]%%:*}")(again every day)"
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
# profile "serverforge" with BAZARR_LANGUAGES as the default for series and movies. Subtitle providers:
# BAZARR_PROVIDERS=auto turns on the ones that need no account while none are chosen (most others want an
# account of your own); a list sets exactly those. Bazarr takes form fields named settings-<section>-<key>
# (a list as the same field repeated), like its own web UI sends them.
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
  # subtitle providers: "auto" = the ones that need no account, as long as you have not chosen any yourself;
  # a list = exactly those (every run); "none" = left as they are
  local cur want=""
  cur="$(_ml_http GET "$base/api/system/settings" "X-API-KEY: $key" | jq -r '.general.enabled_providers // [] | join(" ")' 2>/dev/null || true)"
  case "${BAZARR_PROVIDERS:-auto}" in
    none) ;;
    auto) [[ -n "$cur" ]] || want="$BAZARR_FREE_PROVIDERS" ;;
    *) [[ "$cur" == "$BAZARR_PROVIDERS" ]] || want="$BAZARR_PROVIDERS" ;;
  esac
  if [[ -n "$want" ]]; then
    pairs="$(jq -c --arg p "$want" '. + ($p | split(" ") | map(select(. != "")) | map(["settings-general-enabled_providers", .]))' <<<"$pairs")"
    log "bazarr: subtitle providers: $want"
  fi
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

# ---------------------------------------------------------------- Jellystat

# Jellystat (statistics of who watched what): connected to Jellyfin with an API key of its own (made in Jellyfin,
# named "Jellystat"), and its admin made (JS_USER / JS_PASS in credentials.env). Its web page sends the password
# hashed with crypto-js's SHA3 (Keccak-512, not FIPS SHA3), so the hash is made inside its container, from stdin.
_ml_jellystat() {
  local base st state jf H0 HT tok body keys key hash
  base="http://$ML_HOST:$(_ml_port jellystat)"
  _ml_wait "$base/auth/isConfigured" || { warn "Jellystat did not come up"; return 1; }
  _js_state() { _ml_http GET "$base/auth/isConfigured" "Accept: application/json" | jq -r '.state // 0'; }
  # shellcheck disable=SC2016
  _js_hash() {
    local h
    h="$(printf '%s' "$JS_PASS" | _ml_compose exec -T jellystat node -e \
      'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>process.stdout.write(require("crypto-js").SHA3(s).toString()))')" || return 1
    [[ "$h" =~ ^[0-9a-f]{128}$ ]] && printf '%s' "$h"
  }
  state="$(_js_state)" || return 1
  if [[ "$state" -ge 2 ]]; then log "Jellystat: already set up"; return 0; fi
  # its own order (as its first page does): the admin first (state 1), then the Jellyfin connection (state 2)
  if [[ "$state" -lt 1 ]]; then
    [[ -n "${JS_USER:-}" ]] || _ml_save JS_USER admin
    [[ -n "${JS_PASS:-}" ]] || _ml_save JS_PASS "$(_ml_genpass)"
    hash="$(_js_hash)" || { warn "Jellystat: could not hash its password (crypto-js in its container)"; return 1; }
    body="$(U="$JS_USER" H="$hash" jq -nc '{username: $ENV.U, password: $ENV.H}')"
    _ml_http POST "$base/auth/createuser" "Accept: application/json" "$body" >/dev/null || return 1
    state="$(_js_state)" || return 1
    [[ "$state" -ge 1 ]] || { warn "Jellystat: it did not take the admin (half set up by hand? its first page finishes it)"; return 1; }
    ok "Jellystat: admin '$JS_USER' made"
  fi
  [[ -n "${JF_USER:-}" && -n "${JF_PASS:-}" ]] || { ML_SKIPPED+=("Jellystat: no Jellyfin admin login in $ML_DIR/credentials.env (JF_USER, JF_PASS) to make its API key; connect it on its page"); return 0; }
  jf="http://$ML_HOST:$(_ml_port jellyfin)"
  H0='Authorization: MediaBrowser Client="serverforge", Device="serverforge", DeviceId="serverforge", Version="1.0"'
  body="$(U="$JF_USER" P="$JF_PASS" jq -nc '{Username:$ENV.U, Pw:$ENV.P}')"
  tok="$(_ml_http POST "$jf/Users/AuthenticateByName" "$H0" "$body" | jq -r "$ML_JQ_G"' g("accesstoken") // empty')" || tok=""
  [[ -n "$tok" ]] || { warn "Jellystat: could not sign in to Jellyfin as '$JF_USER'"; return 1; }
  HT="$H0, Token=\"$tok\""
  keys="$(_ml_http GET "$jf/Auth/Keys" "$HT")" || return 1
  key="$(jq -r '[.Items[]? | select(.AppName == "Jellystat") | .AccessToken][0] // empty' <<<"$keys")"
  if [[ -z "$key" ]]; then
    _ml_http POST "$jf/Auth/Keys?app=Jellystat" "$HT" >/dev/null || return 1
    key="$(_ml_http GET "$jf/Auth/Keys" "$HT" | jq -r '[.Items[]? | select(.AppName == "Jellystat") | .AccessToken][0] // empty')" || key=""
    [[ -n "$key" ]] || { warn "Jellystat: Jellyfin made no API key"; return 1; }
    log "Jellystat: an API key for it in Jellyfin (Dashboard > API Keys: Jellystat)"
  fi
  # it reaches Jellyfin by its name on the stack's network
  body="$(K="$key" jq -nc '{JF_HOST: "http://jellyfin:8096", JF_API_KEY: $ENV.K}')"
  _ml_http POST "$base/auth/configSetup" "Accept: application/json" "$body" >/dev/null || return 1
  ok "Jellystat: connected to Jellyfin"
  # its first full sync now (it would wait for its schedule): the libraries and items show at once
  if [[ -n "${JS_PASS:-}" ]] && hash="$(_js_hash)"; then
    body="$(U="${JS_USER:-admin}" H="$hash" jq -nc '{username: $ENV.U, password: $ENV.H}')"
    tok="$(_ml_http POST "$base/auth/login" "Accept: application/json" "$body" | jq -r '.token // empty')" || tok=""
    if [[ -n "$tok" ]] && _ml_http GET "$base/sync/beginSync" "Authorization: Bearer $tok" >/dev/null; then log "Jellystat: first sync started"; fi
  fi
  return 0
}
