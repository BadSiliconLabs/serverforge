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

[[ $fail -eq 0 ]] && echo "VPN TESTS PASSED" || { echo "VPN TESTS FAILED"; cat "$T/out"; exit 1; }
