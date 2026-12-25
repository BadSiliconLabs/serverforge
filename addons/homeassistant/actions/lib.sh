# shellcheck shell=bash
# shared by the Home Assistant add-on's actions (run by the gateway, as root, in the add-on's folder)
set -Eeuo pipefail
ENV_FILE="${HASS_ENV:-/etc/serverforge/homeassistant/addon.env}"
[[ -r "$ENV_FILE" ]] || { echo "Home Assistant is not set up yet (run serverforge with homeassistant in MODULES)" >&2; exit 1; }
# shellcheck disable=SC1090
. "$ENV_FILE"
DOCKER="${HASS_DOCKER:-docker}"
C="$HASS_CONTAINER"
# shellcheck disable=SC2034  # used by the actions that source this
CONF="$HASS_DIR/config"

# state: running, starting (it answers no page yet), stopped
hass_state() {
  local s
  s="$("$DOCKER" inspect -f '{{.State.Status}}' "$C" 2>/dev/null)" || { echo stopped; return; }
  [[ "$s" == running ]] || { echo stopped; return; }
  if curl -fsS -o /dev/null --max-time 3 "http://$HASS_ADDRESS/manifest.json" 2>/dev/null; then echo running; else echo starting; fi
}

# backup_arg : SF_INPUT must name one of the backups
backup_arg() {
  [[ "$SF_INPUT" =~ ^config-[0-9]{8}-[0-9]{6}\.tar\.gz$ && -f "$HASS_DIR/backups/$SF_INPUT" ]] || { echo "no such backup" >&2; exit 1; }
}
