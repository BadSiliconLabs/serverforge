#!/usr/bin/env bash
# modules/iptv.sh (Tunarr / ErsatzTV) against a fake docker, in temp dirs: dry run changes nothing,
# compose file (localhost port, read-only media at /data, GPU, filler, media network), re-run makes
# no changes, engine switch, refusals (no Jellyfin, no media network, 0.0.0.0), backups, live steps.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }

mkdir -p "$T/bin" "$T/media/movies" "$T/appdata/stack" "$T/dri"
cat >"$T/bin/docker" <<EOS
#!/usr/bin/env bash
echo "docker \$*" >>"$T/docker.log"
if [[ "\$1" == network && -n "\${FAKE_NO_NETWORK:-}" ]]; then echo "Error: No such network" >&2; exit 1; fi
exit 0
EOS
chmod +x "$T/bin/docker"
echo "# media stack (stand-in)" >"$T/appdata/stack/compose.yaml"
C="$T/appdata/iptv/compose.yaml"
UID_="$(id -u)"; GID_="$(id -g)"

run_iptv() { # [VAR=value...] -> RC, output in $T/out
  set +e
  (
    set -Eeuo pipefail
    export PATH="$T/bin:$PATH" DRY_RUN=0 ASSUME_YES=1 CURRENT_MODULE=iptv FORGE_DIR="$HERE" BACKUP_DIR="$T/backups"
    export MEDIA_ROOT="$T/media" MEDIA_CONFIG_ROOT="$T/appdata" MEDIA_PUID="$UID_" MEDIA_PGID="$GID_" TIMEZONE="Europe/Rome"
    export IPTV_DOCKER="$T/bin/docker" IPTV_DRI="$T/dri" IPTV_WAIT=0 SF_BACKUP_D="$T/reg" STEPS_DIR="$T/steps"
    for kv in "$@"; do export "${kv?}"; done
    # shellcheck disable=SC1091
    . "$HERE/lib/common.sh"; detect_os; PKG="none"
    # shellcheck disable=SC1091
    . "$HERE/lib/steps.sh"
    # shellcheck disable=SC1091
    . "$HERE/modules/iptv.sh"
    module_iptv
    [[ "$DRY_RUN" == 1 ]] || steps_iptv
  ) >"$T/out" 2>&1
  RC=$?
  set -e
}
real_compose() { # FILE LABEL
  if docker compose version >/dev/null 2>&1; then
    docker compose -f "$1" config -q 2>"$T/compose.err" && ok "real docker compose accepts the file ($2)" || { bad "docker compose rejects the file ($2)"; cat "$T/compose.err"; }
  else
    echo "  skip real compose check ($2): docker compose not installed"
  fi
}

echo "== dry run through setup.sh, before the media stack exists: lists everything, changes nothing"
mv "$T/appdata/stack/compose.yaml" "$T/stack.bak"
cat >"$T/config.env" <<EOF
MEDIA_ROOT="$T/media"
MEDIA_CONFIG_ROOT="$T/appdata"
EOF
SF_BACKUP_D="$T/reg" "$HERE/setup.sh" -c "$T/config.env" -n -y -m iptv >"$T/dry" 2>&1 && ok "dry run succeeded" || { bad "dry run failed"; tail -15 "$T/dry"; }
grep -q "running the media module first" "$T/dry" && grep -q "would write $T/appdata/stack/compose.yaml" "$T/dry" && ok "the media stack would be set up first" || bad "media stack not handled"
grep -q "would write $C" "$T/dry" && grep -q "mkdir -p $T/media/filler" "$T/dry" && grep -q "would run: docker compose -f $C up -d --remove-orphans" "$T/dry" \
  && ok "folders, compose file and start are listed" || bad "dry run is missing actions"
[[ ! -e "$T/appdata/iptv" && ! -e "$T/media/filler" && ! -e "$T/reg" ]] && ok "nothing was created" || bad "the dry run changed files"
mv "$T/stack.bak" "$T/appdata/stack/compose.yaml"

echo "== first run: Tunarr"
run_iptv
[[ $RC -eq 0 ]] && ok "module succeeded" || { bad "module failed (rc=$RC)"; tail -15 "$T/out"; }
grep -q '^  tunarr:$' "$C" && grep -q 'image: chrisbenincasa/tunarr:latest' "$C" && ok "Tunarr service" || bad "service/image"
grep -q 'ports: \["127.0.0.1:8000:8000"\]' "$C" && ok "UI published on localhost only" || bad "published port"
grep -qF -- "- \"$T/media:/data:ro\"" "$C" && ok "media read-only at /data, like Jellyfin" || bad "media mount"
grep -qF -- "- \"$T/appdata/iptv/tunarr:/config/tunarr\"" "$C" && ok "config persisted under IPTV_CONFIG_ROOT/tunarr" || bad "config mount"
grep -qF -- "- \"$T/dri:/dev/dri\"" "$C" && ok "GPU passed through" || bad "no /dev/dri"
grep -q 'name: media_default' "$C" && grep -q 'external: true' "$C" && ok "joins the media stack's network (reaches http://jellyfin:8096)" || bad "network"
grep -q 'TZ: "Europe/Rome"' "$C" && ok "time zone set (the guide needs it)" || bad "TZ"
! grep -q '/filler' "$C" && ok "filler inside the library needs no extra mount" || bad "unneeded filler mount"
[[ -d "$T/media/filler" && "$(cat "$T/appdata/iptv/.engine")" == tunarr ]] && ok "filler folder created, engine recorded" || bad "filler/marker"
grep -q "compose -f $C config -q" "$T/docker.log" && grep -q "compose -f $C up -d --remove-orphans" "$T/docker.log" && ok "validated, then started" || bad "docker calls"
grep -qx "$T/appdata/iptv" "$T/reg/iptv.paths" && ok "channel data registered for backups" || bad "backup registration"
real_compose "$C" "tunarr"
S="$T/steps/iptv.txt"
grep -q "http://jellyfin:8096" "$S" && grep -q "URL  http://tunarr:8000$" "$S" && grep -q "File or URL  http://tunarr:8000/api/xmltv.xml" "$S" \
  && ok "steps: Jellyfin source, HDHomeRun tuner and XMLTV guide URLs" || { bad "steps"; cat "$S"; }
grep -q "/data/filler inside Tunarr" "$S" && grep -q "VAAPI or QSV" "$S" && ok "steps: filler path inside the engine, GPU hint" || bad "steps details"

echo "== re-run: no changes, no duplicates"
sum="$(md5sum <"$C")"
run_iptv
[[ $RC -eq 0 && "$(md5sum <"$C")" == "$sum" ]] && ! grep -q "wrote $C" "$T/out" && ok "compose file untouched" || bad "re-run changed the compose file"
[[ "$(grep -c 'image:' "$C")" == 1 ]] && ok "exactly one engine service" || bad "duplicate services"

echo "== no GPU, filler outside the library"
run_iptv IPTV_HW_ACCEL=no IPTV_FILLER_DIR="$T/filler"
! grep -q "/dev/dri" "$C" && ok "no device mapping with IPTV_HW_ACCEL=no" || bad "devices still mapped"
grep -qF -- "- \"$T/filler:/filler:ro\"" "$C" && grep -q "$T/filler" "$T/steps/iptv.txt" && grep -q "/filler inside Tunarr" "$T/steps/iptv.txt" \
  && ok "outside filler mounted read-only at /filler" || bad "filler mount"
run_iptv IPTV_DRI="$T/no-such-dri"
! grep -q "/dev/dri" "$C" && grep -q "transcode on the CPU" "$T/out" && ok "host without a GPU: no mapping (the container would not start)" || bad "missing GPU handling"

echo "== switch to ErsatzTV"
: >"$T/docker.log"
run_iptv IPTV_ENGINE=ersatztv
[[ $RC -eq 0 ]] && ok "module succeeded" || { bad "switch failed"; tail -10 "$T/out"; }
grep -q "IPTV_ENGINE changed from tunarr to ersatztv" "$T/out" && grep -q "stay in $T/appdata/iptv/tunarr" "$T/out" && ok "warns where the old channels are" || bad "no switch warning"
grep -q '^  ersatztv:$' "$C" && ! grep -q 'tunarr' "$C" && grep -q 'image: ghcr.io/ersatztv/legacy:v26.11.3' "$C" && ok "service swapped, version pinned" || bad "ersatztv service"
grep -q '"127.0.0.1:8409:8409"' "$C" && grep -qF -- "$T/appdata/iptv/ersatztv:/config\"" "$C" && grep -q -- '- /transcode' "$C" && ok "port 8409, /config, tmpfs /transcode" || bad "ersatztv details"
grep -q "up -d --remove-orphans" "$T/docker.log" && [[ -d "$T/appdata/iptv/tunarr" ]] && ok "old container removed, its data kept" || bad "orphans/data"
grep -q "URL  http://ersatztv:8409$" "$T/steps/iptv.txt" && grep -q "http://ersatztv:8409/iptv/xmltv.xml" "$T/steps/iptv.txt" && ok "steps follow the engine" || bad "ersatztv steps"
real_compose "$C" "ersatztv"
run_iptv IPTV_ENGINE=ersatztv
! grep -q "IPTV_ENGINE changed" "$T/out" && ok "no warning once switched" || bad "repeated warning"

echo "== refusals"
run_iptv MEDIA_SERVICES="sonarr,radarr"
[[ $RC -ne 0 ]] && grep -q "jellyfin is not in MEDIA_SERVICES" "$T/out" && ok "no Jellyfin: clear failure" || bad "missing Jellyfin accepted"
run_iptv FAKE_NO_NETWORK=1
[[ $RC -ne 0 ]] && grep -q "network 'media_default' does not exist" "$T/out" && ok "media stack not running: clear failure" || bad "missing network accepted"
run_iptv IPTV_BIND=0.0.0.0
[[ $RC -ne 0 ]] && grep -q "Docker bypasses the firewall" "$T/out" && ok "0.0.0.0 refused" || bad "0.0.0.0 accepted"
run_iptv IPTV_ENGINE=plex
[[ $RC -ne 0 ]] && grep -q "IPTV_ENGINE must be tunarr or ersatztv" "$T/out" && ok "unknown engine refused" || bad "unknown engine accepted"
run_iptv IPTV_BIND=192.168.1.50
grep -q '"192.168.1.50:8000:8000"' "$C" && grep -q "has no login" "$T/out" && ok "LAN address allowed, with a warning that the UI has no login" || bad "LAN bind"

[[ $fail -eq 0 ]] && echo "IPTV TESTS PASSED" || { echo "IPTV TESTS FAILED"; exit 1; }
