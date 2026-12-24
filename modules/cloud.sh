#!/usr/bin/env bash
# cloud: your own Google Drive / Microsoft 365: Nextcloud (files, sync, calendar, contacts, tasks, notes) + Collabora office.
# shellcheck shell=bash
#
# What you get, set up and wired together with no clicking:
#   - Nextcloud (files + desktop/mobile sync, sharing, calendar, contacts, tasks, notes, deck, forms)
#   - Collabora Online inside it: open and co-edit .docx/.xlsx/.pptx/.odt in the browser
#   - PostgreSQL + Valkey (Redis) + the background-jobs container, all on a private network
#   - admin and family accounts with generated passwords (root-only file)
#   - HTTPS through Caddy (CLOUD_DOMAIN), or LAN-only, or localhost + SSH tunnel
#   - consistent database dumps and the data folder registered with the backup module
#
# Secrets live in /etc/serverforge/cloud (0700): the containers read them as Docker secrets
# (*_FILE variables), so they are not in compose.yaml, `docker inspect` or any command line.

CLOUD_DOCKER="${CLOUD_DOCKER:-docker}"
CLOUD_SLEEP="${CLOUD_SLEEP:-5}"
CLOUD_WAIT="${CLOUD_WAIT:-120}"

_cloud_occ() { "$CLOUD_DOCKER" exec -u www-data nextcloud php occ "$@"; }
# _cloud_occ_pw PASSWORD occ-args... : for occ commands that read a password: it travels as the
# OC_PASS environment variable (docker exec -e OC_PASS takes it from our environment), never on argv
_cloud_occ_pw() { local pw="$1"; shift; OC_PASS="$pw" "$CLOUD_DOCKER" exec -e OC_PASS -u www-data nextcloud php occ "$@"; }

# _cloud_save KEY VALUE : remember a generated login in the root-only credentials file
_cloud_save() {
  local f="$CLOUD_ETC/credentials.env" tmp
  tmp="$(mktemp)"
  { grep -v "^$1=" "$f" 2>/dev/null || true; printf '%s=%q\n' "$1" "$2"; } >"$tmp"
  install -m 0600 "$tmp" "$f"; rm -f "$tmp"
}
_cloud_saved() { ( [[ -r "$CLOUD_ETC/credentials.env" ]] && . "$CLOUD_ETC/credentials.env"; printf '%s' "${!1:-}" ); }

# _cloud_secret NAME [VALUE] : a Docker secret file; generated once (alphanumeric), kept forever.
# 0644 so the database container's own user can read it inside the container; the 0700 directory
# keeps every other user on this machine out.
_cloud_secret() {
  local f="$CLOUD_ETC/secrets/$1"
  if [[ -n "${2:-}" ]]; then printf '%s' "$2" >"$f.tmp"
  elif [[ ! -s "$f" ]]; then gen_secret 24 >"$f.tmp"
  fi
  if [[ -f "$f.tmp" ]]; then chmod 644 "$f.tmp"; mv "$f.tmp" "$f"; fi
  chmod 644 "$f"
}

_cloud_wait_installed() {
  local i st
  for ((i = 0; i < CLOUD_WAIT; i++)); do
    st="$(_cloud_occ status --output=json 2>/dev/null)" || st=""
    if [[ "$(jq -r 'if .installed == true and .maintenance == false then "ok" else "" end' <<<"$st" 2>/dev/null)" == "ok" ]]; then
      return 0
    fi
    sleep "$CLOUD_SLEEP"
  done
  return 1
}

# trusted_domains: add what is missing, keep what you added yourself
_cloud_trusted_domains() {
  local cur d n
  cur="$(_cloud_occ config:system:get trusted_domains 2>/dev/null)" || cur=""
  n="$(grep -c . <<<"$cur" || true)"
  for d in "$@"; do
    [[ -n "$d" ]] || continue
    grep -qxF -- "$d" <<<"$cur" && continue
    _cloud_occ config:system:set trusted_domains "$n" --value="$d" >/dev/null
    log "Nextcloud: trusted domain $d"
    n=$((n + 1))
  done
}

_cloud_apps() {
  local list app
  list="$(_cloud_occ app:list --output=json 2>/dev/null)" || list='{}'
  for app in "$@"; do
    [[ "$app" =~ ^[a-z0-9_]+$ ]] || { warn "skipping invalid app name '$app'"; continue; }
    if jq -e --arg a "$app" '.enabled | has($a)' <<<"$list" >/dev/null 2>&1; then continue; fi
    if jq -e --arg a "$app" '.disabled | has($a)' <<<"$list" >/dev/null 2>&1; then
      _cloud_occ app:enable "$app" >/dev/null && log "Nextcloud: app $app enabled" || warn "Nextcloud: could not enable $app"
    elif _cloud_occ app:install "$app" >/dev/null 2>&1 || _cloud_occ app:install "$app" >/dev/null 2>&1; then
      log "Nextcloud: app $app installed"
    else
      warn "Nextcloud: app '$app' could not be installed (not in the app store for this Nextcloud version?)"
      CLOUD_FAILS=$((CLOUD_FAILS + 1))
    fi
  done
}

# Collabora: Nextcloud reaches it as http://collabora:9980 and it calls back http://nextcloud,
# both on the private network. Browsers use the public address it announces (server_name).
_cloud_office() {
  local want="$1" i pub=""
  _cloud_apps richdocuments
  for ((i = 0; i < CLOUD_WAIT; i++)); do
    if _cloud_occ richdocuments:activate-config --wopi-url=http://collabora:9980 --callback-url=http://nextcloud >/dev/null 2>&1; then
      pub="$(_cloud_occ config:app:get richdocuments public_wopi_url 2>/dev/null)" || pub=""
      break
    fi
    sleep "$CLOUD_SLEEP"
  done
  if [[ -z "$pub" ]]; then
    warn "Collabora did not answer Nextcloud; documents cannot be edited yet (see: docker logs collabora)"
    return 1
  fi
  [[ "${pub%/}" == "$want" ]] || warn "Collabora announces $pub, expected $want: check server_name in $CLOUD_DIR/compose.yaml"
  ok "office: documents open in Collabora at $want"
}

_cloud_users() {
  local u pw
  for u in "$@"; do
    [[ "$u" =~ ^[A-Za-z0-9._@-]{1,64}$ ]] || { warn "skipping invalid user name '$u'"; continue; }
    if _cloud_occ user:info "$u" >/dev/null 2>&1; then continue; fi
    pw="$(gen_secret 9)"
    if _cloud_occ_pw "$pw" user:add --password-from-env --display-name="$u" "$u" >/dev/null; then
      _cloud_save "CLOUD_PASS_${u//[^A-Za-z0-9_]/_}" "$pw"
      ok "Nextcloud: account '$u' created (first password in $CLOUD_ETC/credentials.env)"
    else
      warn "Nextcloud: could not create '$u'"; CLOUD_FAILS=$((CLOUD_FAILS + 1))
    fi
  done
}

module_cloud() {
  cfg CLOUD_DIR "${MEDIA_CONFIG_ROOT:-/srv/appdata}/cloud"
  cfg CLOUD_DATA "/srv/cloud"
  cfg CLOUD_DOMAIN ""
  cfg CLOUD_BIND "127.0.0.1"
  cfg CLOUD_PORT "8081"
  cfg CLOUD_OFFICE "collabora"
  cfg CLOUD_OFFICE_PORT "9980"
  cfg CLOUD_ADMIN_USER "admin"
  cfg CLOUD_ADMIN_PASSWORD ""
  cfg CLOUD_USERS ""
  cfg CLOUD_APPS "calendar contacts tasks notes deck forms"
  cfg CLOUD_VERSION "stable"
  cfg CLOUD_OFFICE_IMAGE "collabora/code:latest"
  cfg CLOUD_UPLOAD_LIMIT "16G"
  cfg CLOUD_PHONE_REGION ""
  cfg CLOUD_TRUSTED_DOMAINS ""
  cfg CLOUD_DICTIONARIES "de_DE en_GB en_US es_ES fr_FR it nl pt_BR pt_PT ru"
  CLOUD_ETC="${CLOUD_ETC:-/etc/serverforge/cloud}"
  CLOUD_FAILS=0

  local p
  for p in "$CLOUD_PORT" "$CLOUD_OFFICE_PORT"; do
    [[ "$p" =~ ^[0-9]+$ && "$p" -ge 1 && "$p" -le 65535 ]] || die "CLOUD_PORT/CLOUD_OFFICE_PORT must be port numbers"
  done
  [[ -z "$CLOUD_DOMAIN" ]] || valid_hostname "$CLOUD_DOMAIN" || die "CLOUD_DOMAIN '$CLOUD_DOMAIN' is not a valid domain name"
  [[ "$CLOUD_ADMIN_USER" =~ ^[A-Za-z0-9._@-]{1,64}$ ]] || die "invalid CLOUD_ADMIN_USER"
  [[ "$CLOUD_VERSION" =~ ^[a-z0-9.]+$ ]] || die "CLOUD_VERSION must be 'stable' or a version like 34"
  [[ "$CLOUD_OFFICE" == "collabora" || "$CLOUD_OFFICE" == "none" ]] || die "CLOUD_OFFICE must be collabora or none"
  [[ "$CLOUD_DATA" == /* && "$CLOUD_DIR" == /* ]] || die "CLOUD_DATA and CLOUD_DIR must be absolute paths"
  [[ -z "$CLOUD_ADMIN_PASSWORD" || ${#CLOUD_ADMIN_PASSWORD} -ge 10 ]] || die "CLOUD_ADMIN_PASSWORD must be at least 10 characters"

  # where browsers reach it: HTTPS domain through Caddy, the LAN address, or localhost (SSH tunnel)
  local bind url office_url office_name termination=false hosts=()
  if [[ -n "$CLOUD_DOMAIN" ]]; then
    bind=127.0.0.1
    [[ "$CLOUD_BIND" == "127.0.0.1" ]] || log "CLOUD_DOMAIN is set: Nextcloud is published through Caddy only (CLOUD_BIND ignored)"
    url="https://$CLOUD_DOMAIN"; office_url="$url"; office_name="$CLOUD_DOMAIN"; termination=true
    hosts=("$CLOUD_DOMAIN")
  else
    bind="$(publish_ip "$CLOUD_BIND")"
    url="http://$bind:$CLOUD_PORT"; office_url="http://$bind:$CLOUD_OFFICE_PORT"; office_name="$bind:$CLOUD_OFFICE_PORT"
    hosts=("$bind")
    [[ "$bind" == "127.0.0.1" ]] && hosts+=(localhost)
  fi
  hosts+=(nextcloud)   # Collabora calls back on the private network
  local h
  for h in $CLOUD_TRUSTED_DOMAINS; do hosts+=("$h"); done
  # phone numbers without a country code are read as this country (default: from LOCALE, en_US -> US)
  local region="$CLOUD_PHONE_REGION"
  if [[ -z "$region" ]]; then region="${LOCALE:-en_US.UTF-8}"; region="${region:3:2}"; fi
  [[ "$region" =~ ^[A-Z]{2}$ ]] || region="US"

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
  if [[ "$CLOUD_OFFICE" == "collabora" && "$mem_mb" -gt 0 && "$mem_mb" -lt 3000 ]]; then
    warn "only ${mem_mb} MB of RAM: Nextcloud + Collabora want about 2 GB. Consider CLOUD_OFFICE=none."
  fi

  # ---- folders and secrets
  run install -d -m 0755 "$CLOUD_DIR"
  run install -d -m 0750 "$CLOUD_DIR/html" "$CLOUD_DIR/db" "$CLOUD_DIR/db-dump"
  # the data folder belongs to www-data (uid 33) inside the Nextcloud image; an existing folder
  # with files in it is never re-owned
  if [[ ! -d "$CLOUD_DATA" ]] || [[ -z "$(ls -A "$CLOUD_DATA" 2>/dev/null)" ]]; then
    run mkdir -p "$CLOUD_DATA"
    run chown "${CLOUD_DATA_OWNER:-33:33}" "$CLOUD_DATA"
    run chmod 0770 "$CLOUD_DATA"
  elif [[ "$(stat -c %u "$CLOUD_DATA")" != "$(c="${CLOUD_DATA_OWNER:-33:33}"; echo "${c%%:*}")" ]]; then
    warn "$CLOUD_DATA already holds files not owned by uid 33 (www-data in the container); Nextcloud will not be able to use it until you fix that"
  fi
  local admin_pw
  if [[ "$DRY_RUN" != "1" ]]; then
    install -d -m 0700 "$CLOUD_ETC" "$CLOUD_ETC/secrets"
    _cloud_secret db_password
    admin_pw="$(_cloud_saved CLOUD_ADMIN_PASSWORD)"
    [[ -n "$CLOUD_ADMIN_PASSWORD" ]] && admin_pw="$CLOUD_ADMIN_PASSWORD"
    [[ -n "$admin_pw" ]] || admin_pw="$(gen_secret 12)"
    _cloud_secret admin_password "$admin_pw"
  fi

  # ---- compose stack
  local office="" tz="${TIMEZONE:-UTC}"
  if [[ "$CLOUD_OFFICE" == "collabora" ]]; then office="
  collabora:
    image: $CLOUD_OFFICE_IMAGE
    container_name: collabora
    restart: unless-stopped
    ports: [\"$bind:$CLOUD_OFFICE_PORT:9980\"]
    environment:
      aliasgroup1: \"http://nextcloud:80\"
      server_name: \"$office_name\"
      extra_params: \"--o:ssl.enable=false --o:ssl.termination=$termination\"
      DONT_GEN_SSL_CERT: \"1\"
      dictionaries: \"$CLOUD_DICTIONARIES\"
      TZ: \"$tz\"
"; fi
  write_file "$CLOUD_DIR/compose.yaml" 0644 <<YAML
# managed by serverforge (module: cloud). Edit config.env and re-run instead of editing this file.
name: cloud
services:
  db:
    image: postgres:17-alpine
    container_name: cloud-db
    restart: unless-stopped
    environment:
      POSTGRES_DB: nextcloud
      POSTGRES_USER: nextcloud
      POSTGRES_PASSWORD_FILE: /run/secrets/db_password
    secrets: [db_password]
    volumes:
      - $CLOUD_DIR/db:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U nextcloud -d nextcloud"]
      interval: 10s
      timeout: 5s
      retries: 30

  redis:
    image: valkey/valkey:8-alpine
    container_name: cloud-redis
    restart: unless-stopped

  nextcloud:
    image: nextcloud:$CLOUD_VERSION-apache
    container_name: nextcloud
    hostname: nextcloud
    restart: unless-stopped
    depends_on:
      db: {condition: service_healthy}
      redis: {condition: service_started}
    ports: ["$bind:$CLOUD_PORT:80"]
    environment:
      POSTGRES_HOST: db
      POSTGRES_DB: nextcloud
      POSTGRES_USER: nextcloud
      POSTGRES_PASSWORD_FILE: /run/secrets/db_password
      NEXTCLOUD_ADMIN_USER: "$CLOUD_ADMIN_USER"
      NEXTCLOUD_ADMIN_PASSWORD_FILE: /run/secrets/admin_password
      NEXTCLOUD_TRUSTED_DOMAINS: "${hosts[*]}"
      NEXTCLOUD_DATA_DIR: /var/www/data
      REDIS_HOST: redis
      PHP_MEMORY_LIMIT: 1G
      PHP_UPLOAD_LIMIT: "$CLOUD_UPLOAD_LIMIT"
      APACHE_BODY_LIMIT: "0"
      APACHE_DISABLE_REWRITE_IP: "1"
      TZ: "$tz"
    secrets: [db_password, admin_password]
    volumes:
      - $CLOUD_DIR/html:/var/www/html
      - $CLOUD_DATA:/var/www/data

  cron:
    image: nextcloud:$CLOUD_VERSION-apache
    container_name: cloud-cron
    restart: unless-stopped
    entrypoint: /cron.sh
    depends_on: [nextcloud]
    environment:
      TZ: "$tz"
    volumes:
      - $CLOUD_DIR/html:/var/www/html
      - $CLOUD_DATA:/var/www/data
$office
secrets:
  db_password:
    file: $CLOUD_ETC/secrets/db_password
  admin_password:
    file: $CLOUD_ETC/secrets/admin_password
YAML

  if [[ "$DRY_RUN" == "1" ]]; then
    log "[dry-run] would start Nextcloud${office:+ + Collabora} on $url, install apps ($CLOUD_APPS), create users (${CLOUD_USERS:-none})"
    [[ -n "$CLOUD_DOMAIN" ]] && log "[dry-run] would publish https://$CLOUD_DOMAIN through Caddy"
    return 0
  fi

  "$CLOUD_DOCKER" compose -f "$CLOUD_DIR/compose.yaml" config -q || { warn "generated compose file is invalid: $CLOUD_DIR/compose.yaml"; return 1; }
  "$CLOUD_DOCKER" compose -f "$CLOUD_DIR/compose.yaml" up -d --remove-orphans

  log "waiting for Nextcloud to finish installing (the first start takes a few minutes)"
  _cloud_wait_installed || { warn "Nextcloud did not come up; see: docker logs nextcloud"; return 1; }
  _cloud_save CLOUD_ADMIN_USER "$CLOUD_ADMIN_USER"
  local saved_pw
  saved_pw="$(_cloud_saved CLOUD_ADMIN_PASSWORD)"
  if [[ -n "$saved_pw" && "$saved_pw" != "$admin_pw" ]]; then
    _cloud_occ_pw "$admin_pw" user:resetpassword --password-from-env "$CLOUD_ADMIN_USER" >/dev/null && log "Nextcloud: admin password changed"
  fi
  _cloud_save CLOUD_ADMIN_PASSWORD "$admin_pw"

  # ---- settings (each one idempotent)
  _cloud_trusted_domains "${hosts[@]}"
  _cloud_occ config:system:set overwrite.cli.url --value="$url" >/dev/null
  if [[ -n "$CLOUD_DOMAIN" ]]; then
    _cloud_occ config:system:set overwriteprotocol --value=https >/dev/null
    _cloud_occ config:system:set overwritehost --value="$CLOUD_DOMAIN" >/dev/null
    local subnet
    subnet="$("$CLOUD_DOCKER" network inspect cloud_default --format '{{(index .IPAM.Config 0).Subnet}}' 2>/dev/null)" || subnet=""
    [[ -n "$subnet" ]] && _cloud_occ config:system:set trusted_proxies 0 --value="$subnet" >/dev/null
  else
    _cloud_occ config:system:delete overwriteprotocol >/dev/null 2>&1 || true
    _cloud_occ config:system:delete overwritehost >/dev/null 2>&1 || true
  fi
  _cloud_occ background:cron >/dev/null
  _cloud_occ config:system:set default_phone_region --value="$region" >/dev/null
  _cloud_occ config:system:set maintenance_window_start --type=integer --value=1 >/dev/null
  if [[ ! -e "$CLOUD_ETC/.tuned" ]]; then
    _cloud_occ db:add-missing-indices >/dev/null 2>&1 || true
    _cloud_occ maintenance:repair --include-expensive >/dev/null 2>&1 || true
    touch "$CLOUD_ETC/.tuned"
  fi

  # shellcheck disable=SC2086
  _cloud_apps $CLOUD_APPS
  if [[ "$CLOUD_OFFICE" == "collabora" ]]; then _cloud_office "$office_url" || CLOUD_FAILS=$((CLOUD_FAILS + 1)); fi
  # shellcheck disable=SC2086
  _cloud_users $CLOUD_USERS

  # ---- HTTPS through Caddy: Collabora shares Nextcloud's domain (no second certificate needed)
  if [[ -n "$CLOUD_DOMAIN" ]]; then
    caddy_site cloud <<CADDY || CLOUD_FAILS=$((CLOUD_FAILS + 1))
# managed by serverforge (cloud)
$CLOUD_DOMAIN {
	header Strict-Transport-Security "max-age=15552000"
	redir /.well-known/carddav /remote.php/dav/ 301
	redir /.well-known/caldav /remote.php/dav/ 301
	@office path /browser/* /hosting/discovery /hosting/capabilities /cool/*
	handle @office {
		reverse_proxy 127.0.0.1:$CLOUD_OFFICE_PORT
	}
	handle {
		reverse_proxy 127.0.0.1:$CLOUD_PORT
	}
}
CADDY
  else
    caddy_site_remove cloud
  fi

  # ---- backups: a consistent database dump before each run; files and config; not the live database
  backup_hook cloud <<HOOK
#!/usr/bin/env bash
# managed by serverforge (cloud): dump the Nextcloud database before restic runs
set -euo pipefail
umask 077
$CLOUD_DOCKER exec cloud-db pg_dump -U nextcloud -d nextcloud --format=custom >"$CLOUD_DIR/db-dump/nextcloud.dump.tmp"
mv "$CLOUD_DIR/db-dump/nextcloud.dump.tmp" "$CLOUD_DIR/db-dump/nextcloud.dump"
HOOK
  backup_paths cloud "$CLOUD_DATA" "$CLOUD_DIR/html/config" "$CLOUD_DIR/db-dump" "$CLOUD_DIR/compose.yaml" "$CLOUD_ETC"
  backup_excludes cloud "$CLOUD_DIR/db" "$CLOUD_DATA/*/cache" "$CLOUD_DATA/appdata_*/preview"

  [[ $CLOUD_FAILS -eq 0 ]] || { warn "cloud: $CLOUD_FAILS step(s) need attention (details above)"; return 1; }
  ok "Nextcloud ready at $url (admin '$CLOUD_ADMIN_USER'; password in $CLOUD_ETC/credentials.env)"
  return 0
}
