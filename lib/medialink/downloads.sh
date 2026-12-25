# shellcheck shell=bash
# medialink (modules/medialink.sh), part: qBittorrent and SABnzbd. Sourced by the module; not run on its own.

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
