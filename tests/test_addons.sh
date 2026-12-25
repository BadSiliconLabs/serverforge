#!/usr/bin/env bash
# Add-ons: modules in addons/<name>/ and /etc/serverforge/addons/<name>/ (setup.sh finds them, checks your
# own are root-only), and the shipped Minecraft add-on (its module against a fake docker, its actions).
# Everything in temp dirs; nothing touches the machine.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fails=0
ok()  { printf '  ok   %s\n' "$1"; }
bad() { printf '  FAIL %s\n' "$1"; fails=$((fails + 1)); }

echo "== setup.sh finds add-ons"
L="$(SF_ADDONS_DIR="$T/none" "$HERE/setup.sh" --list --json 2>/dev/null)"
jq -e '[.modules[].name] | (index("minecraft") != null) and (index("homeassistant") != null) and (.[-1] == "backup") and (index("minecraft") > index("cftunnel")) and (index("homeassistant") > index("cftunnel"))' <<<"$L" >/dev/null \
  && ok "the shipped add-ons (Home Assistant, Minecraft) are modules, after the built-in ones and before backup" || bad "list: $(jq -c '[.modules[].name]' <<<"$L")"
jq -e '.modules[] | select(.name == "minecraft") | (.description | test("Minecraft Java server")) and ([.settings[].name] | index("MINECRAFT_EULA") != null)' <<<"$L" >/dev/null \
  && ok "its description and settings, like any module" || bad "minecraft entry"

mkdir -p "$T/own/hello" "$T/own/base" "$T/own/Bad"
for d in hello base Bad; do printf '#!/usr/bin/env bash\n# %s: say hello\nmodule_%s() { log hi; }\n' "$d" "$d" >"$T/own/$d/module.sh"; done
chmod 755 "$T/own" "$T/own"/*; chmod 644 "$T/own"/*/module.sh
chmod g+w "$T/own/hello/module.sh"
out="$(SF_ADDONS_DIR="$T/own" "$HERE/setup.sh" --list --json 2>"$T/warn")"
! jq -e '[.modules[].name] | index("hello")' <<<"$out" >/dev/null && grep -q "hello skipped: it runs as root" "$T/warn" \
  && ok "your own add-on is refused while others could write to it (it runs as root)" || bad "writable add-on loaded: $(cat "$T/warn")"
grep -q "already a module called base" "$T/warn" && grep -q "Bad skipped: its name" "$T/warn" \
  && ok "add-ons cannot take a built-in module's name, or a bad name" || bad "clash/name: $(cat "$T/warn")"
chmod g-w "$T/own/hello/module.sh"
out="$(SF_ADDONS_DIR="$T/own" "$HERE/setup.sh" --list --json 2>/dev/null)"
jq -e '[.modules[].name] | index("hello") != null and .[-1] == "backup"' <<<"$out" >/dev/null && ok "root-only: your add-on is a module" || bad "own add-on not listed"

echo "== the Minecraft module"
mkdir -p "$T/bin" "$T/root"
cat >"$T/bin/docker" <<'EOS'
#!/usr/bin/env bash
echo "docker $*" >>"$DOCKER_LOG"
case "$1 ${2:-}" in
  "inspect -f") case "$3" in *Status*) echo "${MC_STATE:-running}" ;; *) echo "" ;; esac ;;
  "exec sf-minecraft") shift 2; echo "rcon $*" >>"$DOCKER_LOG"
    case "$2" in list) echo "There are 2 of a max of 10 players online: alice, bob" ;; whitelist) echo "Added $4 to the whitelist" ;;
      gamerule) [[ -n "${4:-}" ]] && echo "Game rule $3 is now set to $4" || { [[ "$3" == pvp ]] && echo "Game rule pvp is currently set to true" || echo "Game rule $3 is currently set to false"; } ;;
      tick) echo "Average time per tick: 0.4ms (Target: 50.0ms)" ;; gamemode) echo "Set $4's game mode to $3" ;; *) echo "" ;; esac ;;
  "logs -f") printf '[12:00:00] [Server thread/INFO]: alice joined the game\n[12:00:05] [Server thread/INFO]: <alice> hi\n[12:01:00] [Server thread/INFO]: alice left the game\n' ;;
  "logs --tail") printf '\033[32m[Server] Done\033[0m\n[12:00:01] [RCON Listener #1/INFO]: Thread RCON Client /0:0:0:0:0:0:0:1 started\n' ;;
esac
exit 0
EOS
chmod +x "$T/bin/docker"
export DOCKER_LOG="$T/docker.log"
run_mc() (
  set -Eeuo pipefail
  export PATH="$T/bin:$PATH" DRY_RUN=0 ASSUME_YES=1 FORGE_DIR="$HERE" BACKUP_DIR="$T/backups" CURRENT_MODULE=minecraft SF_BACKUP_D="$T/backup.d"
  MEDIA_PUID="$(id -u)"; MEDIA_PGID="$(id -g)"
  export MINECRAFT_ROOT="$T/root" MINECRAFT_DOCKER="$T/bin/docker" MINECRAFT_BIND=127.0.0.1 MEDIA_PUID MEDIA_PGID STEPS_DIR="$T/steps"
  for kv in "$@"; do export "${kv?}"; done
  # shellcheck disable=SC1091
  . "$HERE/lib/common.sh"
  # shellcheck disable=SC1091
  . "$HERE/addons/minecraft/module.sh"
  module_minecraft
)
set +e; run_mc >"$T/m0.log" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -q "MINECRAFT_EULA" "$T/m0.log" && [[ ! -e "$T/root/srv/minecraft/compose.yaml" ]] && ok "no EULA, no server (and nothing written)" || bad "ran without the EULA"
set +e; run_mc MINECRAFT_EULA=yes 'MINECRAFT_MOTD=hi"; rm -rf /' >"$T/m1.log" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -q "MINECRAFT_MOTD" "$T/m1.log" && ok "a MOTD with quotes is refused (it goes into the compose file)" || bad "MOTD injection"
set +e; run_mc MINECRAFT_EULA=yes MINECRAFT_TYPE=PAPER MINECRAFT_WHITELIST="alice,bob" MINECRAFT_OPS=alice >"$T/m2.log" 2>&1; rc=$?; set -e
C="$T/root/srv/minecraft/compose.yaml"
[[ $rc -eq 0 ]] && grep -q 'image: itzg/minecraft-server:2026.12.1' "$C" && grep -q '"127.0.0.1:25565:25565"' "$C" && grep -q 'TYPE: "PAPER"' "$C" \
  && grep -q 'WHITELIST: "alice,bob"' "$C" && grep -q 'ENFORCE_WHITELIST: "TRUE"' "$C" && grep -q "compose -f $C up -d" "$DOCKER_LOG" \
  && ok "the compose file (pinned image, the address asked for, the whitelist) and docker compose up" || { bad "module rc=$rc"; tail -5 "$T/m2.log"; }
E="$T/root/etc/serverforge/minecraft/addon.env"
[[ "$(stat -c %a "$E")" == 600 ]] && grep -q '^MINECRAFT_ADDRESS=127.0.0.1:25565$' "$E" && ok "what the actions need, root-only" || bad "addon.env"
grep -q '/srv/minecraft/data' "$T/backup.d/minecraft"* 2>/dev/null && ok "the world goes into the server's backups" || bad "backup paths: $(ls "$T/backup.d" 2>/dev/null)"

echo "== its actions"
sed -i "s|^MINECRAFT_DIR=.*|MINECRAFT_DIR=$T/root/srv/minecraft|; s|^MINECRAFT_COMPOSE=.*|MINECRAFT_COMPOSE=$C|; s|^MINECRAFT_BACKUPS_KEEP=.*|MINECRAFT_BACKUPS_KEEP=2|" "$E"
act() { MINECRAFT_ENV="$E" MINECRAFT_DOCKER="$T/bin/docker" SF_INPUT="${2:-}" "$HERE/addons/minecraft/actions/$1"; }
s="$(act status)"
jq -e '.state == "running" and .summary == "2 of 10 players online" and (.facts[] | select(.label == "Playing") | .value == "alice, bob") and (.facts[0].value == "127.0.0.1:25565")' <<<"$s" >/dev/null \
  && ok "status: state, players, address" || bad "status: $s"
[[ "$(MC_STATE=exited act status | jq -r .state)" == stopped ]] && ok "status: a stopped container is stopped" || bad "stopped state"
act say "hello there" >/dev/null && grep -q "rcon rcon-cli say hello there" "$DOCKER_LOG" && ok "say: the message goes to the console as one argument" || bad "say: $(tail -2 "$DOCKER_LOG")"
set +e; MC_STATE=exited act say "x" >/dev/null 2>"$T/err"; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -q "not running" "$T/err" && ok "console actions need a running server" || bad "say while stopped"
set +e; act whitelist 'bob; op mallory' >/dev/null 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && ok "whitelist: only a player name" || bad "whitelist injection"
mkdir -p "$T/root/srv/minecraft/data/world/region"; echo r >"$T/root/srv/minecraft/data/world/region/r.0.0.mca"
for i in 1 2 3; do act backup >/dev/null; sleep 1.1; done
n="$(find "$T/root/srv/minecraft/backups" -name 'world-*.tar.gz' | wc -l)"
[[ "$n" == 2 ]] && grep -q "rcon rcon-cli save-off" "$DOCKER_LOG" && grep -q "rcon rcon-cli save-on" "$DOCKER_LOG" \
  && grep -q "data/world/region/r.0.0.mca" < <(tar -tzf "$(find "$T/root/srv/minecraft/backups" -name 'world-*.tar.gz' | head -1)") \
  && ok "backup: saving paused, the world copied, the last 2 kept" || bad "backup: $n files"
echo "level-name=survival" >"$T/root/srv/minecraft/data/server.properties"; mkdir -p "$T/root/srv/minecraft/data/survival"; echo l >"$T/root/srv/minecraft/data/survival/level.dat"
act backup >/dev/null; f="$(find "$T/root/srv/minecraft/backups" -name 'world-*.tar.gz' -newer "$T/root/srv/minecraft/data/survival/level.dat" | head -1)"
grep -q "data/survival/level.dat" < <(tar -tzf "$f") && ok "backup: the world named in server.properties (level-name)" || bad "level-name backup"
[[ "$(act logs)" == "[Server] Done" ]] && ok "logs: the container's log, colours stripped" || bad "logs: $(act logs | od -c | head -2)"

echo "== the full panel"
for M in "$HERE"/addons/*/addon.json; do
  A_DIR="$(dirname "$M")"; A_NAME="$(basename "$A_DIR")"
  unref=""
  for id in $(jq -r '[.panel.actions[].id, .panel.status, .panel.logs, (.panel.tabs[]?.blocks[] | (.source // empty), (.log // empty), (.add // empty), (.action // empty), (.actions // [] | .[]), (.item_actions // [] | .[]))] | map(select(. != null)) | unique[]' "$M"); do
    [[ -x "$A_DIR/actions/$id" ]] || unref+=" $id(script)"
    jq -e --arg id "$id" '[.panel.actions[].id, .panel.status, .panel.logs, (.panel.tabs[]?.blocks[] | (.source // empty), (.log // empty))] | index($id) != null' "$M" >/dev/null || unref+=" $id(spec)"
  done
  [[ "$(jq -r .name "$M")" == "$A_NAME" && -z "$unref" ]] && ok "$A_NAME: every action its panel uses has its spec and its script" || bad "$A_NAME panel references:$unref"
  bad_keys=""
  for k in $(jq -r '.panel.tabs[]?.blocks[] | select(.type == "settings") | .settings[].key' "$M"); do grep -q "cfg $k " "$A_DIR/module.sh" || bad_keys+=" $k"; done
  [[ -z "$bad_keys" ]] && ok "$A_NAME: every setting in its panel is one its module reads" || bad "$A_NAME settings not in module.sh:$bad_keys"
done
echo '[{"uuid": "u1", "name": "alice", "level": 4}]' >"$T/root/srv/minecraft/data/ops.json"
p="$(act players)"
jq -e '[.items[].id] == ["alice", "bob"] and .items[0].subtitle == "operator" and .items[1].subtitle == "player"' <<<"$p" >/dev/null && ok "players: who is online, operators marked" || bad "players: $p"
[[ "$(MC_STATE=exited act players | jq -r .note)" == "The server is not running." ]] && ok "players: says when the server is stopped" || bad "players stopped"
echo '[{"uuid": "u1", "name": "alice"}]' >"$T/root/srv/minecraft/data/whitelist.json"; echo 'white-list=true' >>"$T/root/srv/minecraft/data/server.properties"
w="$(act whitelist-list)"
jq -e '.items == [{"id": "alice", "title": "alice"}] and (.note | startswith("Only these"))' <<<"$w" >/dev/null && ok "whitelist: from whitelist.json, enforced or not" || bad "whitelist-list: $w"
g="$(act gamerules)"
jq -e '(.items | length) == 11 and (.items[] | select(.id == "pvp") | .subtitle == "on" and .state == "true") and (.items[] | select(.id == "keep_inventory") | .subtitle == "off")' <<<"$g" >/dev/null \
  && ok "game rules: the ones worth a switch, with their values" || bad "gamerules: $(head -c 300 <<<"$g")"
[[ "$(act rule-on keep_inventory)" == "Game rule keep_inventory is now set to true" ]] && ok "game rule on" || bad "rule-on"
set +e; act rule-on 'pvp true; op x' >/dev/null 2>&1; r1=$?; act time 'day; op x' >/dev/null 2>&1; r2=$?; set -e
[[ $r1 -ne 0 && $r2 -ne 0 ]] && ok "game rule and time: only their own values" || bad "rule/time injection"
act time night >/dev/null && grep -q "rcon rcon-cli time set night" "$DOCKER_LOG" && ok "time: set" || bad "time"
s="$(act status)"
jq -e '[.facts[].label] | index("Performance") != null' <<<"$s" >/dev/null && ok "status: performance (ms per tick)" || bad "status perf: $s"
B="$(act backups)"
first="$(jq -r '.items[0].id' <<<"$B")"
[[ "$(jq '.items | length' <<<"$B")" -ge 2 && "$first" =~ ^world-[0-9]{8}-[0-9]{6}\.tar\.gz$ ]] && ok "backups: listed, newest first" || bad "backups: $B"
echo changed >"$T/root/srv/minecraft/data/survival/level.dat"
src="$(find "$T/root/srv/minecraft/backups" -name 'world-*.tar.gz' -newer "$T/root/srv/minecraft/data/whitelist.json" -o -name 'world-*.tar.gz' -print | sort | tail -1)"
act restore "$(basename "$src")" >/dev/null
[[ "$(cat "$T/root/srv/minecraft/data/survival/level.dat")" == l && "$(cat "$T/root/srv/minecraft/data/survival.before-restore/level.dat")" == changed ]] \
  && grep -q "compose -f $C stop" "$DOCKER_LOG" && ok "restore: the server stops, the backup goes in, the world it replaced is kept aside" || bad "restore"
set +e; act restore '../../etc/shadow' >/dev/null 2>&1; r1=$?; act delete-backup 'world-1.tar.gz' >/dev/null 2>&1; r2=$?; set -e
[[ $r1 -ne 0 && $r2 -ne 0 ]] && ok "restore and delete: only an existing backup by its name" || bad "backup name check"
act new-world >/dev/null
[[ ! -d "$T/root/srv/minecraft/data/survival" && -d "$T/root/srv/minecraft/data/survival.replaced" ]] && ok "new world: the old one kept aside, the server makes a new one" || bad "new-world"

echo "== the Home Assistant add-on"
mkdir -p "$T/hroot"
cat >"$T/bin/curl" <<'EOS'
#!/bin/sh
[ -n "$HASS_UP" ] && exit 0 || exit 7
EOS
chmod +x "$T/bin/curl"
cat >"$T/bin/hdocker" <<'EOS'
#!/usr/bin/env bash
echo "docker $*" >>"$DOCKER_LOG"
case "$1 ${2:-}" in
  "inspect -f") case "$3" in *Status*) echo "${HA_STATE:-running}" ;; *Labels*) echo "2026.12.3" ;; *) echo "" ;; esac ;;
  "exec sf-homeassistant") [[ -n "${HA_BAD:-}" ]] && echo "Testing configuration at /config
ERROR:homeassistant: Invalid config for 'light'" || echo "Testing configuration at /config" ;;
  "logs --tail") echo "2026-12-25 INFO (MainThread) [homeassistant.core] Starting Home Assistant" ;;
esac
exit 0
EOS
chmod +x "$T/bin/hdocker"
run_ha() (
  set -Eeuo pipefail
  export PATH="$T/bin:$PATH" DRY_RUN=0 ASSUME_YES=1 FORGE_DIR="$HERE" BACKUP_DIR="$T/hbackups" CURRENT_MODULE=homeassistant SF_BACKUP_D="$T/hbackup.d"
  export HASS_ROOT="$T/hroot" HASS_DOCKER="$T/bin/hdocker" HASS_BIND=127.0.0.1 STEPS_DIR="$T/steps"
  for kv in "$@"; do export "${kv?}"; done
  # shellcheck disable=SC1091
  . "$HERE/lib/common.sh"
  # shellcheck disable=SC1091
  . "$HERE/addons/homeassistant/module.sh"
  module_homeassistant
)
set +e; run_ha HASS_NETWORK=host HASS_PORT=9000 >"$T/h0.log" 2>&1; r1=$?; run_ha 'HASS_DEVICES=/dev/../etc/shadow' >>"$T/h0.log" 2>&1; r2=$?; set -e
[[ $r1 -ne 0 && $r2 -ne 0 ]] && ok "homeassistant: host network on another port, and a device path outside /dev, refused" || bad "ha checks"
set +e; run_ha HASS_DEVICES="/dev/ttyUSB0" >"$T/h1.log" 2>&1; rc=$?; set -e
HC="$T/hroot/srv/homeassistant/compose.yaml"
[[ $rc -eq 0 ]] && grep -q 'image: ghcr.io/home-assistant/home-assistant:2026.12.3' "$HC" && grep -q '"127.0.0.1:8123:8123"' "$HC" && grep -q '"/dev/ttyUSB0:/dev/ttyUSB0"' "$HC" \
  && grep -q "compose -f $HC up -d" "$DOCKER_LOG" && ok "homeassistant: the compose file (pinned image, the address asked for, the USB stick) and up" || { bad "ha module rc=$rc"; tail -3 "$T/h1.log"; }
HE="$T/hroot/etc/serverforge/homeassistant/addon.env"
sed -i "s|^HASS_DIR=.*|HASS_DIR=$T/hroot/srv/homeassistant|; s|^HASS_COMPOSE=.*|HASS_COMPOSE=$HC|; s|^HASS_BACKUPS_KEEP=.*|HASS_BACKUPS_KEEP=2|" "$HE"
hact() { HASS_ENV="$HE" HASS_DOCKER="$T/bin/hdocker" PATH="$T/bin:$PATH" SF_INPUT="${2:-}" "$HERE/addons/homeassistant/actions/$1"; }
mkdir -p "$T/hroot/srv/homeassistant/config/.storage"
echo '{"data": {"entries": [{"entry_id": "e1", "domain": "hue", "title": "Living room", "disabled_by": null}, {"entry_id": "e2", "domain": "met", "title": "Home", "disabled_by": "user"}]}}' >"$T/hroot/srv/homeassistant/config/.storage/core.config_entries"
[[ "$(hact status | jq -r .state)" == starting && "$(HASS_UP=1 hact status | jq -r '.summary + " | " + (.facts[] | select(.label == "Owner account") | .value)')" == "running, 1 integrations | not yet: open the page and create it" ]] \
  && ok "homeassistant status: starting until its page answers; integrations; the owner account still to make" || bad "ha status: $(HASS_UP=1 hact status)"
[[ "$(hact integrations | jq -c '[.items[] | .title + "/" + .subtitle]')" == '["Home/met · disabled","Living room/hue"]' ]] && ok "homeassistant: the integrations set up" || bad "ha integrations: $(hact integrations)"
[[ "$(hact check)" == "the configuration is valid" ]] && { set +e; HA_BAD=1 hact check >"$T/hcheck" 2>&1; rc=$?; set -e; [[ $rc -ne 0 ]] && grep -q "Invalid config" "$T/hcheck"; } \
  && ok "homeassistant: check the configuration (and show what is wrong)" || bad "ha check"
echo v1 >"$T/hroot/srv/homeassistant/config/configuration.yaml"; echo log >"$T/hroot/srv/homeassistant/config/home-assistant.log"
for i in 1 2 3; do hact backup >/dev/null; sleep 1.1; done
hb="$(hact backups)"; first="$(jq -r '.items[-1].id' <<<"$hb")"
[[ "$(jq '.items | length' <<<"$hb")" == 2 ]] && ! grep -q home-assistant.log < <(tar -tzf "$T/hroot/srv/homeassistant/backups/$first") && ok "homeassistant: backups without the log, the last 2 kept" || bad "ha backups: $hb"
echo v2 >"$T/hroot/srv/homeassistant/config/configuration.yaml"
hact restore "$first" >/dev/null
[[ "$(cat "$T/hroot/srv/homeassistant/config/configuration.yaml")" == v1 && "$(cat "$T/hroot/srv/homeassistant/config.before-restore/configuration.yaml")" == v2 ]] \
  && ok "homeassistant: restore, the configuration it replaced kept aside" || bad "ha restore"

echo "== Minecraft extras"
set +e; run_mc MINECRAFT_EULA=yes MINECRAFT_BACKUP_SCHEDULE='daily; rm -rf /' >"$T/m5.log" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && ok "schedules: only a calendar" || bad "schedule injection"
set +e; run_mc MINECRAFT_EULA=yes MINECRAFT_BACKUP_SCHEDULE="*-*-* 04:30" MINECRAFT_RESTART_SCHEDULE="Mon..Fri 05:00" MINECRAFT_NOTIFY_JOINS=yes >"$T/m6.log" 2>&1; rc=$?; set -e
SD="$T/root/etc/systemd/system"
[[ $rc -eq 0 ]] && grep -q '^OnCalendar=\*-\*-\* 04:30$' "$SD/sf-minecraft-backup.timer" && grep -q "^ExecStart=$HERE/addons/minecraft/actions/backup$" "$SD/sf-minecraft-backup.service" \
  && grep -q '^OnCalendar=Mon..Fri 05:00$' "$SD/sf-minecraft-restart.timer" && grep -q "actions/joins-watch$" "$SD/sf-minecraft-joins.service" \
  && ok "schedules: backup and restart timers running this add-on's actions; the join messages" || { bad "units rc=$rc"; tail -3 "$T/m6.log"; }
set +e; run_mc MINECRAFT_EULA=yes MINECRAFT_RESTART_SCHEDULE="" MINECRAFT_NOTIFY_JOINS=no >"$T/m7.log" 2>&1; set -e
[[ ! -e "$SD/sf-minecraft-restart.timer" && ! -e "$SD/sf-minecraft-joins.service" && -e "$SD/sf-minecraft-backup.timer" ]] && ok "schedules: turned off, their units go" || bad "units not removed"
sed -i "s|^MINECRAFT_DIR=.*|MINECRAFT_DIR=$T/root/srv/minecraft|; s|^MINECRAFT_COMPOSE=.*|MINECRAFT_COMPOSE=$C|" "$E"   # the runs above rewrote it
act gm-creative alice >/dev/null && grep -q "rcon rcon-cli gamemode creative alice" "$DOCKER_LOG" && ok "game mode per player" || bad "gamemode"
bk="$(act backups | jq -r '.items[0].id')"
[[ "$(act backup-file "$bk")" == "$T/root/srv/minecraft/backups/$bk" ]] && { set +e; act backup-file "../../x" >/dev/null 2>&1; rc=$?; set -e; [[ $rc -ne 0 ]]; } \
  && ok "download: the path of one backup, nothing else" || bad "backup-file"
mkdir -p "$T/bin2"; printf '#!/bin/sh\necho "$*" >>"%s/notified"\n' "$T" >"$T/bin2/sf-notify"; chmod +x "$T/bin2/sf-notify"
MINECRAFT_ENV="$E" MINECRAFT_DOCKER="$T/bin/docker" PATH="$T/bin2:$PATH" "$HERE/addons/minecraft/actions/joins-watch"
[[ "$(cat "$T/notified")" == "$(printf -- '-t Minecraft -T video_game alice joined the game\n-t Minecraft -T video_game alice left the game')" ]] && ok "join messages: who joined and left, nothing else" || bad "joins: $(cat "$T/notified" 2>&1)"

echo
[[ $fails -eq 0 ]] && echo "ADDON TESTS PASSED" || { echo "ADDON TESTS FAILED ($fails)"; exit 1; }
