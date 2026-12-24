#!/usr/bin/env bash
# ups: modules/ups.sh in a scratch dir: NUT config (localhost only, root:nut 0640, the monitor's
# password kept), "primary" for NUT 2.8 and "master" for 2.7, and the event hand-off: upsmon's helper
# (running as nut) only writes to a spool, it never reads the alert channels' secrets.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
mkdir -p "$T/bin" "$T/nut" "$T/sbin" "$T/spool" "$T/units" "$T/tmpfiles"
printf '#!/bin/sh\nexit 0\n' >"$T/bin/dpkg"
printf '#!/bin/sh\necho "Network UPS Tools upsd ${NUTVER:-2.8.0}"\n' >"$T/bin/upsd"
chmod +x "$T/bin/"*
run_ups() (
  set -Eeuo pipefail
  export PATH="$T/bin:$PATH" DRY_RUN=0 ASSUME_YES=1 FORGE_DIR="$HERE" BACKUP_DIR="$T/backups" CURRENT_MODULE=ups
  export UPS_ETC="$T/nut" UPS_SBIN="$T/sbin" UPS_SPOOL="$T/spool" UPS_UNITS="$T/units" UPS_TMPFILES="$T/tmpfiles"
  for kv in "$@"; do export "${kv?}"; done
  # shellcheck disable=SC1091
  . "$HERE/lib/common.sh"; detect_os; PKG=apt
  # shellcheck disable=SC1091
  . "$HERE/modules/ups.sh"
  module_ups
)
set +e; run_ups >"$T/r1.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "run failed"; tail "$T/r1.log"; }
grep -qx 'MODE=standalone' "$T/nut/nut.conf" && grep -qx 'LISTEN 127.0.0.1 3493' "$T/nut/upsd.conf" && ok "standalone, upsd on localhost only" || bad "nut.conf/upsd.conf"
grep -qx '  driver = usbhid-ups' "$T/nut/ups.conf" && grep -qx '  port = auto' "$T/nut/ups.conf" && ok "usbhid-ups on auto (most USB UPSes)" || bad "ups.conf"
for f in upsd.users upsmon.conf; do [[ "$(stat -c %a "$T/nut/$f")" == 640 ]] || bad "$f mode"; done; ok "password files 0640"
pw="$(sed -n 's/^  password = //p' "$T/nut/upsd.users")"
[[ ${#pw} -ge 20 ]] && grep -qx "MONITOR ups@localhost 1 upsmon $pw primary" "$T/nut/upsmon.conf" && grep -qx '  upsmon primary' "$T/nut/upsd.users" && ok "NUT 2.8: 'primary', generated password in both files" || bad "monitor line"
grep -q '^SHUTDOWNCMD "/sbin/shutdown -h +0' "$T/nut/upsmon.conf" && grep -qx 'NOTIFYFLAG LOWBATT SYSLOG+EXEC' "$T/nut/upsmon.conf" && grep -qx 'NOTIFYFLAG ONBATT SYSLOG+EXEC' "$T/nut/upsmon.conf" && ok "shutdown on low battery; events reported" || bad "upsmon flags"
run_ups >/dev/null 2>&1; [[ "$(sed -n 's/^  password = //p' "$T/nut/upsd.users")" == "$pw" ]] && ok "second run: same password" || bad "password changed"
NUTVER=2.7.4 run_ups >/dev/null 2>&1; grep -qx '  upsmon master' "$T/nut/upsd.users" && grep -q " $pw master$" "$T/nut/upsmon.conf" && ok "NUT 2.7: 'master'" || bad "2.7 role"
grep -q "^d $T/spool 0770 root " "$T/tmpfiles/serverforge-ups.conf" && grep -q "DirectoryNotEmpty=$T/spool" "$T/units/sf-ups-events.path" && ok "spool (nut group only) watched by a root path unit" || bad "spool/path unit"
NOTIFYTYPE=ONBATT sh "$T/sbin/sf-ups-notify" "UPS ups@localhost on battery" 2>/dev/null || true
ev="$(ls "$T/spool"/*.ev 2>/dev/null | head -1)"
[[ -n "$ev" ]] && [[ "$(sed -n 1p "$ev")" == ONBATT && "$(sed -n 2p "$ev")" == "UPS ups@localhost on battery" ]] && ok "upsmon's helper drops the event in the spool" || bad "spool event: $(ls -la "$T/spool")"
! grep -q 'notify.env\|sf-notify' "$T/sbin/sf-ups-notify" && grep -q '/usr/local/sbin/sf-notify' "$T/sbin/sf-ups-events" && ok "only the root helper talks to sf-notify (the nut user never sees the secrets)" || bad "privilege split"
set +e; run_ups UPS_NAME="bad name" >/dev/null 2>&1; rc=$?; set -e; [[ $rc -ne 0 ]] && ok "bad UPS_NAME refused" || bad "bad name accepted"
[[ $fail -eq 0 ]] && echo "UPS TESTS PASSED" || { echo "UPS TESTS FAILED"; exit 1; }
