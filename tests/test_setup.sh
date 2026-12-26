#!/usr/bin/env bash
# setup.sh itself: a command failing inside a module must stop that module and mark it FAILED
# (errexit really in force), dependency ordering, de-duplication, --list/--version, and a dry run
# of every module end to end.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
export SF_ADDONS_DIR="$T/no-own-addons"   # only the shipped add-ons, whatever this machine has
trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }

# a private copy whose 'base' module fails half way, and whose 'user' module ends quietly
mkdir -p "$T/sf"; cp -a "$HERE/." "$T/sf/"
cat >"$T/sf/modules/base.sh" <<'EOF'
#!/usr/bin/env bash
# base: test double that fails half way
module_base() {
  echo "base: before the failing command"
  false
  echo "base: AFTER the failing command (must never print)"
}
EOF
cat >"$T/sf/modules/user.sh" <<'EOF'
#!/usr/bin/env bash
# user: test double that succeeds
module_user() {
  echo "user: ran"
  [[ 1 -eq 2 ]] && echo "never"   # a false test in the middle is fine
  return 0
}
EOF

echo "== a failing command inside a module"
set +e; "$T/sf/setup.sh" -n -m user,base >"$T/out" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && ok "run exits non-zero" || bad "run reported success"
grep -q "AFTER the failing command" "$T/out" && bad "module kept going after a failure" || ok "module stopped at the failing command"
grep -qE "failed \(exit 1\) at base\.sh:[0-9]+: false" "$T/out" && ok "error names the file, line and command" || { bad "no useful error message"; cat "$T/out"; }
grep -qE "^  base +FAILED" "$T/out" && grep -qE "^  user +ok" "$T/out" && ok "summary: base FAILED, user ok" || bad "summary"
grep -q "user: ran" "$T/out" && ok "other modules still run" || bad "other modules skipped"

echo "== ordering and duplicates"
"$T/sf/setup.sh" -n -m "backup, base,user,base" >"$T/out" 2>&1 || true
grep -q "plan: base user backup$" "$T/out" && ok "dependency order, duplicates removed" || { bad "plan: $(grep plan: "$T/out")"; }
set +e; "$HERE/setup.sh" -n -m base,nosuchmodule >"$T/out" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -q "unknown module: nosuchmodule" "$T/out" && ok "unknown module refused" || bad "unknown module accepted"
set +e; SSH_PORT=99999 "$HERE/setup.sh" -n -m base >"$T/out" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -q "SSH_PORT must be" "$T/out" && ok "invalid SSH_PORT refused up front" || bad "invalid SSH_PORT accepted"

echo "== --list / --version"
"$HERE/setup.sh" --list >"$T/list"
[[ "$(wc -l <"$T/list")" -eq 38 ]] && ok "38 modules listed (36 built in, two shipped add-ons)" || bad "module count $(wc -l <"$T/list")"
! grep -qE '^  [a-z0-9]+ +$' "$T/list" && ok "every module has a description" || bad "missing descriptions"
grep -qE '^serverforge [0-9]+\.[0-9]+\.[0-9]+$' <<<"$("$HERE/setup.sh" --version)" && ok "--version" || bad "--version"

echo "== dry run of every module (except raid, which needs real disks)"
cat >"$T/config.env" <<EOF
MODULES="base,user,ssh,firewall,links,fail2ban,updates,sysctl,anvil,notify,gpu,docker,dockerui,vpn,nas,caddy,medialib,media,medialink,iptv,cloud,photos,apps,dashboard,sso,dns,backup"
APPS="vaultwarden syncthing paperless"
DNS_DOMAIN="home.lan"
CLOUD_DOMAIN="cloud.example.com"
CLOUD_USERS="alice bob"
PHOTOS_USERS="mom@example.com"
ADMIN_USER="sftestadmin"
ADMIN_SSH_PUBKEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl test@example"
TIMEZONE="Europe/Rome"
WG_CLIENTS="phone"
DASH_LINKS="Router|http://192.168.1.1|gateway"
ANVIL_SUPPORT="help@example.com"
NOTIFY_NTFY_URL="https://ntfy.example/sf-test-topic"
EOF
chmod 600 "$T/config.env"
set +e; "$HERE/setup.sh" -n -c "$T/config.env" >"$T/out" 2>&1; rc=$?; set -e
if [[ $rc -eq 0 ]] && ! grep -q "FAILED" "$T/out"; then ok "all 27 modules dry-run cleanly"; else bad "dry run failed (rc=$rc)"; grep -E "FAILED|failed|ERROR" "$T/out" | head -20; fi
grep -q "DRY RUN: no changes will be made" "$T/out" && ok "dry run announced" || bad "dry run banner missing"
chmod 644 "$T/config.env"
"$HERE/setup.sh" -n -c "$T/config.env" -m base >"$T/out" 2>&1 || true
grep -q "readable by every user" "$T/out" && ok "warns about a world-readable config" || bad "no warning for a world-readable config"

echo "== --json (for scripts and AI agents)"
if command -v jq >/dev/null; then
  "$HERE/setup.sh" --list --json 2>/dev/null >"$T/list.json"
  [[ "$(jq '.modules | length' "$T/list.json")" -eq 38 ]] && ok "--list --json: 38 modules" || bad "--list --json"
  jq -e '.modules[] | select(.name == "raid") | .destructive == true' "$T/list.json" >/dev/null \
    && jq -e '.modules[] | select(.name == "ssh") | .baseline == true and (.settings | map(.name) | index("SSH_PORT") != null)' "$T/list.json" >/dev/null \
    && ok "modules say what they are and which settings they read" || bad "module metadata"
  "$HERE/setup.sh" -n -m base,anvil --json 2>"$T/err" >"$T/dry.json"; rc=$?
  jq -e . "$T/dry.json" >/dev/null && [[ "$(wc -l <"$T/dry.json")" -eq 1 ]] && ok "stdout is exactly one JSON document" || { bad "stdout is not one JSON document"; head -5 "$T/dry.json"; }
  grep -q "dry run finished" "$T/err" && ok "the human log goes to stderr" || bad "log not on stderr"
  jq -e '.ok and .dry_run and .plan == ["base","anvil"] and (.modules | map(.status) | unique) == ["ok"]' "$T/dry.json" >/dev/null && [[ $rc -eq 0 ]] \
    && ok "dry run: plan, statuses, ok" || bad "dry run report: $(cat "$T/dry.json")"
  jq -e '.modules[] | select(.name == "anvil") | .changes | index("would write /usr/local/bin/anvil") != null' "$T/dry.json" >/dev/null \
    && ok "dry run lists each module's changes" || bad "changes missing"
  set +e; "$T/sf/setup.sh" -n -m user,base --json 2>/dev/null >"$T/fail.json"; rc=$?; set -e
  jq -e '(.ok | not) and .exit_code == 1 and .failed == ["base"] and (.modules[] | select(.name == "base") | .output_tail | map(select(test("failed \\(exit 1\\) at base.sh"))) | length > 0)' "$T/fail.json" >/dev/null && [[ $rc -eq 1 ]] \
    && ok "a failing module: ok=false, failed=[base], with the end of its output" || bad "failure report: $(cat "$T/fail.json")"
  set +e; "$HERE/setup.sh" -m base --json 2>/dev/null >"$T/refuse.json"; rc=$?; set -e
  jq -e '(.ok | not) and (.error | test("needs -n"))' "$T/refuse.json" >/dev/null && [[ $rc -ne 0 ]] \
    && ok "refuses to run without -n or -y (an agent never meets a prompt)" || bad "no refusal: $(cat "$T/refuse.json")"
  set +e; "$HERE/setup.sh" -n -m nosuch --json 2>/dev/null >"$T/err.json"; set -e
  jq -e '.error == "unknown module: nosuch (see --list)"' "$T/err.json" >/dev/null && ok "early errors answer in JSON too" || bad "error report: $(cat "$T/err.json")"
  set +e; "$HERE/setup.sh" --wizard --json 2>/dev/null >"$T/wiz.json"; set -e
  jq -e '.error | test("wizard")' "$T/wiz.json" >/dev/null && ok "the wizard is refused in JSON mode" || bad "wizard in JSON mode"
  "$HERE/setup.sh" --status --json 2>/dev/null | jq -e '(.serverforge | type) == "string" and (.host | type) == "string" and (.health | has("ok")) and (.containers | type) == "array" and (.pending_steps | type) == "array"' >/dev/null \
    && ok "--status --json: host, health, containers, pending steps" || bad "--status --json: $("$HERE/setup.sh" --status --json 2>&1 | head -3)"
  "$HERE/setup.sh" --status >"$T/status.txt" 2>&1 && grep -q "^== Manual steps" "$T/status.txt" && ok "--status works even before the first run" || bad "--status: $(head -5 "$T/status.txt")"
  # the reports match their published schemas (schema/*.schema.json)
  sc() { python3 "$HERE/schema/check.py" "$HERE/schema/$1.schema.json"; }
  sc report <"$T/dry.json" && sc report <"$T/fail.json" && sc report <"$T/refuse.json" && sc report <"$T/err.json" && ok "run reports match schema/report.schema.json" || bad "a run report does not match its schema"
  "$HERE/setup.sh" --status --json 2>/dev/null | sc status && ok "--status --json matches schema/status.schema.json" || bad "status does not match its schema"
  # versions, and an update already downloaded (a stub docker: jellyfin runs an older image than its tag has now)
  mkdir -p "$T/dk"; cat >"$T/dk/docker" <<'EOS'
#!/bin/sh
case "$*" in
  "ps -a --format"*) printf 'media-jellyfin-1\tUp 2 hours\nmedia-sonarr-1\tUp 2 hours (healthy)\nold-thing-1\tExited (0) 3 days ago\n' ;;
  "inspect -f"*old-thing-1) printf 'gone/image:1\tsha256:x\t\n' ;;
  *"image inspect"*gone/image*) echo "Error: No such image: gone/image:1" >&2; exit 1 ;;
  "inspect -f"*media-jellyfin-1) printf 'lscr.io/linuxserver/jellyfin:latest\tsha256:old\t10.10.7\n' ;;
  "inspect -f"*media-sonarr-1) printf 'lscr.io/linuxserver/sonarr:4.0\tsha256:s1\t\n' ;;
  *"image inspect"*jellyfin*) echo sha256:new ;;
  *"image inspect"*sonarr*) echo sha256:s1 ;;
esac
EOS
  chmod +x "$T/dk/docker"
  PATH="$T/dk:$PATH" "$HERE/setup.sh" --status --json 2>/dev/null >"$T/st.json"
  jq -e '(.containers | map({name, version, update_ready})) == [{"name":"media-jellyfin-1","version":"10.10.7","update_ready":true},{"name":"media-sonarr-1","version":"4.0","update_ready":false},{"name":"old-thing-1","version":"1","update_ready":false}]' "$T/st.json" >/dev/null \
    && ok "--status: each app's version (label, else tag) and a newer image already downloaded" || bad "versions: $(jq -c .containers "$T/st.json")"
  sc status <"$T/st.json" && ok "with versions, still matches the schema" || bad "status schema (versions)"
  jq -e '.containers | map(select(.name == "old-thing-1")) | .[0].update_ready == false' "$T/st.json" >/dev/null \
    && ok "--status: a container whose image name no longer resolves (no update known; not a reason to stop)" || bad "unresolved image: $(head -c 300 "$T/st.json")"
  PATH="$T/dk:$PATH" "$HERE/setup.sh" --status 2>/dev/null >"$T/st.txt"
  grep -q 'media-jellyfin-1 .*10.10.7 .*update ready' "$T/st.txt" && grep -q '1 newer image(s) already downloaded' "$T/st.txt" && ok "--status text: version column, update ready" || bad "status text: $(cat "$T/st.txt")"
  # a problem: sf-health exits 1 and prints it; --status must still answer (it is the time it is needed)
  mkdir -p "$T/hl"; printf '#!/bin/sh\necho "disk / is 96%% full (/dev/vda1)"\nexit 1\n' >"$T/hl/sf-health"; chmod +x "$T/hl/sf-health"
  set +e; PATH="$T/hl:$T/dk:$PATH" "$HERE/setup.sh" --status --json 2>/dev/null >"$T/sth.json"; set -e
  jq -e '(.health.ok | not) and (.health.problems | index("disk / is 96% full (/dev/vda1)")) and (.containers | length) > 0' "$T/sth.json" >/dev/null \
    && ok "--status with a health problem: answers, with the problem and the containers (not cut short)" || bad "status with a problem: $(head -c 300 "$T/sth.json")"
  printf '%s' '{"serverforge":"1","ok":"yes","exit_code":0}' | sc report 2>/dev/null && bad "the checker accepts a wrong type" || ok "(the checker rejects a wrong type)"
  "$HERE/setup.sh" -V --json | jq -e '.serverforge | test("^[0-9]+\\.[0-9]+\\.[0-9]+$")' >/dev/null && ok "--version --json" || bad "--version --json"
else
  echo "  skip --json checks (jq not installed)"
fi

[[ $fail -eq 0 ]] && echo "SETUP TESTS PASSED" || { echo "SETUP TESTS FAILED"; exit 1; }
