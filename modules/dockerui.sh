#!/usr/bin/env bash
# dockerui: Portainer CE, a web UI to manage Docker (containers, stacks, images, volumes, logs, shells).
# The admin account is created for you through Portainer's API (Portainer locks an unconfigured
# instance after 5 minutes, so doing it here also avoids that trap).
#   DOCKERUI_ACCESS="full"      Portainer gets the Docker socket: it can do anything (root-equivalent)
#   DOCKERUI_ACCESS="readonly"  Portainer talks to a socket proxy that only answers reads (containers,
#                               logs, stats, images, volumes, networks): a look-only UI that cannot
#                               start, stop, exec into or create anything, even if its login leaks.
# (Managing Docker needs write access, so a proxy only makes sense for a read-only UI.)
# shellcheck shell=bash

module_dockerui() {
  cfg DOCKERUI_DIR "/srv/appdata/portainer"
  cfg DOCKERUI_PORT "9000"
  cfg DOCKERUI_BIND "127.0.0.1"
  cfg DOCKERUI_USER "admin"
  cfg DOCKERUI_PASSWORD ""
  cfg DOCKERUI_CRED_DIR "/etc/serverforge/dockerui"
  cfg DOCKERUI_ACCESS "full"
  [[ "$DOCKERUI_ACCESS" =~ ^(full|readonly)$ ]] || die "DOCKERUI_ACCESS must be full or readonly"

  if ! have docker; then
    log "docker not found; running docker module first"
    # shellcheck disable=SC1091
    . "$FORGE_DIR/modules/docker.sh"
    module_docker
  fi
  have jq || pkg_install jq
  have curl || pkg_install curl

  [[ "$DOCKERUI_PORT" =~ ^[0-9]+$ && "$DOCKERUI_PORT" -ge 1 && "$DOCKERUI_PORT" -le 65535 ]] || die "DOCKERUI_PORT must be a port number"
  [[ "$DOCKERUI_BIND" =~ ^[0-9.]+$|^\[?[0-9a-fA-F:]+\]?$ ]] || die "DOCKERUI_BIND must be an IP address (e.g. 127.0.0.1)"
  if [[ "$DOCKERUI_BIND" != "127.0.0.1" && "$DOCKERUI_ACCESS" == full ]]; then
    warn "Portainer is bound to $DOCKERUI_BIND. It controls Docker (root-equivalent on this machine): keep it behind a VPN, SSH tunnel or HTTPS reverse proxy."
  fi

  run mkdir -p "$DOCKERUI_DIR/data"
  # -H pre-registers the local Docker as the environment, so there is nothing to click through
  if [[ "$DOCKERUI_ACCESS" == full ]]; then
    write_file "$DOCKERUI_DIR/compose.yaml" 0644 <<YAML
# managed by serverforge
name: portainer
services:
  portainer:
    image: portainer/portainer-ce:latest
    container_name: portainer
    restart: unless-stopped
    command: -H unix:///var/run/docker.sock
    ports: ["$DOCKERUI_BIND:$DOCKERUI_PORT:9000"]
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock
      - $DOCKERUI_DIR/data:/data
YAML
  else
    # the proxy has the socket (read-only mount) on a network with no way out; POST=0 refuses every
    # write, EXEC/BUILD/SECRETS... stay off (their defaults), and Portainer never sees the socket
    write_file "$DOCKERUI_DIR/compose.yaml" 0644 <<YAML
# managed by serverforge (DOCKERUI_ACCESS=readonly)
name: portainer
services:
  docker-proxy:
    image: tecnativa/docker-socket-proxy:0.3
    container_name: portainer-docker-proxy
    restart: unless-stopped
    environment:
      POST: "0"
      CONTAINERS: "1"
      IMAGES: "1"
      NETWORKS: "1"
      VOLUMES: "1"
      INFO: "1"
      SYSTEM: "1"
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock:ro
    networks: [docker-api]
  portainer:
    image: portainer/portainer-ce:latest
    container_name: portainer
    restart: unless-stopped
    depends_on: [docker-proxy]
    command: -H tcp://docker-proxy:2375
    ports: ["$DOCKERUI_BIND:$DOCKERUI_PORT:9000"]
    volumes:
      - $DOCKERUI_DIR/data:/data
    networks: [docker-api, default]
networks:
  docker-api:
    internal: true
YAML
  fi

  if [[ "$DRY_RUN" == "1" ]]; then
    log "[dry-run] would start Portainer on $DOCKERUI_BIND:$DOCKERUI_PORT and create the admin account"
    return 0
  fi

  docker compose -f "$DOCKERUI_DIR/compose.yaml" config -q || { warn "generated compose file is invalid"; return 1; }
  docker compose -f "$DOCKERUI_DIR/compose.yaml" up -d --remove-orphans

  local api="http://${ML_HOST:-127.0.0.1}:${DOCKERUI_API_PORT:-$DOCKERUI_PORT}/api" i up=0 code
  for ((i = 0; i < ${DOCKERUI_WAIT:-60}; i++)); do
    curl -s -o /dev/null --max-time 3 "$api/system/status" && { up=1; break; }
    sleep "${DOCKERUI_SLEEP:-2}"
  done
  [[ $up -eq 1 ]] || { warn "Portainer did not come up on port $DOCKERUI_PORT; see: docker logs portainer"; return 1; }

  local credfile="$DOCKERUI_CRED_DIR/credentials.env"
  install -d -m 700 "$DOCKERUI_CRED_DIR"
  # shellcheck disable=SC1090
  [[ -f "$credfile" ]] && . "$credfile"
  local user="${PORTAINER_USER:-$DOCKERUI_USER}" pass="${PORTAINER_PASS:-${DOCKERUI_PASSWORD:-}}"

  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$api/users/admin/check" || true)"
  if [[ "$code" == "204" || "$code" == "200" ]]; then
    log "Portainer: admin account already exists"
    [[ -f "$credfile" ]] || warn "Portainer already has an admin that serverforge did not create; sign in with your own credentials"
    return 0
  fi

  [[ -n "$pass" ]] || pass="$(gen_secret 12)"   # Portainer requires >= 12 characters
  [[ ${#pass} -ge 12 ]] || { warn "DOCKERUI_PASSWORD must be at least 12 characters (Portainer's rule)"; return 1; }
  local body attempt hdr="$DOCKERUI_CRED_DIR/.setup-header" tok
  body="$(U="$user" P="$pass" jq -nc '{Username:$ENV.U, Password:$ENV.P}')"
  for attempt in 1 2; do
    # newer Portainer wants the one-time setup token from its log (X-Setup-Token); older ones ignore
    # the header. It goes to curl in a root-only file, never on a command line
    tok="$(docker logs portainer 2>&1 | sed -n 's/^setup_token=\([0-9A-Za-z]*\).*/\1/p' | tail -n 1 || true)"
    ( umask 077; printf 'X-Setup-Token: %s\n' "$tok" >"$hdr" )
    code="$(printf '%s' "$body" | curl -s -o /dev/null -w '%{http_code}' --max-time 15 -X POST -H 'Content-Type: application/json' -H "@$hdr" --data-binary @- "$api/users/admin/init" || true)"
    [[ "$code" == "200" ]] && break
    if [[ $attempt -eq 1 ]]; then
      # a Portainer left unconfigured for >5 minutes locks itself; a restart reopens the setup window
      warn "Portainer setup returned HTTP ${code:-000}; restarting it once and retrying"
      docker restart portainer >/dev/null 2>&1 || true
      sleep "${DOCKERUI_SLEEP:-2}"
      for ((i = 0; i < ${DOCKERUI_WAIT:-60}; i++)); do
        curl -s -o /dev/null --max-time 3 "$api/system/status" && break
        sleep "${DOCKERUI_SLEEP:-2}"
      done
    fi
  done
  rm -f "$hdr"
  [[ "$code" == "200" ]] || { warn "could not create the Portainer admin (HTTP ${code:-000})"; return 1; }

  ( umask 077; printf 'PORTAINER_USER=%q\nPORTAINER_PASS=%q\n' "$user" "$pass" >"$credfile" )
  chmod 600 "$credfile"
  ok "Portainer ready on $DOCKERUI_BIND:$DOCKERUI_PORT (admin '$user'; password in $credfile)"
}
