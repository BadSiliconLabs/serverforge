#!/usr/bin/env bash
# modules/photos.sh (Immich) against the Immich mock in tests/mock_media.py and tests/fake_docker.py:
# compose/env files, admin sign-up, settings, family accounts, Caddy site, backup registration,
# idempotency, an admin that serverforge did not create.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'kill "${MOCK_PID:-0}" 2>/dev/null || true; rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }

mkdir -p "$T/bin" "$T/caddy"
printf '#!/usr/bin/env bash\nexec python3 %q "$@"\n' "$HERE/tests/fake_docker.py" >"$T/bin/docker"
printf '#!/usr/bin/env bash\nexit 0\n' >"$T/bin/caddy"; printf '#!/usr/bin/env bash\nexit 0\n' >"$T/bin/systemctl"
chmod +x "$T/bin/"*
echo "# managed by serverforge" >"$T/caddy/Caddyfile"
export FAKE_DOCKER_STATE="$T/docker.json"

python3 "$HERE/tests/mock_media.py" "$T/state.json" >"$T/mock.log" 2>&1 &
MOCK_PID=$!
for _ in $(seq 1 50); do grep -q "mock ready" "$T/mock.log" 2>/dev/null && break; sleep 0.1; done

run_photos() { # [VAR=value...] -> RC
  set +e
  (
    set -Eeuo pipefail
    export PATH="$T/bin:$PATH" DRY_RUN=0 ASSUME_YES=1 CURRENT_MODULE=photos FORGE_DIR="$HERE"
    export PHOTOS_DIR="$T/app" PHOTOS_LIBRARY="$T/library" PHOTOS_ETC="${ETC:-$T/etc}" PHOTOS_DOCKER="$T/bin/docker"
    export PHOTOS_API="http://127.0.0.1:12283/api" PHOTOS_SLEEP=0 PHOTOS_WAIT=20 SF_BACKUP_D="$T/reg" CADDY_DIR="$T/caddy"
    export PHOTOS_USERS="mom@example.com dad@example.com" TIMEZONE="Europe/Rome" BACKUP_DIR="$T/backups"
    export GPU_ETC="$T/no-gpu"   # never this machine's own GPU record
    for kv in "$@"; do export "${kv?}"; done
    # shellcheck disable=SC1091
    . "$HERE/lib/common.sh"; detect_os; PKG="none"
    # shellcheck disable=SC1091
    . "$HERE/modules/photos.sh"
    module_photos
  ) >"$T/out" 2>&1
  RC=$?
  set -e
}
st() { jq -r "$1" "$T/state.json"; }
# The fake only checks that the file exists; a real `docker compose` (outside $T/bin, needs no
# daemon) checks it against the compose schema and fills in the .env values too.
real_compose() { # FILE LABEL
  if docker compose version >/dev/null 2>&1; then
    docker compose -f "$1" config -q 2>"$T/compose.err" && ok "real docker compose accepts the file ($2)" || { bad "docker compose rejects the file ($2)"; cat "$T/compose.err"; }
  else
    echo "  skip real compose check ($2): docker compose not installed"
  fi
}
# Likewise the fake caddy accepts anything; a real one parses the generated site.
real_caddy() { # SITE-FILE LABEL
  if command -v caddy >/dev/null 2>&1; then
    printf 'import %s\n' "$1" >"$T/Caddyfile.real"
    HOME="$T" XDG_DATA_HOME="$T/xdg" XDG_CONFIG_HOME="$T/xdg" caddy validate --adapter caddyfile --config "$T/Caddyfile.real" >"$T/caddy.err" 2>&1 \
      && ok "real caddy accepts the site ($2)" || { bad "caddy rejects the site ($2)"; tail -5 "$T/caddy.err"; }
  else
    echo "  skip real Caddy check ($2): caddy not installed"
  fi
}

echo "== first run"
run_photos
[[ $RC -eq 0 ]] && ok "module succeeded" || { bad "module failed (rc=$RC)"; tail -15 "$T/out"; }
C="$T/app/compose.yaml"
grep -q '"127.0.0.1:2283:2283"' "$C" && ok "published on localhost only" || bad "published port"
grep -q "immich-machine-learning" "$C" && grep -q "ghcr.io/immich-app/immich-server:v3" "$C" && ok "server + machine learning, Immich v3" || bad "compose services"
real_compose "$C" "with machine learning"
[[ "$(stat -c %a "$T/app/.env")" == 600 ]] && grep -qE '^DB_PASSWORD=[0-9a-f]{40}$' "$T/app/.env" && ok "database password generated into a 0600 .env" || bad ".env"
DBPW="$(sed -n 's/^DB_PASSWORD=//p' "$T/app/.env")"
grep -qF "$DBPW" "$C" && bad "database password inside compose.yaml" || ok "compose.yaml holds no password"
ADMIN_PW="$(. "$T/etc/credentials.env"; echo "$PHOTOS_ADMIN_PASSWORD")"
[[ "$(st '.immich.users[] | select(.isAdmin) | .email')" == "admin@photos.local" && "$(st '.immich.users[] | select(.isAdmin) | .password')" == "$ADMIN_PW" ]] \
  && ok "admin created through the API with the recorded password" || bad "admin sign-up"
[[ "$(stat -c %a "$T/etc/credentials.env")" == 600 ]] && ok "credentials file is 0600" || bad "credentials perms"
[[ "$(st '[.immich.users[] | select(.isAdmin | not) | select(.shouldChangePassword == true) | .email] | sort | join(",")')" == "dad@example.com,mom@example.com" ]] \
  && ok "family accounts created, each must change the password at first login" || bad "users: $(st '.immich.users')"
[[ "$(st '.immich.logouts')" == 1 ]] && ok "its API session is closed again" || bad "session left open"
[[ "$(st '.immich.config_puts')" == 0 ]] && ok "settings already right: nothing written" || bad "unneeded settings write"
grep -qx "$T/library" "$T/reg/photos.paths" && grep -qx "$T/app/postgres" "$T/reg/photos.exclude" && grep -qx "$T/library/thumbs" "$T/reg/photos.exclude" \
  && ok "backups: the library, not the live database or thumbnails" || bad "backup registration"

echo "== second run: nothing created twice"
run_photos
[[ $RC -eq 0 && "$(st '.immich.users | length')" == 3 ]] && ok "same three accounts" || { bad "duplicates or failure"; tail -5 "$T/out"; }
[[ "$(sed -n 's/^DB_PASSWORD=//p' "$T/app/.env")" == "$DBPW" ]] && ok "database password kept" || bad "database password changed"

echo "== with a domain and machine learning off"
run_photos PHOTOS_DOMAIN="photos.example.com" PHOTOS_ML=no
[[ $RC -eq 0 ]] && ok "module succeeded" || { bad "domain mode failed"; tail -10 "$T/out"; }
[[ "$(st '.immich.config.server.externalDomain')" == "https://photos.example.com" && "$(st '.immich.config.machineLearning.enabled')" == "false" ]] \
  && ok "share links use https://photos.example.com; machine learning switched off" || bad "system config"
grep -q "immich-machine-learning" "$C" && bad "machine-learning container still there" || ok "no machine-learning container"
real_compose "$C" "without machine learning"
grep -q "^photos.example.com {" "$T/caddy/conf.d/photos.caddy" && grep -q "reverse_proxy 127.0.0.1:2283" "$T/caddy/conf.d/photos.caddy" && ok "Caddy site added" || bad "Caddy site"
real_caddy "$T/caddy/conf.d/photos.caddy" "photos site"

echo "== with a GPU: video transcoding on Intel QuickSync"
mkdir -p "$T/gpu"
printf '%s' '{"vendor":"intel","model":"Intel Iris Xe","device":"/dev/dri/renderD128","method":"qsv","huc":"running"}' >"$T/gpu/gpu.json"
run_photos GPU_ETC="$T/gpu"
[[ $RC -eq 0 ]] && ok "module succeeded" || { bad "GPU run failed"; tail -10 "$T/out"; }
grep -q 'devices: \["/dev/dri/renderD128:/dev/dri/renderD128"\]' "$C" && ok "the render node is passed to immich-server" || bad "no device in compose"
[[ "$(st '.immich.config.ffmpeg.accel')" == qsv && "$(st '.immich.config.ffmpeg.accelDecode')" == true ]] && ok "Immich transcodes with QSV, hardware decoding on" || bad "ffmpeg settings: $(st '.immich.config.ffmpeg')"
real_compose "$C" "with a GPU"
run_photos GPU_ETC="$T/gpu" PHOTOS_HW_ACCEL=no
! grep -q 'devices:' "$C" && ok "PHOTOS_HW_ACCEL=no: no device" || bad "device kept with PHOTOS_HW_ACCEL=no"

echo "== with an NVIDIA card: NVENC, and machine learning on the card"
printf '%s' '{"vendor":"nvidia","model":"NVIDIA GeForce RTX 4060","device":"/dev/nvidia0","method":"nvenc"}' >"$T/gpu/gpu.json"
run_photos GPU_ETC="$T/gpu"
[[ $RC -eq 0 ]] && ok "module succeeded" || { bad "NVIDIA run failed"; tail -10 "$T/out"; }
[[ "$(grep -c 'driver: nvidia' "$C")" == 2 ]] && grep -q 'image: ghcr.io/immich-app/immich-machine-learning:v3-cuda' "$C" && ! grep -q '/dev/nvidia0' "$C" \
  && ok "the card for immich-server and the CUDA machine learning, through Docker's GPU request" || bad "nvidia compose: $(grep -nE 'nvidia|cuda|devices' "$C")"
[[ "$(st '.immich.config.ffmpeg.accel')" == nvenc ]] && ok "Immich transcodes with NVENC" || bad "nvenc: $(st '.immich.config.ffmpeg.accel')"
real_compose "$C" "with an NVIDIA card"

echo "== an Immich admin serverforge did not create"
ETC="$T/etc-other" run_photos
[[ $RC -eq 0 ]] && grep -q "already has an admin that serverforge did not create" "$T/out" && ok "left alone, with instructions" || { bad "foreign admin handling"; tail -5 "$T/out"; }

echo "== a user list with a typo"
run_photos PHOTOS_USERS="not-an-email"
grep -q "skipping 'not-an-email'" "$T/out" && ok "invalid entry skipped with a message" || bad "invalid user entry"

[[ $fail -eq 0 ]] && echo "PHOTOS TESTS PASSED" || { echo "PHOTOS TESTS FAILED"; exit 1; }
