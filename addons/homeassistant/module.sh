#!/usr/bin/env bash
# homeassistant: Home Assistant (home automation) in a container: its config backed up, checked and managed from the app.
# shellcheck shell=bash
#
# An add-on (see addons/README.md): turn it on by adding "homeassistant" to MODULES.
#
#   HASS_BIND="lan"            where its web page answers: lan (your network) or 127.0.0.1 (then reach it through
#                              the dns module's local names or an SSH tunnel). Port HASS_PORT (8123)
#   HASS_NETWORK="bridge"      bridge (only HASS_PORT, on HASS_BIND) or host (it finds devices on your network by
#                              itself, mDNS/UPnP; it then listens on every address of this server)
#   HASS_DEVICES=""            USB sticks it may use (Zigbee, Z-Wave), e.g. "/dev/ttyUSB0 /dev/serial/by-id/usb-..."
#   HASS_DIR="/srv/homeassistant"   config/ (everything Home Assistant keeps) and backups/ (HASS_BACKUPS_KEEP)
# The first visit to the web page creates the owner's account (onboarding): do it before anyone else can.
# HASS_ROOT / HASS_DOCKER (tests).

module_homeassistant() {
  cfg HASS_BIND "lan"
  cfg HASS_PORT "8123"
  cfg HASS_NETWORK "bridge"
  cfg HASS_DEVICES ""
  cfg HASS_DIR "/srv/homeassistant"
  cfg HASS_BACKUPS_KEEP "7"
  cfg HASS_IMAGE "ghcr.io/home-assistant/home-assistant:2026.12.3"
  local R="${HASS_ROOT:-}" docker="${HASS_DOCKER:-docker}" dev bind

  [[ "$HASS_PORT" =~ ^[0-9]+$ && "$HASS_PORT" -ge 1024 && "$HASS_PORT" -le 65535 ]] || die "HASS_PORT: 1024-65535 (got '$HASS_PORT')"
  [[ "$HASS_NETWORK" =~ ^(bridge|host)$ ]] || die "HASS_NETWORK: bridge or host"
  [[ "$HASS_NETWORK" == bridge || "$HASS_PORT" == 8123 ]] || die "HASS_PORT: with HASS_NETWORK=host Home Assistant listens on 8123 (change it in its own settings)"
  for dev in $HASS_DEVICES; do
    [[ "$dev" =~ ^/dev/[A-Za-z0-9/_.:-]+$ && "$dev" != *..* ]] || die "HASS_DEVICES: '$dev' is not a device path (/dev/...)"
  done
  [[ "$HASS_DIR" == /* && "$HASS_DIR" =~ ^[A-Za-z0-9/._-]+$ ]] || die "HASS_DIR: an absolute path without spaces or quotes"
  [[ "$HASS_BACKUPS_KEEP" =~ ^[0-9]{1,3}$ && "$HASS_BACKUPS_KEEP" -ge 1 ]] || die "HASS_BACKUPS_KEEP: a number from 1"
  [[ "$HASS_IMAGE" =~ ^[a-z0-9][a-z0-9._/:@-]*$ ]] || die "HASS_IMAGE: not an image name"
  bind="$(publish_ip "$HASS_BIND")"
  [[ "$HASS_NETWORK" == bridge ]] || warn "HASS_NETWORK=host: Home Assistant listens on every address of this server (port 8123); keep the firewall closed to the internet"
  have "$docker" || [[ "$DRY_RUN" == 1 ]] || die "Docker is needed: add docker to MODULES"

  local dir="$R$HASS_DIR" etc="$R/etc/serverforge/homeassistant" addr
  [[ "$HASS_NETWORK" == host ]] && addr="$(server_ip 2>/dev/null || echo this-server):8123" || addr="$bind:$HASS_PORT"
  run install -d -m 0755 "$dir"
  run install -d -m 0750 "$dir/config" "$dir/backups"
  run install -d -m 0700 "$etc"
  write_file "$etc/addon.env" 0600 <<ENV
# managed by serverforge (homeassistant): what the app's buttons use
HASS_DIR=$HASS_DIR
HASS_COMPOSE=$HASS_DIR/compose.yaml
HASS_CONTAINER=sf-homeassistant
HASS_ADDRESS=$addr
HASS_BACKUPS_KEEP=$HASS_BACKUPS_KEEP
ENV

  local net devices=""
  if [[ "$HASS_NETWORK" == host ]]; then net="    network_mode: host"; else net="    ports: [\"$bind:$HASS_PORT:8123\"]"; fi
  if [[ -n "$HASS_DEVICES" ]]; then
    devices="    devices:"$'\n'
    for dev in $HASS_DEVICES; do devices+="      - \"$dev:$dev\""$'\n'; done
  fi
  write_file "$dir/compose.yaml" 0644 <<YAML
# managed by serverforge (homeassistant). Change HASS_* in the config and run again.
name: homeassistant
services:
  homeassistant:
    image: $HASS_IMAGE
    container_name: sf-homeassistant
    restart: unless-stopped
$net
    environment:
      TZ: "${TIMEZONE:-UTC}"
    volumes:
      - "$HASS_DIR/config:/config"
      - "/etc/localtime:/etc/localtime:ro"
${devices}
YAML

  backup_paths homeassistant "$HASS_DIR/config"
  backup_excludes homeassistant "$HASS_DIR/config/home-assistant.log*" "$HASS_DIR/config/tts"

  if [[ "$DRY_RUN" == 1 ]]; then
    log "[dry-run] would run: docker compose -f $HASS_DIR/compose.yaml up -d (Home Assistant on $addr)"
    return 0
  fi
  "$docker" compose -f "$dir/compose.yaml" config -q || { warn "the generated compose file is not valid: $dir/compose.yaml"; return 1; }
  "$docker" compose -f "$dir/compose.yaml" up -d --remove-orphans
  ok "Home Assistant starting on http://$addr (the first visit creates the owner's account)"
  return 0
}

steps_homeassistant() {
  local addr
  addr="$(sed -n 's/^HASS_ADDRESS=//p' /etc/serverforge/homeassistant/addon.env 2>/dev/null || true)"
  step_note "Home Assistant" <<STEPS
  - Open http://${addr:-this-server:8123} and create the owner's account now: until then, anyone who can
    reach the page can claim it.
  - The app (Apps > Add-ons > Home Assistant) starts and stops it, checks its configuration, backs it up
    and restores it, and shows the integrations and the log.
STEPS
}

# setup.sh --remove homeassistant: the container and the compose file go; its config and backups stay
remove_homeassistant() { return 0; }
