#!/usr/bin/env bash
# modules/vpn.sh with VPN_TYPE=tailscale, a stub tailscale, in temp dirs: joining with the key through a
# root-only file (never on the command line), the routes, Tailscale SSH and the exit node as flags, `set` once
# joined, the apps served on the tailnet's HTTPS name (anew only when the list changes), forwarding only when
# needed, and the settings checked first.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
mkdir -p "$T/bin" "$T/sysctl"
cat >"$T/bin/tailscale" <<EOS
#!/bin/sh
echo "\$*" >>"$T/calls.log"
case "\$1" in
  status) [ -e "$T/joined" ] && echo '{"BackendState":"Running","Self":{"DNSName":"box.tail1234.ts.net."}}' || echo '{"BackendState":"NeedsLogin"}' ;;
  up) touch "$T/joined" ;;
  ip) echo 100.101.102.103 ;;
esac
exit 0
EOS
chmod +x "$T/bin/tailscale"

run_vpn() (
  set -Eeuo pipefail
  export PATH="$T/bin:$PATH" DRY_RUN=0 ASSUME_YES=1 FORGE_DIR="$HERE" BACKUP_DIR="$T/backups" CURRENT_MODULE=vpn
  export VPN_TYPE=tailscale TAILSCALE_BIN="$T/bin/tailscale" TAILSCALE_ETC="$T/etc" TAILSCALE_SYSCTL_DIR="$T/sysctl" TAILSCALE_HOSTNAME=box
  for kv in "$@"; do export "${kv?}"; done
  # shellcheck disable=SC1091
  . "$HERE/lib/common.sh"; detect_os; PKG=apt
  lan_cidr() { echo "192.168.1.0/24"; }
  have() { [[ "$1" == tailscale ]]; }
  _dns_apps() { printf 'jellyfin 8096\nseerr 5055\ndashboard 8880\n'; }
  # shellcheck disable=SC1091
  . "$HERE/modules/vpn.sh"
  module_vpn
)

echo "== joining"
set +e; run_vpn TAILSCALE_AUTHKEY="tskey-auth-kTEST1234567890-secret" TAILSCALE_ROUTES=lan TAILSCALE_SERVE="jellyfin seerr" >"$T/r1.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "run failed"; tail -5 "$T/r1.log"; }
grep -qx "up --auth-key=file:$T/etc/authkey --hostname=box --advertise-routes=192.168.1.0/24 --ssh=false --advertise-exit-node=false" "$T/calls.log" \
  && ok "up with the key's file, the LAN as a route, no SSH, no exit node" || bad "up: $(cat "$T/calls.log")"
! grep -q "kTEST1234567890" "$T/calls.log" && [[ "$(cat "$T/etc/authkey")" == "tskey-auth-kTEST1234567890-secret" && "$(stat -c %a "$T/etc/authkey")" == 600 ]] \
  && ok "the key: in a 0600 file, never on a command line" || bad "key handling"
grep -qx "serve --bg --https=8096 http://127.0.0.1:8096" "$T/calls.log" && grep -qx "serve --bg --https=5055 http://127.0.0.1:5055" "$T/calls.log" \
  && ok "jellyfin and seerr on the tailnet's HTTPS name, each on its port" || bad "serve: $(grep serve "$T/calls.log")"
grep -q "net.ipv4.ip_forward = 1" "$T/sysctl/99-serverforge-tailscale.conf" && ok "forwarding on (it routes the LAN)" || bad "no forwarding"

echo "== joined already"
: >"$T/calls.log"
set +e; run_vpn TAILSCALE_ROUTES=lan TAILSCALE_SERVE="jellyfin seerr" TAILSCALE_SSH=yes >"$T/r2.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "second run failed"; tail -5 "$T/r2.log"; }
grep -qx "set --hostname=box --advertise-routes=192.168.1.0/24 --ssh=true --advertise-exit-node=false" "$T/calls.log" && ! grep -q "^up" "$T/calls.log" \
  && ok "joined: only the settings (tailscale set), Tailscale SSH on" || bad "set: $(cat "$T/calls.log")"
! grep -q "^serve" "$T/calls.log" && ok "the same apps: served as they were (nothing reset)" || bad "served again: $(grep serve "$T/calls.log")"
: >"$T/calls.log"
run_vpn TAILSCALE_SERVE="dashboard" >/dev/null 2>&1
grep -qx "serve reset" "$T/calls.log" && grep -qx "serve --bg --https=8880 http://127.0.0.1:8880" "$T/calls.log" && ! grep -q "https=8096" "$T/calls.log" \
  && ok "another list: reset, then only the dashboard" || bad "serve change: $(grep serve "$T/calls.log")"
[[ ! -e "$T/sysctl/99-serverforge-tailscale.conf" ]] && ok "no routes, no exit node: forwarding file removed" || bad "forwarding kept"

echo "== refused up front"
rm -f "$T/joined"; : >"$T/calls.log"
for bad_cfg in "TAILSCALE_AUTHKEY=hunter2" "TAILSCALE_ARGS=--auth-key=tskey-auth-x" "TAILSCALE_SERVE=nosuchapp" "TAILSCALE_ROUTES=10.0.0.0" "TAILSCALE_HOSTNAME=bad_name!"; do
  set +e; run_vpn "$bad_cfg" >"$T/bad.log" 2>&1; rc=$?; set -e; [[ $rc -ne 0 ]] || { bad "accepted $bad_cfg"; }
done
[[ ! -s "$T/calls.log" ]] && ok "a bad key, a key in TAILSCALE_ARGS, an unknown app, a bad route or name: refused before anything runs" || bad "ran: $(cat "$T/calls.log")"
rm -f "$T/etc/authkey"
run_vpn >"$T/r3.log" 2>&1; grep -q "not in a tailnet yet: run  sudo tailscale up --hostname=box" "$T/r3.log" && ! grep -q "^up" "$T/calls.log" \
  && ok "no key and not joined: says how to join, joins nothing" || bad "no key: $(cat "$T/r3.log" | tail -2)"

[[ $fail -eq 0 ]] && echo "TAILSCALE TESTS PASSED" || { echo "TAILSCALE TESTS FAILED"; exit 1; }
