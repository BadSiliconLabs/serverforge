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
jq -e '[.modules[].name] | (index("minecraft") != null) and (.[-1] == "backup") and (index("minecraft") > index("cftunnel"))' <<<"$L" >/dev/null \
  && ok "the shipped Minecraft add-on is a module, after the built-in ones and before backup" || bad "list: $(jq -c '[.modules[].name]' <<<"$L")"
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
    case "$2" in list) echo "There are 2 of a max of 10 players online: alice, bob" ;; whitelist) echo "Added $4 to the whitelist" ;; *) echo "" ;; esac ;;
  "logs --tail") printf '\033[32m[Server] Done\033[0m\n' ;;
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

echo
[[ $fails -eq 0 ]] && echo "ADDON TESTS PASSED" || { echo "ADDON TESTS FAILED ($fails)"; exit 1; }
