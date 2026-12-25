#!/usr/bin/env bash
# links: sf-links (routing tables, rules, connection marks, per-app filters; checked as the exact
# commands it would run, against a stub `ip` describing Wi-Fi + wired), modules/links.sh in a scratch
# root, and the media module publishing exposed apps only when the filter is in place.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
has() { if grep -qxF -- "$2" "$T/cmds"; then ok "$1"; else bad "$1: missing '$2'"; fi; }
mkdir -p "$T/bin"
# a machine with Wi-Fi at home (192.168.1.20) and a wired public line (203.0.113.5)
cat >"$T/bin/ip" <<'EOS'
#!/usr/bin/env bash
case "$*" in
  "link show dev wlan0"|"link show dev eth0") echo "2: $4: <UP>" ;;
  "link show dev "*) exit 1 ;;
  "-4 -o addr show dev wlan0 scope global") echo "3: wlan0    inet 192.168.1.20/24 brd 192.168.1.255 scope global dynamic wlan0" ;;
  "-4 -o addr show dev eth0 scope global") echo "2: eth0    inet 203.0.113.5/24 brd 203.0.113.255 scope global eth0" ;;
  "-4 route show default dev wlan0") echo "default via 192.168.1.1 proto dhcp src 192.168.1.20 metric 600" ;;
  "-4 route show default dev eth0") echo "default via 203.0.113.1 proto static metric 100" ;;
  "rule show") printf '0:\tfrom all lookup local\n10101:\tfrom 192.168.1.99 lookup 201\n32766:\tfrom all lookup main\n' ;;
  "route get 1.1.1.1 mark 1") echo "1.1.1.1 via 192.168.1.1 dev wlan0 table 201 src 192.168.1.20 mark 0x1 uid 0" ;;
  "route get 1.1.1.1 mark 2") echo "1.1.1.1 via 203.0.113.1 dev eth0 table 202 src 203.0.113.5 mark 0x2 uid 0" ;;
  *) exit 0 ;;
esac
EOS
printf '#!/bin/sh\nexit 1\n' >"$T/bin/iptables"   # every -C check: "not there yet"
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH"
cat >"$T/links.env" <<'EOF'
LINKS="lan=wlan0 wan=eth0"
EXPOSE="jellyfin=8096:lan,wan navidrome=4533:lan"
EOF

echo "== sf-links apply (Wi-Fi as lan, wired as wan)"
SF_LINKS_ENV="$T/links.env" SF_LINKS_DRY=1 "$HERE/links/sf-links" apply >"$T/cmds" 2>&1
has "old rule from a previous address removed" "ip rule del pref 10101"
has "main table's specific routes first (Docker bridges, VPN, LANs)" "ip rule add pref 10100 lookup main suppress_prefixlength 0"
s1="$(grep -n 'suppress_prefixlength 0' "$T/cmds" | cut -d: -f1)"; s2="$(grep -n 'ip rule add pref 10101 from' "$T/cmds" | cut -d: -f1)"
[[ -n "$s1" && -n "$s2" && "$s1" -lt "$s2" ]] && ok "(before the per-link rules)" || bad "suppress rule order"
has "lan: its subnet in table 201"              "ip route replace 192.168.1.0/24 dev wlan0 src 192.168.1.20 table 201"
has "lan: its gateway in table 201"             "ip route replace default via 192.168.1.1 dev wlan0 table 201"
has "lan: traffic from its address uses it"     "ip rule add pref 10101 from 192.168.1.20 lookup 201"
has "lan: mark 1 uses it"                       "ip rule add pref 10201 fwmark 1/0xff lookup 201"
has "wan: its own table 202 and gateway"        "ip route replace default via 203.0.113.1 dev eth0 table 202"
has "wan: mark 2 uses it"                       "ip rule add pref 10202 fwmark 2/0xff lookup 202"
has "connections arriving on Wi-Fi marked 1"    "iptables -t mangle -A SF-LINKS -i wlan0 -m conntrack --ctstate NEW -m connmark --mark 0/0xff -j CONNMARK --set-xmark 1/0xff"
has "connections arriving on the wire marked 2" "iptables -t mangle -A SF-LINKS -i eth0 -m conntrack --ctstate NEW -m connmark --mark 0/0xff -j CONNMARK --set-xmark 2/0xff"
has "requests arriving on a link route normally" "iptables -t mangle -A SF-LINKS -i eth0 -j RETURN"
r="$(grep -n 'SF-LINKS -i eth0 -j RETURN' "$T/cmds" | cut -d: -f1)"; s="$(grep -n 'SF-LINKS -j CONNMARK --restore-mark' "$T/cmds" | cut -d: -f1)"
[[ -n "$r" && -n "$s" && "$r" -lt "$s" ]] && ok "(before the mark is restored: a link's default route would send them back out)" || bad "restore before the link RETURN"
has "replies from containers carry the mark"    "iptables -t mangle -A SF-LINKS -j CONNMARK --restore-mark --nfmask 0xff --ctmask 0xff"
has "hooked into PREROUTING"                    "iptables -t mangle -I PREROUTING 1 -j SF-LINKS"
has "the host's own replies carry it too"       "iptables -t mangle -A SF-LINKS-OUT -j CONNMARK --restore-mark --nfmask 0xff --ctmask 0xff"
has "hooked into OUTPUT"                        "iptables -t mangle -I OUTPUT 1 -j SF-LINKS-OUT"
has "Jellyfin accepted on Wi-Fi"                "iptables -A SF-EXPOSE-NEW -p tcp -m conntrack --ctorigdstport 8096 --ctdir ORIGINAL -i wlan0 -j RETURN"
has "Jellyfin accepted on the wire"             "iptables -A SF-EXPOSE-NEW -p tcp -m conntrack --ctorigdstport 8096 --ctdir ORIGINAL -i eth0 -j RETURN"
has "Jellyfin dropped anywhere else"            "iptables -A SF-EXPOSE-NEW -p tcp -m conntrack --ctorigdstport 8096 --ctdir ORIGINAL -m conntrack --ctstate NEW -j DROP"
first_drop="$(grep -n -- '-j DROP' "$T/cmds" | head -1 | cut -d: -f1)"; bridge="$(grep -n 'iptables -A SF-EXPOSE-NEW -i br-+ -j RETURN' "$T/cmds" | cut -d: -f1)"
[[ -n "$bridge" && "$bridge" -lt "$first_drop" ]] && grep -q 'iptables -A SF-EXPOSE-NEW -i docker0 -j RETURN' "$T/cmds" \
  && ok "containers reach each other (Jellyseerr -> Jellyfin): Docker's bridges pass before any drop" || bad "container traffic filtered"
! grep -q -- "--ctorigdstport 4533 --ctdir ORIGINAL -i eth0" "$T/cmds" && ok "Navidrome not accepted on the wire (lan only)" || bad "navidrome open on wan"
new="$(grep -n 'iptables -I DOCKER-USER 1 -j SF-EXPOSE-NEW' "$T/cmds" | cut -d: -f1)"; old="$(grep -n 'iptables -F SF-EXPOSE$' "$T/cmds" | cut -d: -f1)"
[[ -n "$new" && -n "$old" && "$new" -lt "$old" ]] && has "new filter switched in before the old one goes (no unfiltered moment)" "iptables -E SF-EXPOSE-NEW SF-EXPOSE" || bad "filter swap order"
! grep -qE 'ip route (replace|add|del|flush) [^t]*$|table main' "$T/cmds" && ok "the main routing table is never touched" || bad "main table changed"

echo "== links that are not there"
printf 'LINKS="lan=wlan0 usb=usb0"\nEXPOSE=""\n' >"$T/l2.env"
SF_LINKS_ENV="$T/l2.env" SF_LINKS_DRY=1 "$HERE/links/sf-links" apply >"$T/cmds2" 2>&1
grep -q "link usb: interface usb0 is not there (yet)" "$T/cmds2" && ! grep -q "table 202" "$T/cmds2" && ok "a missing interface is skipped, the others are set up" || bad "missing interface: $(cat "$T/cmds2")"

echo "== status"
SF_LINKS_ENV="$T/links.env" "$HERE/links/sf-links" status >"$T/status"
grep -qE '^lan +wlan0 +address 192.168.1.20/24 +gateway 192.168.1.1 +table 201, mark 1' "$T/status" && grep -q "replies on wan leave via: 1.1.1.1 via 203.0.113.1 dev eth0 table 202" "$T/status" \
  && grep -qE '^jellyfin +port 8096 +reachable on: lan,wan' "$T/status" && ok "status: links, reply routes, exposed apps" || bad "status: $(cat "$T/status")"

echo "== apps sent out through a link (EGRESS)"
printf 'EGRESS="sonarr=media-sonarr-1:wan qbittorrent=media-qbittorrent-1:lan gone=media-gone-1:wan bad=media-x-1:nowhere"\n' >"$T/egress.env"
cat >"$T/bin/fdocker" <<'EOS'
#!/bin/sh
case "$*" in *media-sonarr-1*) echo "172.20.0.5 " ;; *media-qbittorrent-1*) echo "172.20.0.7 10.66.0.2 " ;; *) exit 1 ;; esac
EOS
chmod +x "$T/bin/fdocker"
SF_LINKS_ENV="$T/links.env" SF_LINKS_EGRESS="$T/egress.env" SF_LINKS_DOCKER="$T/bin/fdocker" SF_LINKS_DRY=1 "$HERE/links/sf-links" apply >"$T/cmds4" 2>&1
grep -qx "iptables -t mangle -A SF-LINKS -s 172.20.0.5 -m conntrack --ctstate NEW -m connmark --mark 0/0xff -j CONNMARK --set-xmark 2/0xff" "$T/cmds4" \
  && ok "Sonarr's new connections get the wan link's mark (its container's address, looked up)" || bad "egress mark: $(grep 172.20 "$T/cmds4")"
grep -q -- "-s 172.20.0.7 .* --set-xmark 1/0xff" "$T/cmds4" && grep -q -- "-s 10.66.0.2 .* --set-xmark 1/0xff" "$T/cmds4" && ok "every address of a container (several networks)" || bad "multi-network container"
e="$(grep -n -- '-s 172.20.0.5' "$T/cmds4" | cut -d: -f1)"; r="$(grep -n 'SF-LINKS -j CONNMARK --restore-mark' "$T/cmds4" | cut -d: -f1)"
[[ -n "$e" && -n "$r" && "$e" -lt "$r" ]] && ok "(marked before the mark is restored, so the routing sees it)" || bad "egress order"
! grep -q "media-gone" "$T/cmds4" && grep -q "bad: unknown link 'nowhere'" "$T/cmds4" && ok "a stopped container adds nothing; an unknown link is reported" || bad "egress edge cases"
SF_LINKS_ENV="$T/links.env" SF_LINKS_EGRESS="$T/egress.env" SF_LINKS_DOCKER="$T/bin/fdocker" "$HERE/links/sf-links" status >"$T/status2"
grep -qE '^sonarr +goes out through: wan \(container media-sonarr-1: 172.20.0.5\)' "$T/status2" && ok "status: which app goes out where" || bad "egress status: $(cat "$T/status2")"

echo "== down"
SF_LINKS_ENV="$T/links.env" SF_LINKS_DRY=1 "$HERE/links/sf-links" down >"$T/cmds3" 2>&1
grep -qx "ip route flush table 201" "$T/cmds3" && grep -qx "iptables -t mangle -D PREROUTING -j SF-LINKS" "$T/cmds3" && grep -qx "iptables -D DOCKER-USER -j SF-EXPOSE" "$T/cmds3" \
  && ok "down removes tables, marks and filters" || bad "down: $(cat "$T/cmds3")"

echo "== the module"
R="$T/root"; mkdir -p "$R/etc/systemd/system"
printf '#!/bin/sh\nexit 0\n' >"$T/bin/dpkg"; printf '#!/bin/sh\necho "systemctl $*" >>"%s/calls.log"\n' "$T" >"$T/bin/systemctl"; chmod +x "$T/bin/dpkg" "$T/bin/systemctl"
run_links() (
  set -Eeuo pipefail
  export DRY_RUN=0 ASSUME_YES=1 FORGE_DIR="$HERE" LINKS_ROOT="$R" BACKUP_DIR="$T/backups" CURRENT_MODULE=links SF_LINKS_DRY=1
  for kv in "$@"; do export "${kv?}"; done
  # shellcheck disable=SC1091
  . "$HERE/lib/common.sh"; detect_os; PKG=apt
  # shellcheck disable=SC1091
  . "$HERE/modules/links.sh"
  module_links
)
set +e; run_links NET_LINKS="lan=wlan0 wan=eth0" EXPOSE_jellyfin="lan wan" EXPOSE_navidrome="lan" >"$T/m1.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "module run failed"; tail "$T/m1.log"; }
# shellcheck disable=SC1091
( . "$R/etc/serverforge/links/links.env"; [[ "$LINKS" == "lan=wlan0 wan=eth0" && " $EXPOSE " == *" jellyfin=8096:lan,wan "* && " $EXPOSE " == *" navidrome=4533:lan "* ]] ) && ok "links.env: links and exposed apps" || bad "links.env: $(cat "$R/etc/serverforge/links/links.env")"
grep -qx 'Before=docker.service' "$R/etc/systemd/system/sf-links.service" && grep -q 'ExecStart=/usr/local/sbin/sf-links watch' "$R/etc/systemd/system/sf-links.service" && ok "service starts before Docker" || bad "unit"
grep -q "enable --now --quiet sf-links.service" "$T/calls.log" && ok "service enabled" || bad "not enabled"
: >"$T/calls.log"; run_links NET_LINKS="lan=wlan0 wan=eth0" EXPOSE_jellyfin="lan wan" EXPOSE_navidrome="lan" >/dev/null 2>&1
! grep -q "restart sf-links.service" "$T/calls.log" && ok "nothing changed: the service is not restarted" || bad "needless restart"
echo "# an older version" >>"$R/usr/local/sbin/sf-links"; : >"$T/calls.log"
run_links NET_LINKS="lan=wlan0 wan=eth0" EXPOSE_jellyfin="lan wan" EXPOSE_navidrome="lan" >/dev/null 2>&1
grep -q "restart sf-links.service" "$T/calls.log" && ok "a new sf-links: the running service is restarted (the old one would put old rules back)" || bad "service not restarted after an update"
for badcfg in "NET_LINKS=lan" "NET_LINKS=lan=wlan0 lan=eth0" "NET_LINKS=LAN=wlan0"; do
  set +e; run_links "$badcfg" >/dev/null 2>&1; rc=$?; set -e
  [[ $rc -ne 0 ]] && ok "refused: $badcfg" || bad "accepted: $badcfg"
done
set +e; run_links NET_LINKS="lan=wlan0" EXPOSE_jellyfin="wan" >"$T/e1" 2>&1; rc1=$?; run_links NET_LINKS="lan=wlan0" EXPOSE_nextcloud="lan" >"$T/e2" 2>&1; rc2=$?; set -e
[[ $rc1 -ne 0 ]] && grep -q "'wan' is not one of NET_LINKS" "$T/e1" && ok "an exposure on an unknown link is refused" || bad "unknown link accepted"
[[ $rc2 -ne 0 ]] && grep -q "not an app serverforge publishes" "$T/e2" && ok "an unknown app is refused" || bad "unknown app accepted"
: >"$T/calls.log"; run_links NET_LINKS="" >/dev/null 2>&1
[[ ! -e "$R/etc/serverforge/links/links.env" && ! -e "$R/etc/systemd/system/sf-links.service" ]] && grep -q "disable --now --quiet sf-links.service" "$T/calls.log" && ok "NET_LINKS empty: everything removed" || bad "removal"

echo "== media: exposed apps published on IPv4 only, and only with the filter in place"
printf '#!/usr/bin/env bash\nexit 0\n' >"$T/bin/docker"; chmod +x "$T/bin/docker"
run_media() (
  set -Eeuo pipefail
  export DRY_RUN=0 ASSUME_YES=1 FORGE_DIR="$HERE" BACKUP_DIR="$T/backups" CADDY_DIR="$T/caddy" CURRENT_MODULE=media
  export MEDIA_ROOT="$T/media" MEDIA_CONFIG_ROOT="$T/appdata" TUNNELS_DIR="$T/tunnels" TIMEZONE=UTC MEDIA_LINKS_ENV="$T/links.env"
  ADMIN_USER="$(id -un)"; export ADMIN_USER
  for kv in "$@"; do export "${kv?}"; done
  # shellcheck disable=SC1091
  . "$HERE/lib/common.sh"; detect_os
  # shellcheck disable=SC1091
  . "$HERE/modules/media.sh"
  module_media
)
set +e; run_media MEDIA_SERVICES="jellyfin,sonarr,navidrome" EXPOSE_jellyfin="lan wan" >"$T/med.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "media run failed"; tail "$T/med.log"; }
C="$T/appdata/stack/compose.yaml"
grep -q 'ports: \["0.0.0.0:8096:8096"\]' <<<"$(grep -A4 '^  jellyfin:' "$C")" && ok "Jellyfin on every IPv4 address (filtered per link), not on IPv6" || bad "jellyfin ports: $(grep -A4 '^  jellyfin:' "$C")"
grep -q 'ports: \["127.0.0.1:8989:8989"\]' <<<"$(grep -A4 '^  sonarr:' "$C")" && ok "apps that are not exposed stay on localhost" || bad "sonarr exposed"
printf 'LINKS="lan=wlan0"\nEXPOSE=""\n' >"$T/nolinks.env"
set +e; run_media MEDIA_SERVICES="jellyfin" EXPOSE_jellyfin="lan" MEDIA_LINKS_ENV="$T/nolinks.env" >"$T/med2.log" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -q "has not set up its filter" "$T/med2.log" && ok "no filter for it: refused instead of opening the port" || bad "opened without the filter (rc=$rc)"
mkdir -p "$T/tunnels"; printf 'VPN_SERVICE_PROVIDER=custom\n' >"$T/tunnels/home.env"
printf 'LINKS="lan=wlan0"\nEXPOSE="sabnzbd=8085:lan"\n' >"$T/sab.env"
set +e; run_media MEDIA_SERVICES="sabnzbd" MEDIA_ROUTES="sabnzbd=home" EXPOSE_sabnzbd="lan" MEDIA_LINKS_ENV="$T/sab.env" >/dev/null 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || bad "routed+exposed run failed"
grep -q 'ports: \["0.0.0.0:8085:8080"\]' <<<"$(grep -A12 '^  tunnel-home:' "$C")" && ok "a routed app is exposed through its tunnel, port mapping kept" || bad "tunnel ports: $(grep -A12 '^  tunnel-home:' "$C" | grep ports)"

[[ $fail -eq 0 ]] && echo "LINKS TESTS PASSED" || { echo "LINKS TESTS FAILED"; exit 1; }
