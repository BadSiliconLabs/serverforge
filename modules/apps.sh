#!/usr/bin/env bash
# apps: more self-hosted apps: Vaultwarden (passwords), Syncthing (file sync), Paperless-ngx (documents), Forgejo (git), Uptime Kuma (uptime).
# shellcheck shell=bash
#
#   APPS="vaultwarden syncthing paperless"     the ones you want
#   - vaultwarden: Bitwarden-compatible password manager. Sign-ups are off; invite people from its admin
#     page (/admin, token in /etc/serverforge/apps/vaultwarden-admin-token). Browsers only allow its
#     web vault over HTTPS: use it through LOCAL_HTTPS (dns module) or a domain;
#   - syncthing: keeps folders in sync between your devices; its web UI on localhost (or the LAN with
#     APPS_BIND=lan), the sync ports on this server's LAN address only;
#   - forgejo: git hosting (Forgejo 9, SQLite); no installer page, sign-ups closed, an admin made with a
#     password Forgejo generates (/etc/serverforge/apps/forgejo-admin-password); git over SSH on the LAN
#     address, port FORGEJO_SSH_PORT (2223: the server's own SSH keeps its port);
#   - paperless: scans and documents with full-text search; the admin is created on first start
#     (/etc/serverforge/apps/paperless.env), files dropped in APPS_DATA/paperless/consume are imported;
#   - uptime: Uptime Kuma, is everything up (and since when), with alerts; host networking on port 3002, so
#     its monitors reach every app at http://127.0.0.1:<port> (the manual steps list them). The first visitor
#     creates its admin: it stays on localhost (behind the single sign-on at home) until you have.
# Each app has a local name with the dns module (vaultwarden.home.arpa ...). Secrets are generated
# once and kept root-only. APPS_DOCKER (tests) overrides the docker command.

module_apps() {
  cfg MEDIA_CONFIG_ROOT "/srv/appdata"
  cfg APPS ""
  cfg APPS_DATA "$MEDIA_CONFIG_ROOT/apps"
  cfg APPS_BIND "127.0.0.1"
  cfg SYNCTHING_ROOT "/srv/sync"
  cfg FORGEJO_SSH_PORT "2223"
  [[ "$FORGEJO_SSH_PORT" =~ ^[0-9]+$ && "$FORGEJO_SSH_PORT" != "${SSH_PORT:-22}" ]] || die "FORGEJO_SSH_PORT must be a port number other than SSH_PORT"
  local docker="${APPS_DOCKER:-docker}" etc="${APPS_ETC:-/etc/serverforge/apps}" a
  [[ -n "$APPS" ]] || { log "APPS is empty: nothing to set up"; return 0; }
  for a in $APPS; do
    case "$a" in vaultwarden|syncthing|paperless|forgejo|uptime) ;; *) die "APPS: unknown app '$a' (vaultwarden, syncthing, paperless, forgejo, uptime)" ;; esac
  done
  _on() { [[ " $APPS " == *" $1 "* ]]; }

  local ip lan uid gid
  ip="$(publish_ip "$APPS_BIND")"
  uid="$(id -u "${ADMIN_USER:-admin}" 2>/dev/null || echo 1000)"; gid="$(id -g "${ADMIN_USER:-admin}" 2>/dev/null || echo 1000)"
  # _p HOSTPORT CPORT : published on localhost, plus the LAN address when APPS_BIND asks for it
  _p() { local s="\"127.0.0.1:$1:$2\""; [[ "$ip" != 127.0.0.1 ]] && s+=", \"$ip:$1:$2\""; printf '%s' "$s"; }

  if ! have docker && [[ -z "${APPS_DOCKER:-}" ]]; then
    # shellcheck disable=SC1091
    . "$FORGE_DIR/modules/docker.sh"; module_docker
  fi
  run install -d -m 0755 "$APPS_DATA"
  run install -d -m 0700 "$etc"

  # secrets, made once (root-only)
  _secret() { local f="$etc/$1"; [[ "$DRY_RUN" == 1 ]] && { echo "<generated>"; return; }; [[ -s "$f" ]] || ( umask 077; gen_secret "${2:-24}" >"$f" ); cat "$f"; }

  local compose="# managed by serverforge (apps). Edit APPS in config and re-run to change.
name: apps
services:
"
  if _on vaultwarden; then
    local vtok vdomain=""
    vtok="$(_secret vaultwarden-admin-token 32)"
    [[ -n "${DNS_DOMAIN:-}" && "${LOCAL_HTTPS:-no}" == yes ]] && vdomain="https://vaultwarden.$DNS_DOMAIN"
    run install -d -m 0700 "$APPS_DATA/vaultwarden"
    # the admin token goes in a root-only env file, not in the compose file
    [[ "$DRY_RUN" == 1 ]] || ( umask 077; printf 'ADMIN_TOKEN=%s\n' "$vtok" >"$APPS_DATA/vaultwarden/.env" )
    compose+="  vaultwarden:
    image: vaultwarden/server:latest
    restart: unless-stopped
    ports: [$(_p 8222 80)]
    env_file: [\"$APPS_DATA/vaultwarden/.env\"]
    environment:
      SIGNUPS_ALLOWED: \"false\"
      INVITATIONS_ALLOWED: \"true\"
      SHOW_PASSWORD_HINT: \"false\"${vdomain:+
      DOMAIN: \"$vdomain\"}
    volumes:
      - $APPS_DATA/vaultwarden:/data
"
  fi
  if _on syncthing; then
    lan="$(publish_ip lan 2>/dev/null)" || lan=""
    run install -d -m 0755 "$APPS_DATA/syncthing" "$SYNCTHING_ROOT"
    [[ -d "$SYNCTHING_ROOT" && "$DRY_RUN" != 1 ]] && chown "$uid:$gid" "$APPS_DATA/syncthing" "$SYNCTHING_ROOT" 2>/dev/null || true
    compose+="  syncthing:
    image: syncthing/syncthing:latest
    restart: unless-stopped
    hostname: $(hostname -s 2>/dev/null || echo server)
    environment:
      PUID: \"$uid\"
      PGID: \"$gid\"
    ports: [$(_p 8384 8384)${lan:+, \"$lan:22000:22000/tcp\", \"$lan:22000:22000/udp\", \"$lan:21027:21027/udp\"}]
    volumes:
      - $APPS_DATA/syncthing:/var/syncthing
      - $SYNCTHING_ROOT:/sync
"
  fi
  if _on paperless; then
    local pkey ppw purl=""
    pkey="$(_secret paperless-secret-key 32)"; ppw="$(_secret paperless-admin-password 12)"
    [[ -n "${DNS_DOMAIN:-}" && "${LOCAL_HTTPS:-no}" == yes ]] && purl="https://paperless.$DNS_DOMAIN"
    run install -d -m 0755 "$APPS_DATA/paperless" "$APPS_DATA/paperless/"{data,media,consume,export}
    [[ "$DRY_RUN" == 1 ]] || {
      chown "$uid:$gid" "$APPS_DATA/paperless/"{data,media,consume,export} 2>/dev/null || true
      ( umask 077; printf 'PAPERLESS_SECRET_KEY=%s\nPAPERLESS_ADMIN_USER=admin\nPAPERLESS_ADMIN_PASSWORD=%s\n' "$pkey" "$ppw" >"$etc/paperless.env" )
    }
    compose+="  paperless-redis:
    image: docker.io/library/redis:7
    restart: unless-stopped
  paperless:
    image: ghcr.io/paperless-ngx/paperless-ngx:latest
    restart: unless-stopped
    depends_on: [paperless-redis]
    ports: [$(_p 8010 8000)]
    env_file: [\"$etc/paperless.env\"]
    environment:
      PAPERLESS_REDIS: redis://paperless-redis:6379
      USERMAP_UID: \"$uid\"
      USERMAP_GID: \"$gid\"
      PAPERLESS_TIME_ZONE: \"${TIMEZONE:-UTC}\"
      PAPERLESS_OCR_LANGUAGE: \"${PAPERLESS_OCR_LANGUAGE:-eng}\"${purl:+
      PAPERLESS_URL: \"$purl\"}
    volumes:
      - $APPS_DATA/paperless/data:/usr/src/paperless/data
      - $APPS_DATA/paperless/media:/usr/src/paperless/media
      - $APPS_DATA/paperless/consume:/usr/src/paperless/consume
      - $APPS_DATA/paperless/export:/usr/src/paperless/export
"
  fi
  if _on forgejo; then
    local furl="" flan fhost
    flan="$(publish_ip lan 2>/dev/null)" || flan=""
    [[ -n "${DNS_DOMAIN:-}" && "${LOCAL_HTTPS:-no}" == yes ]] && furl="https://forgejo.$DNS_DOMAIN/"
    # the host in the clone URLs Forgejo shows: its local name, else the LAN address
    fhost="${furl:+forgejo.$DNS_DOMAIN}"; fhost="${fhost:-$flan}"
    run install -d -m 0755 "$APPS_DATA/forgejo"
    [[ "$DRY_RUN" == 1 ]] || chown "$uid:$gid" "$APPS_DATA/forgejo" 2>/dev/null || true
    compose+="  forgejo:
    image: codeberg.org/forgejo/forgejo:9
    restart: unless-stopped
    environment:
      USER_UID: \"$uid\"
      USER_GID: \"$gid\"
      FORGEJO__database__DB_TYPE: sqlite3
      FORGEJO__security__INSTALL_LOCK: \"true\"
      FORGEJO__service__DISABLE_REGISTRATION: \"true\"
      FORGEJO__server__SSH_PORT: \"$FORGEJO_SSH_PORT\"${fhost:+
      FORGEJO__server__SSH_DOMAIN: \"$fhost\"}${furl:+
      FORGEJO__server__ROOT_URL: \"$furl\"}
    ports: [$(_p 3001 3000)${flan:+, \"$flan:$FORGEJO_SSH_PORT:22\"}]
    volumes:
      - $APPS_DATA/forgejo:/data
"
  fi
  if _on uptime; then
    run install -d -m 0700 "$APPS_DATA/uptime"
    # host networking: its monitors reach the apps on 127.0.0.1 (Forgejo has 3001, so 3002)
    compose+="  uptime:
    image: louislam/uptime-kuma:2
    restart: unless-stopped
    network_mode: host
    environment:
      UPTIME_KUMA_PORT: \"3002\"
      UPTIME_KUMA_HOST: \"$([[ "$ip" != 127.0.0.1 ]] && echo 0.0.0.0 || echo 127.0.0.1)\"
    volumes:
      - $APPS_DATA/uptime:/app/data
"
  fi
  write_file "$APPS_DATA/compose.yaml" 0644 <<<"$compose"
  if [[ "$DRY_RUN" == 1 ]]; then log "[dry-run] would start: $APPS"; return 0; fi
  "$docker" compose -f "$APPS_DATA/compose.yaml" config -q || { warn "generated compose file is invalid: $APPS_DATA/compose.yaml"; return 1; }
  "$docker" compose -f "$APPS_DATA/compose.yaml" up -d --remove-orphans
  # Forgejo's admin: once, with a password Forgejo generates (nothing secret on a command line)
  if _on forgejo && [[ ! -s "$etc/forgejo-admin-password" ]]; then
    local fo _i
    for _i in $(seq 1 "${APPS_WAIT:-60}"); do
      "$docker" compose -f "$APPS_DATA/compose.yaml" exec -T -u git forgejo forgejo admin user list >/dev/null 2>&1 && break
      sleep "${APPS_SLEEP:-2}"
    done
    fo="$("$docker" compose -f "$APPS_DATA/compose.yaml" exec -T -u git forgejo forgejo admin user create --admin --username forge-admin \
          --email "forge-admin@${DNS_DOMAIN:-localhost}" --random-password --must-change-password=false 2>&1)" \
      || { warn "forgejo: could not create the admin: $(tail -n 2 <<<"$fo" | tr '\n' ' ')"; return 1; }
    ( umask 077; sed -n "s/.*generated random password is '\(.*\)'.*/\1/p" <<<"$fo" >"$etc/forgejo-admin-password" )
    [[ -s "$etc/forgejo-admin-password" ]] || { warn "forgejo: admin created, but its password was not in the answer: reset it with  docker compose exec -u git forgejo forgejo admin user change-password --username forge-admin --password ..."; rm -f "$etc/forgejo-admin-password"; }
    log "forgejo: admin 'forge-admin' created (password in $etc/forgejo-admin-password)"
  fi
  backup_paths apps "$APPS_DATA" "$etc"
  ok "apps running: $APPS (on 127.0.0.1$( [[ "$ip" != 127.0.0.1 ]] && echo " and $ip"))"
  return 0
}
