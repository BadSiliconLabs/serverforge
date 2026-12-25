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

# mc_level : the world's folder name (level-name in server.properties)
mc_level() {
  local l
  l="$(sed -n 's/^level-name=//p' "$MINECRAFT_DIR/data/server.properties" 2>/dev/null | tail -1 || true)"
  [[ "$l" =~ ^[A-Za-z0-9._\ -]+$ && "$l" != *..* ]] && echo "$l" || echo world
}

# player_arg : SF_INPUT must be a Minecraft player name
player_arg() { [[ "$SF_INPUT" =~ ^[A-Za-z0-9_]{3,16}$ ]] || { echo "not a player name" >&2; exit 1; }; }

# backup_arg : SF_INPUT must name one of the backups
backup_arg() {
  [[ "$SF_INPUT" =~ ^world-[0-9]{8}-[0-9]{6}\.tar\.gz$ && -f "$MINECRAFT_DIR/backups/$SF_INPUT" ]] || { echo "no such backup" >&2; exit 1; }
}

# set_aside SUFFIX : move the world folders to <folder>.SUFFIX, replacing the previous ones set aside
set_aside() {
  local l w
  l="$(mc_level)"
  for w in "$l" "${l}_nether" "${l}_the_end"; do
    rm -rf "${MINECRAFT_DIR:?}/data/$w.$1"
    [[ -d "$MINECRAFT_DIR/data/$w" ]] && mv "$MINECRAFT_DIR/data/$w" "$MINECRAFT_DIR/data/$w.$1"
  done
  return 0
}
