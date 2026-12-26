#!/usr/bin/env bash
# vpn: WireGuard server (keys, wg0, forwarding, ready-made client configs) or Tailscale (your LAN and apps on your tailnet).
# shellcheck shell=bash

module_vpn() {
  cfg VPN_TYPE "wireguard"
  cfg WG_INTERFACE "wg0"
  cfg WG_ADDRESS "10.8.0.1/24"
  cfg WG_PORT "51820"
  cfg TAILSCALE_AUTHKEY ""
  cfg TAILSCALE_ARGS ""         # more flags for tailscale up/set, e.g. "--accept-dns=false"
  cfg TAILSCALE_HOSTNAME ""     # the server's name in the tailnet (default: this host's name)
  cfg TAILSCALE_ROUTES ""       # "lan": your home network through it too (or CIDRs)
  cfg TAILSCALE_SERVE ""        # apps on https://<name>.<tailnet>.ts.net:<port>, tailnet only, e.g. "jellyfin seerr"
  cfg TAILSCALE_SSH "no"        # yes: Tailscale SSH (the tailnet's rules decide who logs in)
  cfg TAILSCALE_EXIT_NODE "no"  # yes: offer this server as an exit node
  cfg WG_CLIENTS ""             # space/comma separated device names, e.g. "phone laptop": configs + QR codes are generated
  cfg WG_ENDPOINT ""            # public host[:port] clients connect to (default: this network's public IP)
  cfg WG_CLIENT_DNS "1.1.1.1"
  cfg WG_FULL_TUNNEL "no"       # yes = clients send ALL traffic through the server
  cfg WG_ALLOWED_IPS ""         # what clients route through the tunnel (default: VPN subnet + this server's LAN)
  cfg WG_ADDRESS6 ""            # IPv6 in the tunnel too: "auto" (a ULA /64 of this machine's own) or e.g. fd42:42:42::1/64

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
  if [[ -n "$WG_ADDRESS6" && "$WG_ADDRESS6" != no ]]; then _vpn_wg6 "$dir" "$conf" "$iface"; fi
  return 0
}

# _vpn_wg6_net : WG6_ADDR (the server's, fd..::1/64), WG6_NET (fd..::/64), WG6_HOST (prefix for host N)
_vpn_wg6_net() {
  local spec="$WG_ADDRESS6" h out
  if [[ "$spec" == auto ]]; then
    h="$(sha256sum "${WG_MACHINE_ID:-/etc/machine-id}" 2>/dev/null | cut -c1-10)"
    [[ "$h" =~ ^[0-9a-f]{10}$ ]] || die "WG_ADDRESS6=auto needs /etc/machine-id; set a ULA like fd42:42:42::1/64 instead"
    spec="fd${h:0:2}:${h:2:4}:${h:6:4}::1/64"
  fi
  out="$(python3 - "$spec" <<'PY'
import ipaddress, sys
try:
    i = ipaddress.IPv6Interface(sys.argv[1])
except ValueError:
    sys.exit(1)
if not 48 <= i.network.prefixlen <= 112 or i.ip == i.network.network_address:
    sys.exit(1)
net = i.network
print(i.with_prefixlen, net.with_prefixlen, "-", "ula" if i.ip in ipaddress.ip_network("fc00::/7") else "global")
PY
)" || die "WG_ADDRESS6 must be auto or an IPv6 address with its prefix, e.g. fd42:42:42::1/64 (got '$WG_ADDRESS6')"
  read -r WG6_ADDR WG6_NET WG6_HOST h <<<"$out"
  [[ "$h" == ula ]] || warn "WG_ADDRESS6 $WG6_ADDR is not a unique local address (fd00::/8): the tunnel's clients get addresses of that public prefix"
}

# _vpn_wg6 DIR CONF IFACE : IPv6 in the tunnel: the server's address, forwarding and NAT66 (router
# advertisements still accepted on the uplink), an IPv6 address for every client (the same host number as
# its IPv4 one), and the clients' routes. Idempotent: run again, nothing changes.
_vpn_wg6() {
  local dir="$1" conf="$2" iface="$3" c lan6
  have python3 || pkg_install python3 || die "python3 is needed for WG_ADDRESS6"
  _vpn_wg6_net
  local sd="${WG_SYSCTL_DIR:-/etc/sysctl.d}"
  write_file "$sd/98-wireguard6.conf" 0644 <<EOF
# managed by serverforge (vpn): IPv6 in the WireGuard tunnel
net.ipv6.conf.all.forwarding = 1
# forwarding would stop this server from taking its own IPv6 route from the router's advertisements
net.ipv6.conf.$iface.accept_ra = 2
net.ipv6.conf.default.accept_ra = 2
EOF
  [[ "$DRY_RUN" == 1 || -n "${WG_ROOTLESS:-}" ]] || sysctl -p "$sd/98-wireguard6.conf" >/dev/null || warn "could not apply the IPv6 forwarding settings"
  [[ -f "$conf" ]] || { log "[dry-run] $conf: IPv6 $WG6_ADDR would be added once it exists"; return 0; }
  write_file "$conf" 0600 < <(_vpn_wg6_rewrite server "$conf" "$iface")
  local changed=$FILE_CHANGED
  lan6="$(lan_cidr6 | xargs | sed 's/ /, /g')"
  for c in "$dir"/clients/*.conf; do
    [[ -f "$c" ]] || continue
    write_file "$c" 0600 < <(_vpn_wg6_rewrite client "$c" "$iface" "$lan6")
    [[ "$FILE_CHANGED" -eq 1 ]] && log "client $(basename "$c" .conf): IPv6 added (import its config again on the device)"
  done
  if [[ $changed -eq 1 && "$DRY_RUN" != 1 ]] && ip link show "$WG_INTERFACE" >/dev/null 2>&1; then
    run systemctl restart "wg-quick@${WG_INTERFACE}" || warn "wg-quick@${WG_INTERFACE} did not restart with IPv6"
  fi
  ok "IPv6 in the tunnel: $WG6_NET (server $WG6_ADDR)"
}

# _vpn_wg6_rewrite server|client FILE IFACE [LAN6] : the file with its IPv6 parts (printed)
_vpn_wg6_rewrite() {
  python3 - "$1" "$2" "$3" "$WG6_ADDR" "$WG6_NET" "$WG6_HOST" "${4:-}" "${WG_ALLOWED_IPS:-}" <<'PY'
import ipaddress, re, sys
kind, path, iface, addr6, net6, _host6, lan6, custom = sys.argv[1:9]
def host6(n): return str(ipaddress.ip_network(net6)[int(n)])
lines = open(path).read().split("\n")
out, section, peer_v4 = [], None, None
def has6(v): return ":" in v
up6 = f"ip6tables -A FORWARD -i %i -j ACCEPT; ip6tables -A FORWARD -o %i -j ACCEPT; ip6tables -t nat -A POSTROUTING -s {net6} -o {iface} -j MASQUERADE"
down6 = up6.replace(" -A ", " -D ")
for line in lines:
    m = re.match(r"^\s*(\w+)\s*=\s*(.*)$", line)
    if line.strip().startswith("["):
        section = line.strip()
    if m and kind == "server" and section == "[Interface]":
        k, v = m.group(1), m.group(2)
        if k == "Address" and not any(has6(x) for x in v.split(",")):
            line = f"Address = {v}, {addr6}"
        elif k == "PostUp" and "ip6tables" not in v:
            line = f"PostUp = {v}; {up6}"
        elif k == "PostDown" and "ip6tables" not in v:
            line = f"PostDown = {v}; {down6}"
    elif m and kind == "server" and section == "[Peer]" and m.group(1) == "AllowedIPs":
        v = m.group(2)
        v4 = [x.strip() for x in v.split(",") if re.match(r"^\d+\.\d+\.\d+\.(\d+)/32$", x.strip())]
        if v4 and not any(has6(x) for x in v.split(",")):
            n = v4[0].split("/")[0].rsplit(".", 1)[1]
            line = f"AllowedIPs = {v}, {host6(n)}/128"
    elif m and kind == "client" and section == "[Interface]" and m.group(1) == "Address":
        v = m.group(2)
        v4 = re.match(r"^\d+\.\d+\.\d+\.(\d+)/32", v.strip())
        if v4 and not has6(v):
            line = f"Address = {v}, {host6(v4.group(1))}/128"
    elif m and kind == "client" and section == "[Peer]" and m.group(1) == "AllowedIPs" and not custom:
        v = m.group(2)
        parts = [x.strip() for x in v.split(",") if x.strip()]
        if "::/0" not in parts:   # split tunnel: the tunnel's IPv6 subnet and the home LAN's prefixes too
            for extra in [net6] + [x.strip() for x in lan6.split(",") if x.strip()]:
                if extra not in parts:
                    parts.append(extra)
            line = "AllowedIPs = " + ", ".join(parts)
    out.append(line)
sys.stdout.write("\n".join(out))
PY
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

# _vpn_tailscale : Tailscale from its signed repository; joins with TAILSCALE_AUTHKEY (through a root-only file,
# never a command line); TAILSCALE_ROUTES / _SERVE / _SSH / _EXIT_NODE as settings (tailscale set, when it is
# joined already); the firewall open on tailscale0 only. TAILSCALE_BIN / TAILSCALE_ETC / TAILSCALE_SYSCTL_DIR (tests).
_vpn_tailscale() {
  local ts="${TAILSCALE_BIN:-tailscale}" etc="${TAILSCALE_ETC:-/etc/serverforge/tailscale}" sysctl_dir="${TAILSCALE_SYSCTL_DIR:-/etc/sysctl.d}"
  local host="${TAILSCALE_HOSTNAME:-$(hostname -s 2>/dev/null || hostname)}"
  [[ "$host" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,62}$ ]] || die "TAILSCALE_HOSTNAME '$host' is not a host name (letters, digits, -)"
  [[ -z "$TAILSCALE_AUTHKEY" || "$TAILSCALE_AUTHKEY" =~ ^tskey-[A-Za-z0-9-]{10,}$ ]] || die "TAILSCALE_AUTHKEY does not look like a Tailscale key (tskey-auth-...)"
  [[ "$TAILSCALE_SSH" =~ ^(yes|no)$ && "$TAILSCALE_EXIT_NODE" =~ ^(yes|no)$ ]] || die "TAILSCALE_SSH and TAILSCALE_EXIT_NODE are yes or no"
  [[ "$TAILSCALE_ARGS" != *auth-key* ]] || die "TAILSCALE_ARGS: put the key in TAILSCALE_AUTHKEY (it goes through a root-only file, never a command line)"

  # the routes ("lan": this server's LAN subnets) and the apps to serve (from the apps this config runs)
  local routes="" r x serve="" name port apps
  for r in $TAILSCALE_ROUTES; do
    if [[ "$r" == lan ]]; then r="$(lan_cidr 2>/dev/null || true)"; [[ -n "$r" ]] || { warn "TAILSCALE_ROUTES=lan: no private LAN found here"; continue; }; fi
    for x in $r; do
      [[ "$x" =~ ^[0-9.]+/[0-9]{1,2}$|^[0-9a-fA-F:]+/[0-9]{1,3}$ ]] || die "TAILSCALE_ROUTES: '$x' is not a subnet (CIDR) or lan"
      routes+="${routes:+,}$x"
    done
  done
  if [[ -n "$TAILSCALE_SERVE" ]]; then
    # shellcheck disable=SC1091
    declare -F _dns_apps >/dev/null || . "$FORGE_DIR/modules/dns.sh"
    apps="$(_dns_apps)"
    for name in $TAILSCALE_SERVE; do
      port="$(awk -v n="$name" '$1 == n {print $2; exit}' <<<"$apps")"
      [[ -n "$port" ]] || die "TAILSCALE_SERVE: '$name' is not an app this config runs (these are: $(awk '{printf "%s ", $1}' <<<"$apps"))"
      serve+="${serve:+ }$name:$port"
    done
  fi

  # install from Tailscale's own signed repository (Debian, Ubuntu); elsewhere its install script
  if ! have tailscale && [[ -z "${TAILSCALE_BIN:-}" ]]; then
    local distro codename
    distro="$(. /etc/os-release 2>/dev/null && echo "${ID:-}")"; codename="$(. /etc/os-release 2>/dev/null && echo "${VERSION_CODENAME:-}")"
    if is_debian_family && [[ "$distro" =~ ^(debian|ubuntu|raspbian)$ && -n "$codename" ]]; then
      run install -m 0755 -d /usr/share/keyrings
      [[ -s /usr/share/keyrings/tailscale-archive-keyring.gpg ]] || run curl -fsSL "https://pkgs.tailscale.com/stable/$distro/$codename.noarmor.gpg" -o /usr/share/keyrings/tailscale-archive-keyring.gpg
      write_file /etc/apt/sources.list.d/tailscale.list 0644 <<EOF
# managed by serverforge (vpn: tailscale)
deb [signed-by=/usr/share/keyrings/tailscale-archive-keyring.gpg] https://pkgs.tailscale.com/stable/$distro $codename main
EOF
      pkg_install tailscale        # (it updates the package lists first)
    elif [[ "$DRY_RUN" == "1" ]]; then
      log "[dry-run] would install tailscale via its official install script"
    else
      curl -fsSL https://tailscale.com/install.sh | sh
    fi
  fi
  [[ -n "${TAILSCALE_BIN:-}" ]] || svc_enable_now tailscaled

  # forwarding, only when it routes the LAN or is an exit node
  if [[ -n "$routes" || "$TAILSCALE_EXIT_NODE" == yes ]]; then
    write_file "$sysctl_dir/99-serverforge-tailscale.conf" 0644 <<'EOF'
# managed by serverforge (vpn: tailscale): it routes the LAN (TAILSCALE_ROUTES) or is an exit node
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
EOF
    [[ "$FILE_CHANGED" -eq 1 && -z "${TAILSCALE_SYSCTL_DIR:-}" ]] && run sysctl -q -p "$sysctl_dir/99-serverforge-tailscale.conf"
  elif [[ -e "$sysctl_dir/99-serverforge-tailscale.conf" ]]; then
    run rm -f "$sysctl_dir/99-serverforge-tailscale.conf"
  fi

  run install -d -m 0700 "$etc"
  if [[ -n "$TAILSCALE_AUTHKEY" && "$DRY_RUN" != "1" ]]; then
    ( umask 077; write_file "$etc/authkey" 0600 <<<"$TAILSCALE_AUTHKEY" >/dev/null )
  fi
  # shellcheck disable=SC2206
  local flags=(--hostname="$host" --advertise-routes="$routes" --ssh="$([[ $TAILSCALE_SSH == yes ]] && echo true || echo false)"
               --advertise-exit-node="$([[ $TAILSCALE_EXIT_NODE == yes ]] && echo true || echo false)" $TAILSCALE_ARGS)
  if [[ "$DRY_RUN" == "1" ]]; then
    log "[dry-run] would join the tailnet as $host${routes:+, routing $routes}${serve:+, serving $serve}"
    return 0
  fi

  # joined already: only the settings; else join with the key file (or leave it to you)
  local state
  state="$("$ts" status --json 2>/dev/null | jq -r '.BackendState // empty' 2>/dev/null || true)"
  if [[ "$state" == Running ]]; then
    run "$ts" set "${flags[@]}"
  elif [[ -s "$etc/authkey" ]]; then
    run "$ts" up --auth-key="file:$etc/authkey" "${flags[@]}" || { warn "tailscale up failed (an expired or used-up key? make a new one in the admin console)"; return 1; }
  else
    warn "not in a tailnet yet: run  sudo tailscale up --hostname=$host  and open the address it prints (or set TAILSCALE_AUTHKEY)"
    return 0
  fi

  # the apps on the tailnet's HTTPS name, each on its own port; when the list changed, served anew
  local want have="" p
  want="$(tr ' ' '\n' <<<"$serve" | sed '/^$/d' | sort)"
  [[ -r "$etc/serve.list" ]] && have="$(cat "$etc/serve.list")"
  if [[ "$want" != "$have" ]]; then
    [[ -n "$have" ]] && run "$ts" serve reset
    for p in $serve; do
      run "$ts" serve --bg --https="${p##*:}" "http://127.0.0.1:${p##*:}" \
        || warn "could not serve ${p%%:*} (is HTTPS on for the tailnet? admin console > DNS > HTTPS Certificates)"
    done
    printf '%s\n' "$want" >"$etc/serve.list"
  fi

  # the firewall: what comes in on the tailnet's interface (the tailnet's own rules decide who gets there)
  if have ufw && ufw_active && ! ufw status | grep -q "on tailscale0"; then
    run ufw allow in on tailscale0 comment tailscale
  fi
  ok "in the tailnet as $host ($("$ts" ip -4 2>/dev/null | head -1 || true))"
  return 0
}
