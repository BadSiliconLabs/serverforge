# shellcheck shell=bash
# shared by the Minecraft add-on's actions (run by the gateway, as root, in the add-on's folder)
set -Eeuo pipefail
ENV_FILE="${MINECRAFT_ENV:-/etc/serverforge/minecraft/addon.env}"
[[ -r "$ENV_FILE" ]] || { echo "Minecraft is not set up yet (run serverforge with minecraft in MODULES)" >&2; exit 1; }
# shellcheck disable=SC1090
. "$ENV_FILE"
DOCKER="${MINECRAFT_DOCKER:-docker}"
C="$MINECRAFT_CONTAINER"

# state: running, starting (the game is still loading), stopped
mc_state() {
  local s h
  s="$("$DOCKER" inspect -f '{{.State.Status}}' "$C" 2>/dev/null)" || { echo stopped; return; }
  [[ "$s" == running ]] || { echo stopped; return; }
  h="$("$DOCKER" inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$C" 2>/dev/null || true)"
  [[ "$h" == starting || "$h" == unhealthy ]] && echo starting || echo running
}

# rcon ARGS... : a console command (the image's rcon-cli knows the console password)
rcon() { "$DOCKER" exec "$C" rcon-cli "$@"; }

need_running() { [[ "$(mc_state)" == running ]] || { echo "the server is not running (yet)" >&2; exit 1; }; }
