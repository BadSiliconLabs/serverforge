#!/usr/bin/env bash
# WireGuard client generation (modules/vpn.sh) with a fake `wg`, in a temp dir:
# addresses, endpoint (NAT detection / override), AllowedIPs, idempotency, no secrets in the output.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }

mkdir -p "$T/bin" "$T/wg"
cat >"$T/bin/wg" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  genkey|genpsk) head -c32 /dev/urandom | base64 ;;
  pubkey) read -r k; printf 'PUB%s=\n' "$(printf %s "$k" | md5sum | cut -c1-40)" ;;
esac
EOS
printf '#!/usr/bin/env bash\nexit 1\n' >"$T/bin/ip"   # no live interface: nothing to hot-reload
chmod +x "$T/bin/"*
echo "SERVERPUBKEY=" >"$T/wg/server.pub"
printf '[Interface]\nAddress = 10.8.0.1/24\nListenPort = 51820\n' >"$T/wg/wg0.conf"

gen() { # extra env assignments...
  (
    set -Eeuo pipefail
    export PATH="$T/bin:$PATH" DRY_RUN=0 ASSUME_YES=1 CURRENT_MODULE=vpn
    # shellcheck disable=SC1091
    . "$HERE/lib/common.sh"; detect_os; PKG="none"
    # shellcheck disable=SC1091
    . "$HERE/modules/vpn.sh"
    WG_INTERFACE=wg0 WG_ADDRESS=10.8.0.1/24 WG_PORT=51820 WG_CLIENT_DNS=1.1.1.1 WG_FULL_TUNNEL=no WG_ALLOWED_IPS="" WG_ENDPOINT=""
    server_ip()   { echo 192.168.1.10; }
    lan_cidr()    { echo 192.168.1.0/24; }
    public_ipv4() { echo 203.0.113.5; }
    for kv in "$@"; do export "${kv?}"; done
    _vpn_wg_clients "$T/wg" "$T/wg/wg0.conf"
  ) >>"$T/out" 2>&1
}
val() { sed -n "s/^$2 = //p" "$T/wg/clients/$1.conf"; }

echo "== two clients, home server behind NAT"
gen WG_CLIENTS="phone laptop"
[[ "$(val phone Address)" == "10.8.0.2/32" && "$(val laptop Address)" == "10.8.0.3/32" ]] && ok "addresses .2 and .3" || bad "addresses"
[[ "$(val phone Endpoint)" == "203.0.113.5:51820" ]] && ok "endpoint = public IP (server is behind NAT)" || bad "endpoint: $(val phone Endpoint)"
[[ "$(val phone AllowedIPs)" == "10.8.0.0/24, 192.168.1.0/24" ]] && ok "routes the VPN subnet + home LAN" || bad "AllowedIPs: $(val phone AllowedIPs)"
[[ "$(val phone PublicKey)" == "SERVERPUBKEY=" ]] && ok "client trusts the server key" || bad "server key"
[[ "$(grep -c '^\[Peer\]' "$T/wg/wg0.conf")" == 2 ]] && ok "2 peers registered on the server" || bad "peers on server"
[[ "$(stat -c %a "$T/wg/clients/phone.conf")" == 600 ]] && ok "client config is 0600" || bad "client config perms"
priv="$(val phone PrivateKey)"
grep -qF "$priv" "$T/out" && bad "a private key was printed" || ok "no private key in the output/log"

echo "== re-run with one more client"
gen WG_CLIENTS="phone laptop tablet"
[[ "$(grep -c '^\[Peer\]' "$T/wg/wg0.conf")" == 3 ]] && ok "existing clients untouched, one peer added" || bad "peer count $(grep -c '^\[Peer\]' "$T/wg/wg0.conf")"
[[ "$(val tablet Address)" == "10.8.0.4/32" ]] && ok "next free address" || bad "tablet address"
[[ "$(val phone PrivateKey)" == "$priv" ]] && ok "existing client keys unchanged" || bad "phone key regenerated"

echo "== explicit endpoint and full tunnel"
gen WG_CLIENTS="work" WG_ENDPOINT="vpn.example.com" WG_FULL_TUNNEL=yes
[[ "$(val work Endpoint)" == "vpn.example.com:51820" ]] && ok "WG_ENDPOINT wins (port added)" || bad "endpoint override"
[[ "$(val work AllowedIPs)" == "0.0.0.0/0, ::/0" ]] && ok "full tunnel" || bad "full tunnel"

echo "== custom AllowedIPs"
gen WG_CLIENTS="lab" WG_ALLOWED_IPS="10.8.0.0/24, 10.10.0.0/16"
[[ "$(val lab AllowedIPs)" == "10.8.0.0/24, 10.10.0.0/16" ]] && ok "WG_ALLOWED_IPS used verbatim" || bad "custom AllowedIPs"

echo "== bad names are skipped"
gen WG_CLIENTS="ok-1 bad/name"
[[ -f "$T/wg/clients/ok-1.conf" && ! -e "$T/wg/clients/bad" ]] && grep -q "skipping invalid client name 'bad/name'" "$T/out" && ok "invalid name rejected" || bad "name validation"

echo "== IPv6 in the tunnel (WG_ADDRESS6)"
printf 'machine-id-for-tests\n' >"$T/machine-id"
cat >"$T/wg/wg0.conf" <<'EOF'
[Interface]
Address = 10.8.0.1/24
ListenPort = 51820
PrivateKey = SERVERPRIV=
PostUp = iptables -A FORWARD -i %i -j ACCEPT; iptables -t nat -A POSTROUTING -o eth0 -j MASQUERADE
PostDown = iptables -D FORWARD -i %i -j ACCEPT; iptables -t nat -D POSTROUTING -o eth0 -j MASQUERADE

# serverforge-client: phone
[Peer]
PublicKey = PHONE=
AllowedIPs = 10.8.0.2/32
EOF
rm -rf "$T/wg/clients"; mkdir -p "$T/wg/clients"
printf '[Interface]\nPrivateKey = P=\nAddress = 10.8.0.2/32\nDNS = 1.1.1.1\n\n[Peer]\nPublicKey = S=\nAllowedIPs = 10.8.0.0/24, 192.168.1.0/24\n' >"$T/wg/clients/phone.conf"
printf '[Interface]\nPrivateKey = L=\nAddress = 10.8.0.3/32\n\n[Peer]\nPublicKey = S=\nAllowedIPs = 0.0.0.0/0, ::/0\n' >"$T/wg/clients/laptop.conf"
wg6() {
  (
    set -Eeuo pipefail
    export PATH="$T/bin:$PATH" DRY_RUN=0 ASSUME_YES=1 CURRENT_MODULE=vpn BACKUP_DIR="$T/backups" WG_SYSCTL_DIR="$T/sysctl" WG_MACHINE_ID="$T/machine-id" WG_ROOTLESS=1
    # shellcheck disable=SC1091
    . "$HERE/lib/common.sh"; detect_os; PKG="none"
    # shellcheck disable=SC1091
    . "$HERE/modules/vpn.sh"
    WG_INTERFACE=wg0 WG_ALLOWED_IPS=""
    lan_cidr6() { echo "fd00:1:2:3::/64"; }
    for kv in "$@"; do export "${kv?}"; done
    _vpn_wg6 "$T/wg" "$T/wg/wg0.conf" eth0
  ) >>"$T/out6" 2>&1
}
wg6 WG_ADDRESS6=fd42:42:42::1/64 || { bad "wg6 failed"; tail -5 "$T/out6"; }
grep -qx "Address = 10.8.0.1/24, fd42:42:42::1/64" "$T/wg/wg0.conf" && ok "server: an IPv6 address next to the IPv4 one" || bad "server address: $(grep Address "$T/wg/wg0.conf")"
grep -q "^PostUp = iptables .*; ip6tables -A FORWARD -i %i -j ACCEPT; .*ip6tables -t nat -A POSTROUTING -s fd42:42:42::/64 -o eth0 -j MASQUERADE$" "$T/wg/wg0.conf" \
  && grep -q "^PostDown = .*ip6tables -t nat -D POSTROUTING -s fd42:42:42::/64 -o eth0 -j MASQUERADE$" "$T/wg/wg0.conf" && ok "server: IPv6 forwarding and NAT66 for the tunnel's subnet (and taken down again)" || bad "post up/down"
grep -qx "AllowedIPs = 10.8.0.2/32, fd42:42:42::2/128" "$T/wg/wg0.conf" && ok "the existing peer gets the IPv6 address with its host number" || bad "peer: $(grep AllowedIPs "$T/wg/wg0.conf")"
[[ "$(val phone Address)" == "10.8.0.2/32, fd42:42:42::2/128" && "$(val phone AllowedIPs)" == "10.8.0.0/24, 192.168.1.0/24, fd42:42:42::/64, fd00:1:2:3::/64" ]] \
  && ok "split-tunnel client: its IPv6 address, the tunnel's and the LAN's IPv6 prefixes" || bad "phone: $(val phone Address) | $(val phone AllowedIPs)"
[[ "$(val laptop AllowedIPs)" == "0.0.0.0/0, ::/0" && "$(val laptop Address)" == "10.8.0.3/32, fd42:42:42::3/128" ]] && ok "full-tunnel client: its address; ::/0 stays as it was" || bad "laptop: $(val laptop AllowedIPs)"
grep -qx "net.ipv6.conf.all.forwarding = 1" "$T/sysctl/98-wireguard6.conf" && grep -qx "net.ipv6.conf.eth0.accept_ra = 2" "$T/sysctl/98-wireguard6.conf" \
  && ok "forwarding on, router advertisements still accepted on the uplink" || bad "sysctl"
[[ "$(stat -c %a "$T/wg/clients/phone.conf")" == 600 && "$(stat -c %a "$T/wg/wg0.conf")" == 600 ]] && ok "configs stay 0600 (private keys)" || bad "perms"
cp "$T/wg/wg0.conf" "$T/wg0.before"; cp "$T/wg/clients/phone.conf" "$T/phone.before"
wg6 WG_ADDRESS6=fd42:42:42::1/64
cmp -s "$T/wg0.before" "$T/wg/wg0.conf" && cmp -s "$T/phone.before" "$T/wg/clients/phone.conf" && ok "run again: nothing changes" || bad "not idempotent: $(diff "$T/wg0.before" "$T/wg/wg0.conf")"
printf '[Interface]\nAddress = 10.8.0.1/24\n' >"$T/wg/wg0.conf"; rm -f "$T/wg/clients/"*
wg6 WG_ADDRESS6=auto
a="$(sed -n 's/^Address = 10.8.0.1\/24, //p' "$T/wg/wg0.conf")"
[[ "$a" =~ ^fd[0-9a-f]{2}:[0-9a-f]{1,4}:[0-9a-f]{1,4}::1/64$ ]] && ok "auto: a unique local /64 of this machine's own ($a)" || bad "auto: $a"
set +e; wg6 WG_ADDRESS6=nonsense; r1=$?; wg6 WG_ADDRESS6=fd42::/64; r2=$?; set -e
[[ $r1 -ne 0 && $r2 -ne 0 ]] && ok "refused: not an address, or the network's own address" || bad "bad WG_ADDRESS6 accepted"

[[ $fail -eq 0 ]] && echo "VPN TESTS PASSED" || { echo "VPN TESTS FAILED"; cat "$T/out"; exit 1; }
