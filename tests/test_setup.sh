#!/usr/bin/env bash
# setup.sh itself: a command failing inside a module must stop that module and mark it FAILED
# (errexit really in force), dependency ordering, de-duplication, --list/--version, and a dry run
# of every module end to end.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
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
[[ "$(wc -l <"$T/list")" -eq 21 ]] && ok "21 modules listed" || bad "module count $(wc -l <"$T/list")"
! grep -qE '^  [a-z0-9]+ +$' "$T/list" && ok "every module has a description" || bad "missing descriptions"
"$HERE/setup.sh" --version | grep -qE '^serverforge [0-9]+\.[0-9]+\.[0-9]+$' && ok "--version" || bad "--version"

echo "== dry run of every module (except raid, which needs real disks)"
cat >"$T/config.env" <<EOF
MODULES="base,user,ssh,firewall,fail2ban,updates,sysctl,anvil,docker,dockerui,vpn,nas,caddy,media,medialink,iptv,cloud,photos,dashboard,backup"
CLOUD_DOMAIN="cloud.example.com"
CLOUD_USERS="alice bob"
PHOTOS_USERS="mom@example.com"
ADMIN_USER="sftestadmin"
ADMIN_SSH_PUBKEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl test@example"
TIMEZONE="Europe/Rome"
WG_CLIENTS="phone"
DASH_LINKS="Router|http://192.168.1.1|gateway"
ANVIL_SUPPORT="help@example.com"
EOF
chmod 600 "$T/config.env"
set +e; "$HERE/setup.sh" -n -c "$T/config.env" >"$T/out" 2>&1; rc=$?; set -e
if [[ $rc -eq 0 ]] && ! grep -q "FAILED" "$T/out"; then ok "all 20 modules dry-run cleanly"; else bad "dry run failed (rc=$rc)"; grep -E "FAILED|failed|ERROR" "$T/out" | head -20; fi
grep -q "DRY RUN: no changes will be made" "$T/out" && ok "dry run announced" || bad "dry run banner missing"
chmod 644 "$T/config.env"
"$HERE/setup.sh" -n -c "$T/config.env" -m base >"$T/out" 2>&1 || true
grep -q "readable by every user" "$T/out" && ok "warns about a world-readable config" || bad "no warning for a world-readable config"

[[ $fail -eq 0 ]] && echo "SETUP TESTS PASSED" || { echo "SETUP TESTS FAILED"; exit 1; }
