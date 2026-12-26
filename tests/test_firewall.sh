#!/usr/bin/env bash
# modules/firewall.sh with a stub ufw / firewall-cmd, in temp dirs: what it allows, IPv6 filtered too
# (ufw's IPV6=yes), the LAN's IPv4 and IPv6 prefixes with FW_ALLOW_FROM_LAN=auto.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
mkdir -p "$T/bin"
printf '#!/bin/sh\necho "ufw $*" >>"%s/calls.log"\n[ "$1" = status ] && echo "Status: active"\nexit 0\n' "$T" >"$T/bin/ufw"
printf '#!/bin/sh\necho "firewall-cmd $*" >>"%s/calls.log"\nexit 0\n' "$T" >"$T/bin/firewall-cmd"
printf '#!/bin/sh\nexit 0\n' >"$T/bin/dpkg"
chmod +x "$T/bin/"*

run_fw() (
  set -Eeuo pipefail
  export PATH="$T/bin:$PATH" DRY_RUN=0 ASSUME_YES=1 FORGE_DIR="$HERE" BACKUP_DIR="$T/backups" CURRENT_MODULE=firewall UFW_DEFAULTS="$T/ufw-default"
  export MODULES="base,firewall"
  for kv in "$@"; do export "${kv?}"; done
  # shellcheck disable=SC1091
  . "$HERE/lib/common.sh"; detect_os; PKG=apt
  lan_cidr() { echo "192.168.1.0/24"; }
  lan_cidr6() { echo "fd00:1:2:3::/64 2001:db8:5:6::/64 "; }
  have() { [[ "$1" != sshd && "$1" != docker ]] && command -v "$1" >/dev/null 2>&1; }
  if [[ "${FAMILY:-debian}" == rhel ]]; then is_debian_family() { return 1; }; is_rhel_family() { return 0; }; svc_enable_now() { :; }; fi
  # shellcheck disable=SC1091
  . "$HERE/modules/firewall.sh"
  module_firewall
)

echo "== ufw"
printf 'IPV6=no\nDEFAULT_INPUT_POLICY="DROP"\n' >"$T/ufw-default"
set +e; run_fw FW_ALLOW_FROM_LAN=auto SSH_PORT=2222 >"$T/run1.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "run failed"; tail -5 "$T/run1.log"; }
grep -qx "IPV6=yes" "$T/ufw-default" && grep -q 'DEFAULT_INPUT_POLICY="DROP"' "$T/ufw-default" && ok "IPV6=no turned to yes (IPv6 filtered too), the rest kept" || bad "ufw defaults: $(cat "$T/ufw-default")"
grep -qx "ufw allow 2222/tcp comment ssh" "$T/calls.log" && grep -qx "ufw default deny incoming" "$T/calls.log" && ok "SSH first, then deny incoming" || bad "ssh/deny: $(cat "$T/calls.log")"
grep -qx "ufw allow from 192.168.1.0/24 comment lan" "$T/calls.log" && grep -qx "ufw allow from fd00:1:2:3::/64 comment lan" "$T/calls.log" \
  && grep -qx "ufw allow from 2001:db8:5:6::/64 comment lan" "$T/calls.log" && ok "FW_ALLOW_FROM_LAN=auto: the LAN's IPv4 subnet and its IPv6 prefixes" || bad "lan rules: $(grep lan "$T/calls.log")"
cp "$T/ufw-default" "$T/before"; run_fw >/dev/null 2>&1; cmp -s "$T/before" "$T/ufw-default" && ok "IPV6=yes already: left alone" || bad "ufw defaults rewritten"

echo "== firewalld"
: >"$T/calls.log"
set +e; run_fw FAMILY=rhel FW_ALLOW_FROM_LAN="192.168.1.0/24 fd00:1:2:3::/64" >"$T/run2.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "firewalld run failed"; tail -5 "$T/run2.log"; }
grep -q 'rule family=ipv4 source address=192.168.1.0/24 accept' "$T/calls.log" && grep -q 'rule family=ipv6 source address=fd00:1:2:3::/64 accept' "$T/calls.log" \
  && ok "firewalld: each LAN prefix in its own family" || bad "firewalld: $(cat "$T/calls.log")"

[[ $fail -eq 0 ]] && echo "FIREWALL TESTS PASSED" || { echo "FIREWALL TESTS FAILED"; exit 1; }
