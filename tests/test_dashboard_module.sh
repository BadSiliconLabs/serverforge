#!/usr/bin/env bash
# Runs modules/dashboard.sh for real (sandbox root) with a fake systemctl, twice, and checks idempotency + password handling.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; PORT="${DASH_MODULE_TEST_PORT:-18890}"
cleanup() {
  [[ -f "$T/pid" ]] && kill "$(cat "$T/pid")" 2>/dev/null || true
  rm -rf /opt/serverforge-dashboard /etc/serverforge/dashboard /etc/systemd/system/serverforge-dash.service "$T"
  userdel serverforge-dash 2>/dev/null || true
}
trap cleanup EXIT
mkdir -p "$T/bin"; fail=0
ok() { echo "  ok   $1"; }; bad() { echo "  FAIL $1"; fail=1; }

# fake systemctl: "start" = launch the app like the unit would
cat >"$T/bin/systemctl" <<EOS
#!/usr/bin/env bash
case "\$1 \$2" in
  "enable --now"|"restart "*|"restart serverforge-dash")
    [[ -f "$T/pid" ]] && kill "\$(cat "$T/pid")" 2>/dev/null || true; sleep 0.3
    nohup python3 /opt/serverforge-dashboard/app.py --config /etc/serverforge/dashboard/config.json >"$T/svc.log" 2>&1 &
    echo \$! >"$T/pid" ;;
esac
exit 0
EOS
chmod +x "$T/bin/systemctl"

run_module() {
  (
    set -Eeuo pipefail
    export PATH="$T/bin:$PATH" DRY_RUN=0 ASSUME_YES=1 FORGE_DIR="$HERE"
    export DASH_PORT="$PORT" DASH_DOCKER=no DASH_TITLE="Box" DASH_LINKS="Router|http://192.168.1.1|gateway; Bad|javascript:alert(1)|x"
    export ADMIN_USER=admin SSH_PORT=22
    for kv in "$@"; do export "${kv?}"; done
    . "$HERE/lib/common.sh"; detect_os; . "$HERE/modules/dashboard.sh"; module_dashboard
  )
}
login() { curl -s -o /dev/null -w '%{http_code}' -d "username=${3:-admin}&password=$2" "http://127.0.0.1:$PORT/login"; }

echo "== run 1 (no password given -> one is generated)"
run_module 2>&1 | sed 's/^/    /' | tail -6
PW="$(cat /etc/serverforge/dashboard/password)"
[[ ${#PW} -ge 20 ]] && ok "generated password is long ($(( ${#PW} )) chars)" || bad "password too short"
[[ "$(stat -c %a /etc/serverforge/dashboard/password)" == "600" ]] && ok "password file is 0600 root" || bad "password file perms"
grep -q "$PW" /etc/serverforge/dashboard/config.json /etc/serverforge/dashboard/auth.json && bad "password found in config/auth" || ok "password only in the root-only file (config/auth hold no plaintext)"
[[ "$(login x "$PW")" == 303 ]] && ok "generated password logs in" || bad "login failed with generated password"
[[ "$(login x wrongpassword12)" == 401 ]] && ok "wrong password rejected" || bad "wrong password accepted"
jq -e '.links|length==1 and .[0].name=="Router"' /etc/serverforge/dashboard/config.json >/dev/null && ok "links parsed; non-http link dropped" || bad "links config"
jq -e '.bind=="127.0.0.1"' /etc/serverforge/dashboard/config.json >/dev/null && ok "binds to localhost by default" || bad "bind default"
grep -q 'NoNewPrivileges=yes' /etc/systemd/system/serverforge-dash.service && grep -q 'ProtectSystem=strict' /etc/systemd/system/serverforge-dash.service \
  && grep -q 'SystemCallFilter=@system-service' /etc/systemd/system/serverforge-dash.service && ok "systemd unit is sandboxed" || bad "unit hardening"
grep -q 'docker' /etc/systemd/system/serverforge-dash.service && bad "web app unit has Docker access" || ok "web app unit has no Docker access"
jq -e '.allowed_hosts == ["localhost","127.0.0.1","::1"] and .trust_proxy == false' /etc/serverforge/dashboard/config.json >/dev/null \
  && ok "localhost-only: Host allow-list set, proxy headers not trusted" || bad "host/proxy config"
[[ -O /opt/serverforge-dashboard/app.py ]] && ok "app files are owned by root" || bad "app ownership"

echo "== run 2 (idempotent: same password keeps working, nothing regenerated)"
H1="$(md5sum /etc/serverforge/dashboard/auth.json | cut -d' ' -f1)"
run_module >/dev/null 2>&1
H2="$(md5sum /etc/serverforge/dashboard/auth.json | cut -d' ' -f1)"
[[ "$H1" == "$H2" ]] && ok "credentials untouched on re-run" || bad "credentials changed on re-run"
[[ "$(login x "$PW")" == 303 ]] && ok "password still valid" || bad "password broke on re-run"

echo "== bad settings are refused before anything changes"
set +e; run_module DASH_PORT=notaport >"$T/bad.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] && bad "accepted DASH_PORT=notaport" || ok "invalid DASH_PORT refused"
set +e; run_module DASH_DOMAIN='x.example.com { evil }' >"$T/bad.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] && bad "accepted a broken DASH_DOMAIN" || ok "invalid DASH_DOMAIN refused"
set +e; run_module DASH_AUTH=sso MODULES=base,dashboard >"$T/bad.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] && bad "accepted DASH_AUTH=sso without the single sign-on" || { grep -q "needs the sso and dns modules" "$T/bad.log" && ok "DASH_AUTH=sso without sso/dns (LOCAL_HTTPS): refused, with why" || bad "sso refusal: $(tail -2 "$T/bad.log")"; }

echo "== run 3 (explicit new password and user)"
run_module DASH_PASSWORD="a-much-better-pass-9" DASH_USER=boss >/dev/null 2>&1
[[ "$(login x a-much-better-pass-9 boss)" == 303 ]] && ok "new user/password works" || bad "new credentials rejected"
[[ "$(login x "$PW" admin)" == 401 ]] && ok "old credentials revoked" || bad "old credentials still valid"

[[ $fail -eq 0 ]] && echo "DASHBOARD MODULE TESTS PASSED" || { echo "DASHBOARD MODULE TESTS FAILED"; tail -5 "$T/svc.log"; exit 1; }
