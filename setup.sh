#!/usr/bin/env bash
# serverforge - modular, idempotent Linux server setup.
# Usage: sudo ./setup.sh [options]
set -Eeuo pipefail

SERVERFORGE_VERSION="1.4.0"
FORGE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export FORGE_DIR
# shellcheck source=lib/common.sh
. "$FORGE_DIR/lib/common.sh"
# shellcheck source=lib/steps.sh
. "$FORGE_DIR/lib/steps.sh"

# Every module, in the order they always run, whatever order you list them in:
# the baseline and the Anvil identity first, storage before the things that write to it, docker before containers, vpn before nas
# (so shares can allow the VPN subnet), caddy before the services that publish a site through it,
# backup last (other modules register their data with it).
ALL_MODULES=(base user ssh firewall fail2ban updates sysctl anvil raid docker dockerui vpn nas caddy media medialink iptv cloud photos dashboard backup)

# collect_steps MODULE... : print the recorded manual steps of those modules
collect_steps() {
  local m f
  for m in "$@"; do
    f="$STEPS_DIR/$m.txt"
    if [[ -s "$f" ]]; then cat "$f"; fi
  done
  return 0
}

# one line per module: name + the description from line 2 of its file
list_modules() {
  local m desc
  for m in "${ALL_MODULES[@]}"; do
    desc="$(sed -n '2s/^# *[a-z0-9]*: *//p' "$FORGE_DIR/modules/$m.sh")"
    printf '  %-10s %s\n' "$m" "$desc"
  done
}

# run_module NAME : runs the module in its own subshell with errexit really in force.
# (A subshell in an `if`, `&&` or `||` silently ignores `set -e`, so a failing command
# would be skipped and the module reported as done. Hence the plain statement + MODULE_RC.)
MODULE_RC=0
run_module() {
  local m="$1"
  set +e
  (
    set -Eeuo pipefail
    exec 9>&-   # programs started by modules must not inherit (and keep holding) the run lock
    # shellcheck disable=SC2154  # rc is assigned inside the trap string itself
    trap 'rc=$?; warn "failed (exit $rc) at ${BASH_SOURCE[0]##*/}:$LINENO: $BASH_COMMAND"' ERR
    # shellcheck disable=SC1090
    . "$FORGE_DIR/modules/$m.sh"
    "module_${m}"
    trap - ERR
    if [[ "$DRY_RUN" != "1" ]] && declare -F "steps_${m}" >/dev/null; then
      "steps_${m}" || warn "could not record next steps for $m"
    fi
  )
  MODULE_RC=$?
  set -e
  return 0
}

CONFIG_FILE=""
MODULES_ARG=""
LIST_ONLY=0
SHOW_STEPS=0
WIZARD=0

usage() {
  cat <<EOF
serverforge $SERVERFORGE_VERSION - modular, idempotent Linux server setup

Usage: sudo ./setup.sh [options]

Options:
  -w, --wizard          interactive: build the config with questions, save it, then run it
                        (with -c FILE: edit that file; default: config.env next to setup.sh)
  -c, --config FILE     load settings from FILE (see config.example.env)
  -m, --modules LIST    comma-separated modules to run (overrides MODULES in config)
  -a, --all-safe        run the baseline: base,user,ssh,firewall,fail2ban,updates,sysctl,anvil
  -n, --dry-run         print what would happen, change nothing
  -y, --yes             don't prompt (generate what would be asked, list it at the end)
  -l, --list            list available modules
  -s, --steps           show the manual steps still pending from earlier runs
  -V, --version         print the version
  -h, --help            this help

Modules always run in dependency order (see --list), whatever order you give them in.

Examples:
  sudo ./setup.sh --wizard
  sudo ./setup.sh -c config.env -n
  sudo ./setup.sh -c config.env
  sudo ./setup.sh -m base,docker,caddy -y
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -c|--config)  CONFIG_FILE="${2:?missing file}"; shift 2 ;;
    -m|--modules) MODULES_ARG="${2:?missing list}"; shift 2 ;;
    -a|--all-safe) MODULES_ARG="base,user,ssh,firewall,fail2ban,updates,sysctl,anvil"; shift ;;
    -n|--dry-run) DRY_RUN=1; shift ;;
    -y|--yes)     ASSUME_YES=1; shift ;;
    -l|--list)    LIST_ONLY=1; shift ;;
    -s|--steps)   SHOW_STEPS=1; shift ;;
    -w|--wizard|-i|--interactive) WIZARD=1; shift ;;
    -V|--version) echo "serverforge $SERVERFORGE_VERSION"; exit 0 ;;
    -h|--help)    usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage; exit 2 ;;
  esac
done
export DRY_RUN ASSUME_YES

if [[ $SHOW_STEPS -eq 1 ]]; then
  out="$(collect_steps "${ALL_MODULES[@]}")"
  if [[ -n "$out" ]]; then printf '%s\n' "$out"; else echo "No manual steps pending."; fi
  exit 0
fi

if [[ $LIST_ONLY -eq 1 ]]; then
  list_modules
  exit 0
fi

# ---------- interactive mode ----------
# With no config, no module list and a person at the keyboard, offer the wizard instead of
# silently running the baseline.
if [[ $WIZARD -eq 0 && -z "$CONFIG_FILE" && -z "$MODULES_ARG" && ! -r "$FORGE_DIR/config.env" \
      && "${ASSUME_YES:-0}" != 1 && "${DRY_RUN:-0}" != 1 && -t 0 && -t 2 ]]; then
  if confirm "No config.env yet. Build one now with a few questions (interactive setup)?"; then WIZARD=1; fi
fi
if [[ $WIZARD -eq 1 ]]; then
  # shellcheck source=lib/wizard.sh
  . "$FORGE_DIR/lib/wizard.sh"
  wizard_main "${CONFIG_FILE:-$FORGE_DIR/config.env}"
  exit $?
fi

# ---------- config ----------
if [[ -z "$CONFIG_FILE" && -r "$FORGE_DIR/config.env" ]]; then CONFIG_FILE="$FORGE_DIR/config.env"; fi
if [[ -n "$CONFIG_FILE" ]]; then
  [[ -r "$CONFIG_FILE" ]] || die "cannot read config: $CONFIG_FILE"
  # it can hold passwords and keys: it should not be readable by other users
  if [[ "$(stat -c %a "$CONFIG_FILE" 2>/dev/null || echo 600)" =~ [4-7]$ ]]; then
    warn "$CONFIG_FILE is readable by every user on this machine and may contain secrets: chmod 600 $CONFIG_FILE"
  fi
  # shellcheck disable=SC1090
  . "$CONFIG_FILE"
fi

# defaults shared across modules
cfg MODULES "base,user,ssh,firewall,fail2ban,updates,sysctl,anvil"
cfg TIMEZONE "UTC"
cfg LOCALE "en_US.UTF-8"
cfg ADMIN_USER "admin"
cfg SSH_PORT "22"
cfg MEDIA_ROOT "/srv/media"
cfg MEDIA_CONFIG_ROOT "/srv/appdata"
cfg MEDIA_SERVICES "jellyfin,sonarr,radarr,prowlarr,qbittorrent,sabnzbd"

[[ -n "$MODULES_ARG" ]] && MODULES="$MODULES_ARG"

[[ "$SSH_PORT" =~ ^[0-9]+$ && "$SSH_PORT" -ge 1 && "$SSH_PORT" -le 65535 ]] || die "SSH_PORT must be a number between 1 and 65535 (got '$SSH_PORT')"
[[ "$ADMIN_USER" =~ ^[a-z_][a-z0-9_.-]*$ && ${#ADMIN_USER} -le 32 ]] || die "ADMIN_USER '$ADMIN_USER' is not a valid user name"

if [[ "$DRY_RUN" != "1" ]]; then
  require_root
fi
detect_os
log "serverforge $SERVERFORGE_VERSION on ${OS_ID} ${OS_VERSION} (package manager: ${PKG})"

# ---------- resolve module list: validate, de-duplicate, dependency order ----------
IFS=',' read -r -a WANTED <<<"${MODULES//[[:space:]]/}"
for m in "${WANTED[@]}"; do
  [[ -z "$m" ]] && continue
  found=0
  for a in "${ALL_MODULES[@]}"; do [[ "$a" == "$m" ]] && found=1; done
  [[ $found -eq 1 ]] || die "unknown module: $m (see --list)"
  [[ -r "$FORGE_DIR/modules/$m.sh" ]] || die "module file missing: modules/$m.sh"
done
REQUESTED=()
for a in "${ALL_MODULES[@]}"; do
  for m in "${WANTED[@]}"; do
    if [[ "$m" == "$a" ]]; then REQUESTED+=("$a"); break; fi
  done
done
[[ ${#REQUESTED[@]} -gt 0 ]] || die "no modules selected (set MODULES or use -m)"

log "plan: ${REQUESTED[*]}"
[[ "$DRY_RUN" == "1" ]] && warn "DRY RUN: no changes will be made"

# Debian/Ubuntu is the primary target; warn on others
if ! is_debian_family; then
  warn "non-Debian system: package names/modules are best-effort"
fi

if [[ "$DRY_RUN" != "1" ]]; then
  confirm "Proceed?" || die "aborted"
fi

LOG_FILE="/var/log/serverforge.log"
if [[ "$DRY_RUN" != "1" ]]; then
  # one run at a time: two runs editing the same files would trip over each other
  if have flock; then
    exec 9>"/run/serverforge.lock"
    flock -n 9 || die "another serverforge run is in progress"
  fi
  mkdir -p "$STATE_DIR"
  # the log is root-only: it records what was configured, and nothing in it is meant for other users
  ( umask 077; touch "$LOG_FILE" ); chmod 600 "$LOG_FILE"
  exec > >(tee -a "$LOG_FILE") 2>&1
fi

FAILED=()
SUMMARY=()
for m in "${REQUESTED[@]}"; do
  CURRENT_MODULE="$m"; export CURRENT_MODULE
  log "---- start ----"
  started=$SECONDS
  run_module "$m"
  took=$((SECONDS - started))
  if [[ $MODULE_RC -eq 0 ]]; then
    ok "done (${took}s)"
    SUMMARY+=("$(printf '  %-10s ok      %4ss' "$m" "$took")")
  else
    warn "module failed (exit $MODULE_RC); the rest of the run continues"
    FAILED+=("$m")
    SUMMARY+=("$(printf '  %-10s FAILED  %4ss' "$m" "$took")")
  fi
done
CURRENT_MODULE="forge"

if [[ "$DRY_RUN" != "1" ]]; then
  STEPS_OUT="$(collect_steps "${REQUESTED[@]}")"
  if [[ -n "$STEPS_OUT" ]]; then
    echo
    echo "=================== MANUAL STEPS: what could not be automated ==================="
    printf '%s\n' "$STEPS_OUT"
    echo "Show these again any time with:  sudo $0 --steps"
    echo "==================================================================================="
    collect_steps "${ALL_MODULES[@]}" >"$STATE_DIR/NEXT-STEPS.txt" 2>/dev/null || true
  fi
fi

echo
printf '%s\n' "${SUMMARY[@]}"
if [[ ${#FAILED[@]} -gt 0 ]]; then
  warn "finished with failures: ${FAILED[*]} (details above and in $LOG_FILE)"
  exit 1
fi
if [[ "$DRY_RUN" == "1" ]]; then ok "dry run finished: nothing was changed"; else ok "all modules completed. Log: $LOG_FILE"; fi
if [[ -f /var/run/reboot-required ]]; then
  warn "a reboot is required"
fi
