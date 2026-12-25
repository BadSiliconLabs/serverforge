#!/usr/bin/env bash
# photos: your own Google Photos: Immich (phone backup, timeline, albums, sharing, faces, search).
# shellcheck shell=bash
#
# The stack is Immich's own compose file (server, machine learning, Valkey, its pinned PostgreSQL),
# published on localhost / your LAN / HTTPS through Caddy. The admin account and family accounts are
# created through Immich's API, the public address and machine-learning switch are set in its config,
# and the photo library is registered with the backup module (Immich dumps its database daily
# into the library itself, so the live database files are left out of backups).

PHOTOS_SLEEP="${PHOTOS_SLEEP:-3}"
PHOTOS_WAIT="${PHOTOS_WAIT:-100}"
PHOTOS_DOCKER="${PHOTOS_DOCKER:-docker}"

_ph_save() {
  local f="$PHOTOS_ETC/credentials.env" tmp
  tmp="$(mktemp)"
  { grep -v "^$1=" "$f" 2>/dev/null || true; printf '%s=%q\n' "$1" "$2"; } >"$tmp"
  install -m 0600 "$tmp" "$f"; rm -f "$tmp"
}
_ph_saved() { ( [[ -r "$PHOTOS_ETC/credentials.env" ]] && . "$PHOTOS_ETC/credentials.env"; printf '%s' "${!1:-}" ); }

# _ph_api METHOD PATH [JSON] : Immich API call, authenticated when a session is open
_ph_api() { http_req "$1" "$PHOTOS_API$2" "${PH_HDR:-}" "${3:-}"; }

# sign in as the admin; the token goes to a 0600 header file, never to a command line
_ph_login() {
  local email="$1" pw="$2" body tok
  body="$(E="$email" P="$pw" jq -nc '{email: $ENV.E, password: $ENV.P}')"
  tok="$(_ph_api POST /auth/login "$body" | jq -r '.accessToken // empty')" || tok=""
  [[ -n "$tok" ]] || return 1
  PH_HDR="$(mktemp)"; chmod 600 "$PH_HDR"
  printf 'Authorization: Bearer %s\n' "$tok" >"$PH_HDR"
}
_ph_logout() {
  [[ -n "${PH_HDR:-}" ]] || return 0
  _ph_api POST /auth/logout >/dev/null 2>&1 || true
  rm -f "$PH_HDR"; PH_HDR=""
}

module_photos() {
  cfg PHOTOS_DIR "${MEDIA_CONFIG_ROOT:-/srv/appdata}/photos"
  cfg PHOTOS_LIBRARY "/srv/photos"
  cfg PHOTOS_DOMAIN ""
  cfg PHOTOS_BIND "127.0.0.1"
  cfg PHOTOS_PORT "2283"
  cfg PHOTOS_VERSION "v3"
  cfg PHOTOS_ML "yes"
  cfg PHOTOS_ADMIN_EMAIL "admin@photos.local"
  cfg PHOTOS_ADMIN_PASSWORD ""
  cfg PHOTOS_USERS ""
  PHOTOS_ETC="${PHOTOS_ETC:-/etc/serverforge/photos}"

  [[ "$PHOTOS_PORT" =~ ^[0-9]+$ && "$PHOTOS_PORT" -ge 1 && "$PHOTOS_PORT" -le 65535 ]] || die "PHOTOS_PORT must be a port number"
  [[ -z "$PHOTOS_DOMAIN" ]] || valid_hostname "$PHOTOS_DOMAIN" || die "PHOTOS_DOMAIN '$PHOTOS_DOMAIN' is not a valid domain name"
  [[ "$PHOTOS_VERSION" =~ ^(v[0-9]+(\.[0-9]+){0,2}|release)$ ]] || die "PHOTOS_VERSION must look like v3, v3.1.0 or release"
  [[ "$PHOTOS_LIBRARY" == /* && "$PHOTOS_DIR" == /* ]] || die "PHOTOS_LIBRARY and PHOTOS_DIR must be absolute paths"
  [[ "$PHOTOS_ADMIN_EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || die "PHOTOS_ADMIN_EMAIL must be an e-mail address"
  [[ -z "$PHOTOS_ADMIN_PASSWORD" || ${#PHOTOS_ADMIN_PASSWORD} -ge 10 ]] || die "PHOTOS_ADMIN_PASSWORD must be at least 10 characters"

  local bind url
  if [[ -n "$PHOTOS_DOMAIN" ]]; then
    bind=127.0.0.1; url="https://$PHOTOS_DOMAIN"
    [[ "$PHOTOS_BIND" == "127.0.0.1" ]] || log "PHOTOS_DOMAIN is set: Immich is published through Caddy only (PHOTOS_BIND ignored)"
  else
    bind="$(publish_ip "$PHOTOS_BIND")"; url="http://$bind:$PHOTOS_PORT"
  fi
  PHOTOS_API="${PHOTOS_API:-http://$bind:$PHOTOS_PORT/api}"

  if ! have docker; then
    log "docker not found; running docker module first"
    # shellcheck disable=SC1091
    . "$FORGE_DIR/modules/docker.sh"
    module_docker
  fi
  have jq || pkg_install jq
  have curl || pkg_install curl

  local mem_mb
  mem_mb="$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)"
  if is_true "$PHOTOS_ML" && [[ "$mem_mb" -gt 0 && "$mem_mb" -lt 4000 ]]; then
    warn "only ${mem_mb} MB of RAM: Immich's face recognition and smart search want about 4 GB. Consider PHOTOS_ML=no."
  fi

  # ---- folders; the database password is generated once and never changed (the database keeps it)
  run install -d -m 0755 "$PHOTOS_DIR" "$PHOTOS_LIBRARY"
  run install -d -m 0700 "$PHOTOS_DIR/postgres"
  local dbpw=""
  [[ -r "$PHOTOS_DIR/.env" ]] && dbpw="$(sed -n 's/^DB_PASSWORD=//p' "$PHOTOS_DIR/.env")"
  [[ -n "$dbpw" ]] || dbpw="$(gen_secret 20)"   # hex: Immich wants A-Za-z0-9 only
  write_file "$PHOTOS_DIR/.env" 0600 <<EOF
# managed by serverforge (module: photos)
UPLOAD_LOCATION=$PHOTOS_LIBRARY
DB_DATA_LOCATION=$PHOTOS_DIR/postgres
TZ=${TIMEZONE:-UTC}
IMMICH_VERSION=$PHOTOS_VERSION
DB_PASSWORD=$dbpw
DB_USERNAME=postgres
DB_DATABASE_NAME=immich
EOF

  # hardware video transcoding with the GPU the gpu module recorded (Intel QuickSync / VA-API, NVIDIA NVENC);
  # with NVIDIA, machine learning runs on the card too (Immich's CUDA image)
  local gj="${GPU_ETC:-/etc/serverforge/gpu}/gpu.json" hw_accel="" hw_dev="" hwdev="" nv=0
  if [[ "${PHOTOS_HW_ACCEL:-auto}" != no && -r "$gj" ]] && have jq; then
    hw_accel="$(jq -r '.method // empty' "$gj")"; hw_dev="$(jq -r '.device // empty' "$gj")"
    if [[ "$(jq -r '.vendor // empty' "$gj")" == nvidia ]]; then
      nv=1
      hwdev="    deploy:
      resources:
        reservations:
          devices:
            - driver: nvidia
              count: all
              capabilities: [gpu, compute, utility, video]"
    elif [[ -n "$hw_accel" && -n "$hw_dev" ]]; then
      hwdev="    devices: [\"$hw_dev:$hw_dev\"]"
    fi
  fi
  local ml="" mlvol="" mlgpu=""
  if is_true "$PHOTOS_ML"; then
    [[ $nv -eq 1 ]] && mlgpu="    deploy:
      resources:
        reservations:
          devices:
            - driver: nvidia
              count: all
              capabilities: [gpu]
"
    ml="
  immich-machine-learning:
    container_name: immich_machine_learning
    image: ghcr.io/immich-app/immich-machine-learning:$PHOTOS_VERSION$([[ $nv -eq 1 ]] && echo -cuda || true)
${mlgpu}    volumes:
      - model-cache:/cache
    env_file: [.env]
    restart: always
    healthcheck:
      disable: false
"
    mlvol="
volumes:
  model-cache:"
  fi
  # follows Immich's own release compose file (images pinned the way upstream pins them)
  write_file "$PHOTOS_DIR/compose.yaml" 0644 <<YAML
# managed by serverforge (module: photos), based on Immich's release docker-compose.yml
name: immich
services:
  immich-server:
    container_name: immich_server
    image: ghcr.io/immich-app/immich-server:$PHOTOS_VERSION
    volumes:
      - $PHOTOS_LIBRARY:/data
      - /etc/localtime:/etc/localtime:ro
    env_file: [.env]
    ports: ["$bind:$PHOTOS_PORT:2283"]
$hwdev
    depends_on: [redis, database]
    restart: always
    healthcheck:
      disable: false
$ml
  redis:
    container_name: immich_redis
    image: docker.io/valkey/valkey:9@sha256:c123e3715db63d06d4ad6964884037aa0d5d4d703939b9929954112889708e1d
    healthcheck:
      test: redis-cli ping | grep -q PONG || exit 1
    restart: always

  database:
    container_name: immich_postgres
    image: ghcr.io/immich-app/postgres:14-vectorchord0.4.3-pgvectors0.2.0@sha256:bcf63357191b76a916ae5eb93464d65c07511da41e3bf7a8416db519b40b1c23
    environment:
      POSTGRES_PASSWORD: \${DB_PASSWORD}
      POSTGRES_USER: \${DB_USERNAME}
      POSTGRES_DB: \${DB_DATABASE_NAME}
      POSTGRES_INITDB_ARGS: '--data-checksums'
    volumes:
      - $PHOTOS_DIR/postgres:/var/lib/postgresql/data
    shm_size: 128mb
    restart: always
    healthcheck:
      disable: false
$mlvol
YAML

  if [[ "$DRY_RUN" == "1" ]]; then
    log "[dry-run] would start Immich on $url, create the admin ($PHOTOS_ADMIN_EMAIL) and users (${PHOTOS_USERS:-none})"
    [[ -n "$PHOTOS_DOMAIN" ]] && log "[dry-run] would publish https://$PHOTOS_DOMAIN through Caddy"
    return 0
  fi

  "$PHOTOS_DOCKER" compose -f "$PHOTOS_DIR/compose.yaml" config -q || { warn "generated compose file is invalid: $PHOTOS_DIR/compose.yaml"; return 1; }
  "$PHOTOS_DOCKER" compose -f "$PHOTOS_DIR/compose.yaml" up -d --remove-orphans
  log "waiting for Immich to start"
  wait_http "$PHOTOS_API/server/ping" "$PHOTOS_WAIT" "$PHOTOS_SLEEP" || { warn "Immich did not come up; see: docker logs immich_server"; return 1; }

  install -d -m 0700 "$PHOTOS_ETC"
  local fails=0 cfgjson email pw
  cfgjson="$(_ph_api GET /server/config)" || return 1
  email="$(_ph_saved PHOTOS_ADMIN_EMAIL)"; pw="$(_ph_saved PHOTOS_ADMIN_PASSWORD)"
  if [[ "$(jq -r '.isInitialized' <<<"$cfgjson")" != "true" ]]; then
    email="$PHOTOS_ADMIN_EMAIL"; pw="${PHOTOS_ADMIN_PASSWORD:-$(gen_secret 12)}"
    _ph_api POST /auth/admin-sign-up "$(E="$email" P="$pw" jq -nc '{email: $ENV.E, password: $ENV.P, name: "Admin"}')" >/dev/null \
      || { warn "could not create the Immich admin"; return 1; }
    _ph_save PHOTOS_ADMIN_EMAIL "$email"; _ph_save PHOTOS_ADMIN_PASSWORD "$pw"
    ok "Immich admin '$email' created (password in $PHOTOS_ETC/credentials.env)"
  elif [[ -z "$email" || -z "$pw" ]]; then
    warn "Immich already has an admin that serverforge did not create: put PHOTOS_ADMIN_EMAIL and PHOTOS_ADMIN_PASSWORD (that admin) in $PHOTOS_ETC/credentials.env to let it manage settings and accounts"
    email=""
  fi

  if [[ -n "$email" ]] && _ph_login "$email" "$pw"; then
    # settings: the public address (share links, QR codes) and whether machine learning runs
    local cur want
    if cur="$(_ph_api GET /system-config)"; then
      want="$(D="${PHOTOS_DOMAIN:+https://$PHOTOS_DOMAIN}" A="$hw_accel" jq -c --argjson ml "$(is_true "$PHOTOS_ML" && echo true || echo false)" \
        '(if $ENV.D != "" then .server.externalDomain = $ENV.D else . end) | .machineLearning.enabled = $ml
         | (if $ENV.A != "" then .ffmpeg.accel = $ENV.A | .ffmpeg.accelDecode = true else . end)' <<<"$cur")"
      if [[ "$(jq -cS . <<<"$cur")" != "$(jq -cS . <<<"$want")" ]]; then
        _ph_api PUT /system-config "$want" >/dev/null && log "Immich: settings updated (address ${PHOTOS_DOMAIN:-none}, machine learning ${PHOTOS_ML}, video transcoding ${hw_accel:-on the CPU})" || fails=$((fails + 1))
      fi
    else
      fails=$((fails + 1))
    fi
    # family accounts: e-mail addresses; each must change the generated password at first login
    local users u upw
    users="$(_ph_api GET /admin/users)" || { users="[]"; fails=$((fails + 1)); }
    for u in $PHOTOS_USERS; do
      [[ "$u" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || { warn "skipping '$u': PHOTOS_USERS are e-mail addresses"; continue; }
      jq -e --arg e "$u" 'any(.[]; .email == $e)' <<<"$users" >/dev/null && continue
      upw="$(gen_secret 9)"
      if _ph_api POST /admin/users "$(E="$u" P="$upw" jq -nc '{email: $ENV.E, name: ($ENV.E | split("@")[0]), password: $ENV.P, shouldChangePassword: true}')" >/dev/null; then
        _ph_save "PHOTOS_PASS_${u//[^A-Za-z0-9_]/_}" "$upw"
        ok "Immich: account $u created (first password in $PHOTOS_ETC/credentials.env)"
      else
        fails=$((fails + 1))
      fi
    done
    _ph_logout
  elif [[ -n "$email" ]]; then
    warn "could not sign in to Immich as $email (password changed? update $PHOTOS_ETC/credentials.env)"
    fails=$((fails + 1))
  fi

  if [[ -n "$PHOTOS_DOMAIN" ]]; then
    caddy_site photos <<CADDY || fails=$((fails + 1))
# managed by serverforge (photos)
$PHOTOS_DOMAIN {
	reverse_proxy 127.0.0.1:$PHOTOS_PORT
}
CADDY
  else
    caddy_site_remove photos
  fi

  # backups: originals, uploads and Immich's own daily database dumps; not the live database or
  # thumbnails/transcodes (Immich rebuilds those)
  backup_paths photos "$PHOTOS_LIBRARY" "$PHOTOS_DIR/compose.yaml" "$PHOTOS_DIR/.env" "$PHOTOS_ETC"
  backup_excludes photos "$PHOTOS_DIR/postgres" "$PHOTOS_LIBRARY/thumbs" "$PHOTOS_LIBRARY/encoded-video"

  [[ $fails -eq 0 ]] || { warn "photos: $fails step(s) need attention (details above)"; return 1; }
  ok "Immich ready at $url"
  return 0
}
