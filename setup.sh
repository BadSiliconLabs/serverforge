#!/usr/bin/env bash
# serverforge - modular, idempotent Linux server setup.
# Usage: sudo ./setup.sh [options]
set -Eeuo pipefail

SERVERFORGE_VERSION="1.11.1"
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
ALL_MODULES=(base user ssh ssh2fa firewall links fail2ban crowdsec updates sysctl anvil notify ddns raid pool ups gpu docker dockerui vpn nas caddy medialib media medialink iptv cloud photos apps dashboard sso dns plugins gateway cftunnel backup)

# ---------- add-ons: modules that live outside modules/ ----------
# addons/<name>/ here (shipped with serverforge) and /etc/serverforge/addons/<name>/ (your own): each has
# module.sh (module_<name>, like any module), addon.json (its panel in the app) and actions/ (what the
# panel's buttons run, through the gateway). They run after the built-in modules and before backup.
ADDON_DIRS=("$FORGE_DIR/addons" "${SF_ADDONS_DIR:-/etc/serverforge/addons}")
declare -A MODULE_FILE=()
# addon_trusted DIR : your own add-ons run as root, so they must be root's and not writable by anyone else
addon_trusted() {
  local p o
  for p in "$1" "$1/module.sh"; do
    [[ -e "$p" && ! -L "$p" ]] || return 1
    o="$(stat -c %u "$p")"
    [[ "$o" == 0 || "$o" == "$(id -u)" ]] || return 1
    (( (8#$(stat -c %a "$p") & 8#022) == 0 )) || return 1
  done
}
load_addons() {
  local d a name known=" ${ALL_MODULES[*]} " added=()
  for d in "${ADDON_DIRS[@]}"; do
    [[ -d "$d" ]] || continue
    for a in "$d"/*/; do
      a="${a%/}"; name="${a##*/}"
      [[ -f "$a/module.sh" ]] || continue
      if [[ ! "$name" =~ ^[a-z][a-z0-9]{1,23}$ ]]; then warn "add-on $a skipped: its name must be 2-24 lower-case letters and digits"; continue; fi
      if [[ "$known" == *" $name "* ]]; then warn "add-on $a skipped: there is already a module called $name"; continue; fi
      if [[ "$d" != "$FORGE_DIR/addons" ]] && ! addon_trusted "$a"; then
        warn "add-on $a skipped: it runs as root, so it must belong to root and not be writable by others"; continue
      fi
      MODULE_FILE[$name]="$a/module.sh"; known+="$name "; added+=("$name")
    done
  done
  if ((${#added[@]})); then
    [[ "${ALL_MODULES[-1]}" == backup ]] || die "internal: backup must be the last module"
    ALL_MODULES=("${ALL_MODULES[@]:0:${#ALL_MODULES[@]}-1}" "${added[@]}" backup)
  fi
}
# module_file NAME : the file that defines module_NAME
module_file() { printf '%s' "${MODULE_FILE[$1]:-$FORGE_DIR/modules/$1.sh}"; }
is_addon() { [[ -n "${MODULE_FILE[$1]:-}" ]]; }
load_addons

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
    desc="$(sed -n '2s/^# *[a-z0-9]*: *//p' "$(module_file "$m")")"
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
    exec 3>&-   # ... nor the --json report channel (a daemon holding it would keep an agent waiting)
    # shellcheck disable=SC2154  # rc is assigned inside the trap string itself
    trap 'rc=$?; warn "failed (exit $rc) at ${BASH_SOURCE[0]##*/}:$LINENO: $BASH_COMMAND"' ERR
    # shellcheck disable=SC1090
    . "$(module_file "$m")"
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
TEMPLATE=""
SHOW_STEPS=0
WIZARD=0
JSON=0
SHOW_VERSION=0
SHOW_STATUS=0
SHOW_DRIFT=0
REMOVE_MOD=""
REBUILD_REPO=""

# ---------- --json: one machine-readable document on stdout, for scripts and AI agents ----------
# json_str STRING : a JSON string literal
json_str() {
  local s="$1"
  s="${s//\\/\\\\}"; s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"; s="${s//$'\r'/\\r}"; s="${s//$'\t'/\\t}"
  s="$(printf '%s' "$s" | tr -d '\000-\010\013\014\016-\037')"   # other control characters (colours)
  printf '"%s"' "$s"
}
# json_list ITEM... : a JSON array of strings
json_list() {
  local out="" i
  for i in "$@"; do out+="${out:+,}$(json_str "$i")"; done
  printf '[%s]' "$out"
}
json_bool() { if [[ "$1" == 1 ]]; then printf true; else printf false; fi; }

# json_steps MODULE... : the recorded manual steps of those modules, as [{"module":..,"text":..}]
json_steps() {
  local m f out=""
  for m in "$@"; do
    f="$STEPS_DIR/$m.txt"
    [[ -s "$f" ]] && out+="${out:+,}{\"module\":$(json_str "$m"),\"text\":$(json_str "$(cat "$f")")}"
  done
  printf '[%s]' "$out"
}

# json_modules : every module with its description and the settings it reads (with their defaults)
json_modules() {
  local m f desc out="" settings key def seen
  for m in "${ALL_MODULES[@]}"; do
    f="$(module_file "$m")"
    desc="$(sed -n '2s/^# *[a-z0-9]*: *//p' "$f")"
    settings="" seen=" "
    while read -r key def; do
      [[ "$seen" == *" $key "* ]] && continue
      seen+="$key "
      def="${def#\"}"; def="${def%\"}"
      settings+="${settings:+,}{\"name\":$(json_str "$key"),\"default\":$(json_str "$def")}"
    done < <(sed -n 's/^[[:space:]]*cfg \([A-Z_][A-Z0-9_]*\) \(.*\)$/\1 \2/p' "$f")
    out+="${out:+,}{\"name\":$(json_str "$m"),\"description\":$(json_str "$desc")"
    out+=",\"baseline\":$(json_bool "$([[ ",$BASELINE," == *",$m,"* ]] && echo 1)")"
    out+=",\"destructive\":$(json_bool "$([[ "$m" == raid ]] && echo 1)")"
    out+=",\"settings\":[$settings]}"
  done
  printf '[%s]' "$out"
}
BASELINE="base,user,ssh,firewall,fail2ban,updates,sysctl,anvil"

# json_mod_extra STATUS : extra fields for the module that just ran, from its captured output in
# $modlog: in a dry run the changes it would make, after a failure the last lines it printed
json_mod_extra() {
  [[ -n "${modlog:-}" && -f "$modlog" ]] || return 0
  local lines=() l
  if [[ "$DRY_RUN" == 1 ]]; then
    while IFS= read -r l; do lines+=("$l"); done < <(sed -n 's/^\[dry-run\] //p' "$modlog" | head -n 300)
    printf ',"changes":%s' "$(json_list "${lines[@]}")"
  fi
  if [[ "$1" == failed ]]; then
    while IFS= read -r l; do lines+=("$l"); done < <(tail -n 25 "$modlog")
    printf ',"output_tail":%s' "$(json_list "${lines[@]}")"
  fi
  rm -f "$modlog" "$modlog.rc"
  return 0
}

usage() {
  cat <<EOF
serverforge $SERVERFORGE_VERSION - modular, idempotent Linux server setup
by BadSiliconLabs (https://github.com/BadSiliconLabs/serverforge), AGPL-3.0-or-later (see LICENSE, NOTICE)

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
  -t, --template NAME   print a ready config for a common setup, to start from (list: the templates)
  -s, --steps           show the manual steps still pending from earlier runs
  -S, --status          how the server is doing: system, health problems, connections, containers, steps
  -D, --drift           managed files changed or removed since serverforge wrote them (exit 1 if any)
      --rebuild REPO    a new machine from a dead one's backups: restores its settings, passwords, keys and
                        app data from the restic repository REPO, and its config; then stops (dry run next)
  -R, --remove MODULE   take a module out: stop its services and containers, delete the files it wrote
                        (backed up first). Data, secrets and packages stay. Use -n first.
  -V, --version         print the version
  -j, --json            machine-readable: one JSON document on stdout, the log on stderr
                        (for scripts and AI agents; a run needs -n or -y, see AGENTS.md)
  -h, --help            this help

Modules always run in dependency order (see --list), whatever order you give them in.

Examples:
  sudo ./setup.sh --wizard
  sudo ./setup.sh -c config.env -n
  sudo ./setup.sh -c config.env
  sudo ./setup.sh -m base,docker,caddy -y
  sudo ./setup.sh -c config.env -n --json     (what an AI agent runs first)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -c|--config)  CONFIG_FILE="${2:?missing file}"; shift 2 ;;
    -m|--modules) MODULES_ARG="${2:?missing list}"; shift 2 ;;
    -a|--all-safe) MODULES_ARG="$BASELINE"; shift ;;
    -n|--dry-run) DRY_RUN=1; shift ;;
    -y|--yes)     ASSUME_YES=1; shift ;;
    -l|--list)    LIST_ONLY=1; shift ;;
    -t|--template) TEMPLATE="${2:-list}"; shift; [[ $# -gt 0 ]] && shift ;;
    -s|--steps)   SHOW_STEPS=1; shift ;;
    -S|--status)  SHOW_STATUS=1; shift ;;
    -D|--drift)   SHOW_DRIFT=1; shift ;;
    -R|--remove)  REMOVE_MOD="${2:?missing module}"; shift 2 ;;
    --rebuild)    REBUILD_REPO="${2:?missing repository}"; shift 2 ;;
    -w|--wizard|-i|--interactive) WIZARD=1; shift ;;
    -V|--version) SHOW_VERSION=1; shift ;;
    -j|--json)    JSON=1; shift ;;
    -h|--help)    usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage; exit 2 ;;
  esac
done
export DRY_RUN ASSUME_YES

# --template NAME: a ready config to start from (templates/NAME.env); list (or a name that is not one): them all
if [[ -n "${TEMPLATE:-}" ]]; then
  tdir="$FORGE_DIR/templates"
  if [[ "$TEMPLATE" =~ ^[a-z0-9-]+$ && -f "$tdir/$TEMPLATE.env" ]]; then cat "$tdir/$TEMPLATE.env"; exit 0; fi
  if [[ $JSON -eq 1 ]]; then
    printf '{"serverforge":"%s","templates":[%s]}\n' "$SERVERFORGE_VERSION" "$(for f in "$tdir"/*.env; do
      printf '{"name":%s,"description":%s},' "$(json_str "$(basename "$f" .env)")" "$(json_str "$(sed -n '2s/^# //p' "$f")")"; done | sed 's/,$//')"
  else
    echo "Templates (./setup.sh --template NAME > config.env):"
    for f in "$tdir"/*.env; do printf '  %-13s %s\n' "$(basename "$f" .env)" "$(sed -n '2s/^# //p' "$f")"; done
  fi
  [[ "$TEMPLATE" == list ]] && exit 0 || exit 2
fi

if [[ $JSON -eq 1 ]]; then
  # fd 3 = the real stdout, for the JSON document only; everything people read goes to stderr
  exec 3>&1 1>&2
  C_RED="" C_GRN="" C_YEL="" C_BLU="" C_DIM="" C_BOLD="" C_RST=""
  JSON_DONE=0
  # a run that stops early (bad config, unknown module, a refusal) still answers in JSON
  trap 'rc=$?; rm -f "${SF_PLAIN_CONFIG:-}"; if [[ $JSON_DONE -eq 0 ]]; then printf "{\"serverforge\":%s,\"ok\":false,\"exit_code\":%d,\"error\":%s}\n" "$(json_str "$SERVERFORGE_VERSION")" "$rc" "$(json_str "${SF_ERROR:-exited before the run started (see stderr)}")" >&3; fi' EXIT
  json_out() { JSON_DONE=1; printf '%s\n' "$1" >&3; }
fi

if [[ $SHOW_VERSION -eq 1 ]]; then
  if [[ $JSON -eq 1 ]]; then json_out "{\"serverforge\":$(json_str "$SERVERFORGE_VERSION")}"; else echo "serverforge $SERVERFORGE_VERSION"; fi
  exit 0
fi

if [[ $SHOW_STEPS -eq 1 ]]; then
  if [[ $JSON -eq 1 ]]; then json_out "{\"serverforge\":$(json_str "$SERVERFORGE_VERSION"),\"manual_steps\":$(json_steps "${ALL_MODULES[@]}")}"; exit 0; fi
  out="$(collect_steps "${ALL_MODULES[@]}")"
  if [[ -n "$out" ]]; then printf '%s\n' "$out"; else echo "No manual steps pending."; fi
  exit 0
fi

# ---------- --status: one look at the whole server, from the tools the modules installed ----------
if [[ $SHOW_STATUS -eq 1 ]]; then
  host="$(hostname 2>/dev/null || echo server)"
  os="$( (. /etc/os-release 2>/dev/null; printf '%s' "${PRETTY_NAME:-unknown}") )"
  health="" health_rc=0 links_out="" containers="" pending=()
  # both exit non-zero when something is wrong: that is what --status is for, not a reason to stop (errexit)
  if have sf-health; then health="$(sf-health --status 2>/dev/null)" && health_rc=0 || health_rc=$?; fi
  if have sf-links && [[ -r /etc/serverforge/links/links.env ]]; then links_out="$(sf-links status 2>/dev/null)" || true; fi
  # containers: name, status, version (the image's OCI label, else its tag), and whether a newer image
  # for the same tag is already downloaded (sf-image-updates pulls them weekly; nothing is fetched here)
  if have docker; then
    declare -A img_id=()
    while IFS=$'\t' read -r cn cs; do
      [[ -n "$cn" ]] || continue
      IFS=$'\t' read -r ref running ver < <(timeout 10 docker inspect -f '{{.Config.Image}}{{"\t"}}{{.Image}}{{"\t"}}{{index .Config.Labels "org.opencontainers.image.version"}}' "$cn" 2>/dev/null) || true
      [[ -n "${ver:-}" ]] || { ver="${ref##*/}"; [[ "$ver" == *:* ]] && ver="${ver##*:}" || ver="latest"; }
      upd=0
      if [[ -n "${ref:-}" ]]; then
        # an image name that no longer resolves (pruned, or its tag moved): no update known, and no reason to stop
        [[ -n "${img_id[$ref]+x}" ]] || img_id[$ref]="$(timeout 10 docker image inspect -f '{{.Id}}' "$ref" 2>/dev/null)" || img_id[$ref]=""
        [[ -n "${img_id[$ref]}" && -n "${running:-}" && "${img_id[$ref]}" != "$running" ]] && upd=1
      fi
      containers+="$cn"$'\t'"$cs"$'\t'"$ver"$'\t'"$upd"$'\t'"${ref:-}"$'\n'
      ref="" running="" ver=""
    done < <(timeout 10 docker ps -a --format '{{.Names}}\t{{.Status}}' 2>/dev/null | sort)
    containers="${containers%$'\n'}"
  fi
  for m in "${ALL_MODULES[@]}"; do [[ -s "$STEPS_DIR/$m.txt" ]] && pending+=("$m"); done
  last_run="$(stat -c %y /var/log/serverforge.log 2>/dev/null | cut -c1-16)" || last_run=""
  if [[ $JSON -eq 1 ]]; then
    problems=(); if [[ $health_rc -ne 0 ]]; then mapfile -t problems <<<"$health"; fi
    clist=""
    while IFS=$'\t' read -r cn cs cv cu cr; do [[ -n "$cn" ]] && clist+="${clist:+,}{\"name\":$(json_str "$cn"),\"status\":$(json_str "$cs"),\"healthy\":$(json_bool "$([[ "$cs" == Up* && "$cs" != *unhealthy* ]] && echo 1)"),\"image\":$(json_str "$cr"),\"version\":$(json_str "$cv"),\"update_ready\":$(json_bool "$cu")}"; done <<<"$containers"
    json_out "{\"serverforge\":$(json_str "$SERVERFORGE_VERSION"),\"host\":$(json_str "$host"),\"os\":$(json_str "$os"),\
\"health\":{\"checked\":$(json_bool "$(have sf-health && echo 1)"),\"ok\":$(json_bool "$((health_rc == 0 ? 1 : 0))"),\"problems\":$(json_list "${problems[@]}")},\
\"links\":$(json_str "$links_out"),\"containers\":[$clist],\"pending_steps\":$(json_list "${pending[@]}"),\
\"last_run\":$( [[ -n "$last_run" ]] && json_str "$last_run" || echo null)}"
    exit 0
  fi
  echo "serverforge $SERVERFORGE_VERSION on $host ($os)${last_run:+, last run $last_run}"
  if have anvil; then echo; anvil --plain | sed -n '2,$p'; fi
  echo; echo "== Health"
  if have sf-health; then [[ $health_rc -eq 0 ]] && echo "all good" || printf '%s\n' "$health"; else echo "(add the notify module for health checks)"; fi
  if [[ -n "$links_out" ]]; then echo; echo "== Connections"; printf '%s\n' "$links_out"; fi
  if [[ -n "$containers" ]]; then
    echo; echo "== Containers"
    rows="$(while IFS=$'\t' read -r cn cs cv cu _; do printf '%s\t%s\t%s\t%s\n' "$cn" "$cs" "$cv" "$([[ "$cu" == 1 ]] && echo "update ready")"; done <<<"$containers")"
    printf '%s\n' "$rows" | column -t -s $'\t' 2>/dev/null || printf '%s\n' "$rows"
    n_upd="$(awk -F'\t' '$4 == 1' <<<"$containers" | wc -l)"   # the update column (a version may be "1" too)
    [[ "$n_upd" -eq 0 ]] || echo "($n_upd newer image(s) already downloaded: re-run the app's module, e.g. sudo $0 -m media, to switch)"
  fi
  echo; echo "== Manual steps"
  if [[ ${#pending[@]} -gt 0 ]]; then echo "pending for: ${pending[*]}  (sudo $0 --steps)"; else echo "none pending"; fi
  exit 0
fi

# ---------- --rebuild REPO: settings, keys and app data back from the backups, before any module runs ----------
if [[ -n "$REBUILD_REPO" ]]; then
  [[ $JSON -eq 0 ]] || die "--rebuild asks for the backup password: run it without --json (or set RESTIC_PASSWORD_FILE and still without --json)"
  detect_os
  # shellcheck source=lib/rebuild.sh
  . "$FORGE_DIR/lib/rebuild.sh"
  rebuild_main "$REBUILD_REPO"
  exit $?
fi

# ---------- --remove MODULE: undo what a module set up, from the files it is recorded to have written ----------
if [[ -n "$REMOVE_MOD" ]]; then
  m="$REMOVE_MOD" manifest="$STATE_DIR/managed.tsv"
  found=0; for a in "${ALL_MODULES[@]}"; do [[ "$a" == "$m" ]] && found=1; done
  [[ $found -eq 1 ]] || die "unknown module: $m (see --list)"
  # only modules whose whole footprint is known: their recorded files, plus a remove_<module> hook in the
  # module where something else needs undoing. The rest reach into package configs (Samba, Caddy, SSH),
  # the network or the other modules.
  is_addon "$m" && m_kind=addon || m_kind="$m"   # an add-on's footprint: its recorded files and its remove_<name>
  case "$m_kind" in
    addon|media|medialink|medialib|iptv|cloud|photos|apps|dashboard|dns|sso|dockerui|ddns|notify|backup|crowdsec|cftunnel|gateway|plugins) ;;
    base|user|ssh|ssh2fa|firewall|links|raid|pool)
      die "$m cannot be removed with --remove: it would leave the machine unreachable or touch disks. Change its settings in the config instead." ;;
    *) die "$m cannot be removed with --remove yet: it changes package or system settings that serverforge does not record. Turn it off in the config, or undo it by hand." ;;
  esac
  [[ $JSON -eq 1 || "$DRY_RUN" == 1 || "${ASSUME_YES:-0}" == 1 || -t 0 ]] || die "--remove needs -n (show what would happen) or -y"
  [[ "$DRY_RUN" == 1 || -n "${SF_TEST_NOROOT:-}" ]] || require_root
  [[ $JSON -eq 0 ]] || [[ "$DRY_RUN" == 1 || "${ASSUME_YES:-0}" == 1 ]] || die "--json needs -n (dry run: change nothing) or -y (make the changes, no prompts)"
  # the config's module list, only to warn when it would set the module up again
  cf="$CONFIG_FILE"; [[ -z "$cf" && -r "$FORGE_DIR/config.env" ]] && cf="$FORGE_DIR/config.env"
  cfg_mods=""
  if [[ -n "$cf" && -r "$cf" ]]; then
    # shellcheck disable=SC1090
    cfg_mods="$( set +u; . "$cf" >/dev/null 2>&1; printf '%s' "${MODULES:-}" )"
  fi
  mapfile -t files < <(awk -F'\t' -v m="$m" '$3 == m { print $1 }' "$manifest" 2>/dev/null)
  if [[ ${#files[@]} -eq 0 ]]; then
    msg="nothing recorded for $m: either it never ran, or it last ran before 1.7.0 (run it once with this version, then remove it)"
    if [[ $JSON -eq 1 ]]; then json_out "{\"serverforge\":$(json_str "$SERVERFORGE_VERSION"),\"ok\":true,\"module\":$(json_str "$m"),\"dry_run\":$(json_bool "$DRY_RUN"),\"stopped\":[],\"removed\":[],\"note\":$(json_str "$msg")}"; else echo "$msg"; fi
    exit 0
  fi
  units=() composes=() caddy=0 f=""
  for f in "${files[@]}"; do
    case "$f" in
      */systemd/system/*.service|*/systemd/system/*.timer|*/systemd/system/*.path) units+=("${f##*/}") ;;
      */compose.yaml) composes+=("$f") ;;
      */caddy/conf.d/*.caddy) caddy=1 ;;
    esac
  done
  if [[ "$DRY_RUN" != 1 && $JSON -eq 0 && "${ASSUME_YES:-0}" != 1 ]]; then
    printf 'Removing %s: %d unit(s), %d compose project(s), %d file(s). Data, secrets and packages stay.\n' "$m" "${#units[@]}" "${#composes[@]}" "${#files[@]}"
    confirm "Go ahead?" || die "aborted"
  fi
  CURRENT_MODULE="$m"
  # the module's own undo for what is not in its files (firewall rules, package services)
  # shellcheck disable=SC1090
  . "$(module_file "$m")"
  if declare -F "remove_$m" >/dev/null; then "remove_$m" || warn "remove_$m reported a problem (see above)"; fi
  # timers and path units first, so nothing starts again what is being stopped
  for u in $(printf '%s\n' "${units[@]}" | awk -F. '{ print ($NF == "service" ? 1 : 0) "\t" $0 }' | sort | cut -f2); do run systemctl disable --now "$u" || true; done
  for f in "${composes[@]}"; do [[ -f "$f" ]] && { run docker compose -f "$f" down --remove-orphans || warn "could not stop the containers of $f"; }; done
  removed=()
  for f in "${files[@]}"; do
    [[ -e "$f" ]] || continue
    backup_file "$f"; run rm -f "$f"; removed+=("$f")
  done
  if [[ "$DRY_RUN" != 1 ]]; then
    systemctl daemon-reload 2>/dev/null || true
    [[ $caddy -eq 1 ]] && { svc_reload caddy || true; }
    ( umask 077; awk -F'\t' -v m="$m" '$3 != m' "$manifest" >"$manifest.tmp" && mv -f "$manifest.tmp" "$manifest" )
    rm -f "$STEPS_DIR/$m.txt"
  fi
  still=""; [[ ",${cfg_mods// /}," == *",$m,"* ]] && still="$m is still in MODULES of $cf: take it out, or the next run sets it up again"
  if [[ $JSON -eq 1 ]]; then
    json_out "{\"serverforge\":$(json_str "$SERVERFORGE_VERSION"),\"ok\":true,\"module\":$(json_str "$m"),\"dry_run\":$(json_bool "$DRY_RUN"),\"stopped\":$(json_list "${units[@]}" "${composes[@]}"),\"removed\":$(json_list "${removed[@]}"),\"note\":$(json_str "${still:-data, generated secrets and packages were kept}")}"
  else
    [[ "$DRY_RUN" == 1 ]] && ok "dry run: the above is what --remove $m would do" || ok "$m removed (${#removed[@]} files; backups in $BACKUP_DIR). Its data, generated secrets and packages were kept."
    [[ -n "$still" ]] && warn "$still"
  fi
  exit 0
fi

# ---------- --drift: files serverforge wrote that are no longer what it wrote ----------
if [[ $SHOW_DRIFT -eq 1 ]]; then
  manifest="$STATE_DIR/managed.tsv" tracked=0 flist="" drifted=0
  [[ -r "$manifest" || ! -e "$manifest" ]] || die "cannot read $manifest (run as root: sudo $0 --drift)"
  while IFS=$'\t' read -r p sum mod _; do
    [[ -n "$p" ]] || continue
    tracked=$((tracked + 1)) state=""
    if [[ ! -e "$p" ]]; then state=missing
    elif [[ ! -r "$p" ]]; then state=unreadable
    else now="$(sha256sum <"$p")"; [[ "${now%% *}" == "$sum" ]] || state=edited
    fi
    [[ -n "$state" ]] || continue
    drifted=$((drifted + 1))
    flist+="${flist:+,}{\"path\":$(json_str "$p"),\"module\":$(json_str "$mod"),\"state\":\"$state\"}"
    [[ $JSON -eq 1 ]] || printf '  %-8s %-10s %s\n' "$state" "$mod" "$p"
  done < <(cat "$manifest" 2>/dev/null)
  if [[ $JSON -eq 1 ]]; then
    json_out "{\"serverforge\":$(json_str "$SERVERFORGE_VERSION"),\"ok\":$(json_bool "$((drifted == 0 ? 1 : 0))"),\"tracked\":$tracked,\"files\":[$flist]}"
  elif [[ $tracked -eq 0 ]]; then echo "no managed files recorded yet (they are recorded by real runs from this version on)"
  elif [[ $drifted -eq 0 ]]; then echo "no drift: all $tracked managed files are as serverforge wrote them"
  else
    echo "$drifted of $tracked managed files changed since serverforge wrote them."
    echo "The next run puts them back (the current ones are backed up in $BACKUP_DIR first)."
    echo "To keep a change, make it in config.env (or in the files serverforge never rewrites, see AGENTS.md)."
  fi
  [[ $drifted -eq 0 ]] && exit 0 || exit 1
fi

if [[ $LIST_ONLY -eq 1 ]]; then
  if [[ $JSON -eq 1 ]]; then json_out "{\"serverforge\":$(json_str "$SERVERFORGE_VERSION"),\"modules\":$(json_modules)}"; exit 0; fi
  list_modules
  exit 0
fi

if [[ $JSON -eq 1 ]]; then
  [[ $WIZARD -eq 0 ]] || die "--json cannot drive the wizard (it asks a person questions): write config.env yourself (see config.example.env)"
  # an agent must say what it wants: look (-n) or act (-y). Never a prompt it cannot answer.
  [[ "$DRY_RUN" == 1 || "${ASSUME_YES:-0}" == 1 ]] || die "--json needs -n (dry run: change nothing) or -y (make the changes, no prompts)"
  NONINTERACTIVE=1; export NONINTERACTIVE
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
# an encrypted config (age): decrypted into memory (/dev/shm, 0600) for this run only, removed at the end
CONFIG_SHOWN="$CONFIG_FILE"
if [[ -n "$CONFIG_FILE" ]] && { [[ "$CONFIG_FILE" == *.age ]] || grep -q '^age-encryption.org/v1' < <(head -c 21 "$CONFIG_FILE" 2>/dev/null); }; then
  decrypt_config "$CONFIG_FILE"
fi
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
cfg MODULES "$BASELINE"
cfg TIMEZONE "UTC"
cfg LOCALE "en_US.UTF-8"
cfg ADMIN_USER "admin"
cfg SSH_PORT "22"
cfg MEDIA_ROOT "/srv/media"
cfg MEDIA_CONFIG_ROOT "/srv/appdata"
cfg MEDIA_SERVICES "jellyfin,sonarr,radarr,prowlarr,qbittorrent,sabnzbd"

# what the config sets up overall (modules that describe the whole server, like dns naming the apps,
# need it even when -m runs only some modules)
export SF_CONFIG_MODULES="$MODULES"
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
  [[ -r "$(module_file "$m")" ]] || die "module file missing: $(module_file "$m")"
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
  SF_MANIFEST="$STATE_DIR/managed.tsv"; SF_RUN_ID="$(date +%s).$$"; export SF_MANIFEST SF_RUN_ID
  # the config this server runs with, kept with its settings (and so in the backups): --rebuild uses it
  [[ -z "$CONFIG_FILE" ]] || keep_config_copy "$CONFIG_FILE" "${SF_CONFIG_COPY:-/etc/serverforge/config.env}"
  # the log is root-only: it records what was configured, and nothing in it is meant for other users
  ( umask 077; touch "$LOG_FILE" ); chmod 600 "$LOG_FILE"
  exec > >(tee -a "$LOG_FILE" 3>&-) 2>&1
fi

FAILED=()
SUMMARY=()
MOD_JSON=""
for m in "${REQUESTED[@]}"; do
  CURRENT_MODULE="$m"; export CURRENT_MODULE
  log "---- start ----"
  started=$SECONDS
  if [[ $JSON -eq 1 ]]; then
    # keep a copy of what the module printed: the dry-run changes, or the end of a failure
    modlog="$(mktemp)"
    { run_module "$m"; echo "$MODULE_RC" >"$modlog.rc"; } 2>&1 | tee "$modlog"
    MODULE_RC="$(cat "$modlog.rc" 2>/dev/null || echo 1)"
  else
    run_module "$m"
  fi
  took=$((SECONDS - started))
  if [[ $MODULE_RC -eq 0 ]]; then
    [[ "$DRY_RUN" == 1 ]] || sf_manifest_prune "$m"
    ok "done (${took}s)"
    SUMMARY+=("$(printf '  %-10s ok      %4ss' "$m" "$took")")
    MOD_JSON+="${MOD_JSON:+,}{\"name\":$(json_str "$m"),\"status\":\"ok\",\"seconds\":$took$(json_mod_extra ok)}"
  else
    warn "module failed (exit $MODULE_RC); the rest of the run continues"
    FAILED+=("$m")
    SUMMARY+=("$(printf '  %-10s FAILED  %4ss' "$m" "$took")")
    MOD_JSON+="${MOD_JSON:+,}{\"name\":$(json_str "$m"),\"status\":\"failed\",\"exit\":$MODULE_RC,\"seconds\":$took$(json_mod_extra failed)}"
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
if [[ $JSON -eq 1 ]]; then
  reboot=0; [[ -f /var/run/reboot-required ]] && reboot=1
  rc=0; [[ ${#FAILED[@]} -gt 0 ]] && rc=1
  steps="[]"; [[ "$DRY_RUN" == 1 ]] || steps="$(json_steps "${REQUESTED[@]}")"
  json_out "{\"serverforge\":$(json_str "$SERVERFORGE_VERSION"),\"ok\":$(json_bool "$((1 - rc))"),\"exit_code\":$rc,\
\"dry_run\":$(json_bool "$DRY_RUN"),\"config\":$(json_str "${CONFIG_SHOWN:-$CONFIG_FILE}"),\
\"os\":{\"id\":$(json_str "$OS_ID"),\"version\":$(json_str "$OS_VERSION"),\"package_manager\":$(json_str "$PKG")},\
\"plan\":$(json_list "${REQUESTED[@]}"),\"modules\":[$MOD_JSON],\"failed\":$(json_list "${FAILED[@]}"),\
\"manual_steps\":$steps,\"reboot_required\":$(json_bool "$reboot"),\
\"log\":$( [[ "$DRY_RUN" == 1 ]] && echo null || json_str "$LOG_FILE")}"
fi
if [[ ${#FAILED[@]} -gt 0 ]]; then
  warn "finished with failures: ${FAILED[*]} (details above and in $LOG_FILE)"
  exit 1
fi
if [[ "$DRY_RUN" == "1" ]]; then ok "dry run finished: nothing was changed"; else ok "all modules completed. Log: $LOG_FILE"; fi
if [[ -f /var/run/reboot-required ]]; then
  warn "a reboot is required"
fi
