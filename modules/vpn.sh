#!/usr/bin/env bash
# vpn: WireGuard server (keys, wg0, forwarding, ready-made client configs) or Tailscale.
# shellcheck shell=bash

module_vpn() {
  cfg VPN_TYPE "wireguard"
  cfg WG_INTERFACE "wg0"
  cfg WG_ADDRESS "10.8.0.1/24"
  cfg WG_PORT "51820"
  cfg TAILSCALE_AUTHKEY ""
  cfg TAILSCALE_ARGS ""
  cfg WG_CLIENTS ""             # space/comma separated device names, e.g. "phone laptop": configs + QR codes are generated
  cfg WG_ENDPOINT ""            # public host[:port] clients connect to (default: this network's public IP)
  cfg WG_CLIENT_DNS "1.1.1.1"
  cfg WG_FULL_TUNNEL "no"       # yes = clients send ALL traffic through the server
  cfg WG_ALLOWED_IPS ""         # what clients route through the tunnel (default: VPN subnet + this server's LAN)

  case "$VPN_TYPE" in
    wireguard) _vpn_wireguard ;;
    tailscale) _vpn_tailscale ;;
    *) die "unknown VPN_TYPE: $VPN_TYPE (wireguard|tailscale)" ;;
  esac
}

_vpn_wireguard() {
  [[ "$WG_ADDRESS" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]] || die "WG_ADDRESS must look like 10.8.0.1/24"
  [[ "$WG_INTERFACE" =~ ^[A-Za-z0-9_-]{1,15}$ ]] || die "invalid WG_INTERFACE: $WG_INTERFACE"
  pkg_install wireguard wireguard-tools || pkg_install wireguard-tools
  # wg-quick's PostUp below uses iptables (minimal Debian does not ship it)
  is_debian_family && { have iptables || pkg_install iptables; }

  local dir=/etc/wireguard conf="/etc/wireguard/${WG_INTERFACE}.conf"
  run install -d -m 700 "$dir"

  if [[ ! -f "$dir/server.key" ]]; then
    log "generating server keypair"
    if [[ "$DRY_RUN" != "1" ]]; then
      (umask 077; wg genkey | tee "$dir/server.key" | wg pubkey >"$dir/server.pub")
    fi
  fi

  local iface
  iface="$(primary_iface)"
  iface="${iface:-eth0}"

  # IP forwarding for routing client traffic
  write_file /etc/sysctl.d/98-wireguard.conf 0644 <<'EOF'
net.ipv4.ip_forward = 1
EOF
  [[ "$DRY_RUN" == "1" ]] || sysctl -p /etc/sysctl.d/98-wireguard.conf >/dev/null

  if [[ ! -f "$conf" ]]; then
    if [[ "$DRY_RUN" == "1" ]]; then
      log "[dry-run] would write $conf"
    else
      local key
      key="$(cat "$dir/server.key")"
      (umask 077; cat >"$conf" <<EOF
# managed by serverforge. Clients are added below by WG_CLIENTS (or by hand as [Peer] blocks).
[Interface]
Address = $WG_ADDRESS
ListenPort = $WG_PORT
PrivateKey = $key
PostUp = iptables -A FORWARD -i %i -j ACCEPT; iptables -A FORWARD -o %i -j ACCEPT; iptables -t nat -A POSTROUTING -o $iface -j MASQUERADE
PostDown = iptables -D FORWARD -i %i -j ACCEPT; iptables -D FORWARD -o %i -j ACCEPT; iptables -t nat -D POSTROUTING -o $iface -j MASQUERADE
EOF
)
      log "wrote $conf"
    fi
  else
    log "$conf exists; leaving its [Interface] untouched"
  fi

  svc_enable_now "wg-quick@${WG_INTERFACE}"

  if is_debian_family && have ufw; then
    run ufw allow "${WG_PORT}/udp" comment 'wireguard'
  elif have firewall-cmd && firewall-cmd --state >/dev/null 2>&1; then
    run firewall-cmd --permanent --add-port="${WG_PORT}/udp"
    run firewall-cmd --reload
  fi

  if [[ -f "$dir/server.pub" ]]; then
    ok "server public key: $(cat "$dir/server.pub")"
  fi
  if [[ -n "${WG_CLIENTS//[ ,]/}" ]]; then _vpn_wg_clients "$dir" "$conf"; fi
  return 0
}

# where clients should connect: WG_ENDPOINT, else this network's public address
_vpn_endpoint() {
  local ep="$WG_ENDPOINT" ip
  if [[ -z "$ep" ]]; then
    ip="$(server_ip)"
    if [[ "$ip" == "<server-ip>" ]] || ipv4_is_private "$ip"; then
      local pub
      pub="$(public_ipv4)"
      if [[ -n "$pub" ]]; then
        log "this server is behind NAT ($ip); clients will connect to the public address $pub (forward UDP $WG_PORT to $ip on your router; set WG_ENDPOINT to a DNS name if that address changes)" >&2
        ip="$pub"
      else
        warn "could not find this network's public IP; client configs point at $ip. Set WG_ENDPOINT to your public IP or DNS name."
      fi
    fi
    ep="$ip"
  fi
  [[ "$ep" == *:* ]] || ep="$ep:$WG_PORT"
  printf '%s' "$ep"
}

# Generate a keypair + preshared key per client, register the peer, write a ready-to-import config (and QR).
_vpn_wg_clients() {
  local dir="$1" conf="$2" name base prefix next used spub endpoint allowed lan
  if [[ "$DRY_RUN" == "1" ]]; then log "[dry-run] would generate WireGuard clients: ${WG_CLIENTS}"; return 0; fi
  have qrencode || pkg_install qrencode || true
  install -d -m 700 "$dir/clients"
  spub="$(cat "$dir/server.pub")"
  base="${WG_ADDRESS%/*}"; prefix="${base%.*}"
  endpoint="$(_vpn_endpoint)"
  if [[ -n "$WG_ALLOWED_IPS" ]]; then
    allowed="$WG_ALLOWED_IPS"
  elif is_true "$WG_FULL_TUNNEL"; then
    allowed="0.0.0.0/0, ::/0"
  else
    allowed="$(cidr_network "$WG_ADDRESS")"
    lan="$(lan_cidr)"
    [[ -n "$lan" ]] && allowed+=", $lan"   # reach the home LAN (NAS, router...) through the tunnel
  fi
  for name in ${WG_CLIENTS//,/ }; do
    [[ "$name" =~ ^[A-Za-z0-9_-]{1,32}$ ]] || { warn "skipping invalid client name '$name'"; continue; }
    if [[ -f "$dir/clients/$name.conf" ]]; then log "client '$name' already exists ($dir/clients/$name.conf)"; continue; fi
    # next address after the highest one in use (server included)
    used="$(grep -ohE "${prefix//./\\.}\.[0-9]+/32" "$conf" "$dir"/clients/*.conf 2>/dev/null | cut -d/ -f1 | sed 's/.*\.//' | sort -n | tail -1)" || used=""
    next=$(( ${used:-${base##*.}} + 1 ))
    [[ $next -le 254 ]] || { warn "no free address left for '$name'"; continue; }
    local priv pub psk
    priv="$(wg genkey)"; pub="$(printf '%s' "$priv" | wg pubkey)"; psk="$(wg genpsk)"
    ( umask 077
      cat >"$dir/clients/$name.conf" <<EOF
[Interface]
PrivateKey = $priv
Address = $prefix.$next/32
DNS = $WG_CLIENT_DNS

[Peer]
PublicKey = $spub
PresharedKey = $psk
Endpoint = $endpoint
AllowedIPs = $allowed
PersistentKeepalive = 25
EOF
      printf '\n# serverforge-client: %s\n[Peer]\nPublicKey = %s\nPresharedKey = %s\nAllowedIPs = %s.%s/32\n' "$name" "$pub" "$psk" "$prefix" "$next" >>"$conf" )
    ok "WireGuard client '$name' = $prefix.$next  ->  $dir/clients/$name.conf"
    # the QR code holds the client's private key: show it on the terminal only, never in the log
    if have qrencode && ( : >/dev/tty ) 2>/dev/null; then
      { echo "Scan this with the WireGuard app for '$name':"; qrencode -t ansiutf8 <"$dir/clients/$name.conf"; } >/dev/tty || true
    fi
  done
  # apply without dropping existing sessions
  if ip link show "$WG_INTERFACE" >/dev/null 2>&1; then
    bash -c 'wg syncconf "$1" <(wg-quick strip "$1")' _ "$WG_INTERFACE" || warn "could not hot-reload; run: sudo systemctl restart wg-quick@$WG_INTERFACE"
  fi
}

_vpn_tailscale() {
  if ! have tailscale; then
    if [[ "$DRY_RUN" == "1" ]]; then
      log "[dry-run] would install tailscale via its official install script"
    else
      curl -fsSL https://tailscale.com/install.sh | sh
    fi
  fi
  svc_enable_now tailscaled

  if [[ "$DRY_RUN" != "1" ]] && ! tailscale status >/dev/null 2>&1; then
    if [[ -n "$TAILSCALE_AUTHKEY" ]]; then
      # the key goes through a root-only file, never the command line (visible in ps)
      local kf
      kf="$(mktemp)"; chmod 600 "$kf"
      printf '%s' "$TAILSCALE_AUTHKEY" >"$kf"
      # shellcheck disable=SC2086
      tailscale up --auth-key="file:$kf" $TAILSCALE_ARGS || { rm -f "$kf"; die "tailscale up failed"; }
      rm -f "$kf"
    else
      warn "no TAILSCALE_AUTHKEY set. Finish login manually: sudo tailscale up $TAILSCALE_ARGS"
    fi
  fi
  return 0
}
