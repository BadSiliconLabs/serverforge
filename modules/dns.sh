#!/usr/bin/env bash
# dns: DNS for your home network with ad blocking (AdGuard Home), names like jellyfin.home.arpa for your apps, optional HTTPS at home.
# shellcheck shell=bash
#
#   - AdGuard Home answers DNS on this server's LAN address (and the WireGuard address when the vpn
#     module runs one), never on every interface; ads and trackers are blocked for every device that
#     uses it; upstream queries go out encrypted (DNS-over-HTTPS);
#   - each app you have gets a name on the local domain (DNS_DOMAIN, default home.arpa, the name
#     reserved for home networks): jellyfin.home.arpa, photos.home.arpa, sonarr.home.arpa ...;
#   - LOCAL_HTTPS="yes": Caddy serves those names over HTTPS with certificates from its own local
#     authority; install its root certificate once per device (http://ca.<domain>/ offers it).
# The admin account is created through AdGuard's first-run API; its password is kept root-only.
# DNS_DOCKER / DNS_API (tests) override the docker command and the API address.

# _dns_apps : "name port" for each app this config runs (what gets a local name)
_dns_apps() {
  # the whole config's modules, not only the ones this run (-m) executes
  local cm="${SF_CONFIG_MODULES:-}" mm="${MODULES:-}"
  local m=",${cm// /},${mm// /}," s=",${MEDIA_SERVICES:-jellyfin,sonarr,radarr,prowlarr,qbittorrent,sabnzbd},"
  if [[ "$m" == *",media,"* ]]; then
    local pair
    for pair in jellyfin:8096 navidrome:4533 audiobookshelf:13378 jellyseerr:5055 sonarr:8989 radarr:7878 lidarr:8686 prowlarr:9696 bazarr:6767 qbittorrent:8080 sabnzbd:8085; do
      [[ "$s" == *",${pair%%:*},"* ]] && echo "${pair%%:*} ${pair##*:}"
    done
  fi
  [[ "$m" == *",photos,"* ]] && echo "photos ${PHOTOS_PORT:-2283}"
  [[ "$m" == *",dockerui,"* ]] && echo "portainer ${DOCKERUI_PORT:-9000}"
  echo "dns ${DNS_UI_PORT:-3000}"
  return 0
}

module_dns() {
  cfg MEDIA_CONFIG_ROOT "/srv/appdata"
  cfg DNS_DIR "$MEDIA_CONFIG_ROOT/adguard"
  cfg DNS_DOMAIN "home.arpa"
  cfg DNS_UPSTREAMS "https://dns.quad9.net/dns-query https://cloudflare-dns.com/dns-query"
  cfg DNS_UI_PORT "3000"
  cfg DNS_IMAGE "adguard/adguardhome:latest"
  cfg LOCAL_HTTPS "no"
  local docker="${DNS_DOCKER:-docker}" etc="${DNS_ETC:-/etc/serverforge/dns}"
  valid_hostname "$DNS_DOMAIN" || die "DNS_DOMAIN '$DNS_DOMAIN' is not a valid domain"
  [[ "$DNS_UI_PORT" =~ ^[0-9]+$ ]] || die "DNS_UI_PORT must be a number"

  # where to answer: the LAN address, plus the VPN's
  local lan wg="" ports
  lan="$(publish_ip lan)"
  if [[ -r /etc/wireguard/${WG_INTERFACE:-wg0}.conf ]]; then
    wg="$(sed -n 's/^[[:space:]]*Address[[:space:]]*=[[:space:]]*\([0-9.]*\).*/\1/p' "/etc/wireguard/${WG_INTERFACE:-wg0}.conf" | head -n1)"
  fi
  ports="\"$lan:53:53/udp\", \"$lan:53:53/tcp\""
  [[ -n "$wg" ]] && ports+=", \"$wg:53:53/udp\", \"$wg:53:53/tcp\""
  ports+=", \"127.0.0.1:$DNS_UI_PORT:3000\""

  if ! have docker && [[ -z "${DNS_DOCKER:-}" ]]; then
    log "docker not found; running docker module first"
    # shellcheck disable=SC1091
    . "$FORGE_DIR/modules/docker.sh"
    module_docker
  fi
  run install -d -m 0755 "$DNS_DIR" "$DNS_DIR/work" "$DNS_DIR/conf"
  write_file "$DNS_DIR/compose.yaml" 0644 <<EOF
# managed by serverforge (dns)
name: dns
services:
  adguard:
    image: $DNS_IMAGE
    restart: unless-stopped
    ports: [$ports]
    volumes:
      - $DNS_DIR/work:/opt/adguardhome/work
      - $DNS_DIR/conf:/opt/adguardhome/conf
EOF
  if [[ "$DRY_RUN" == 1 ]]; then
    log "[dry-run] would start AdGuard Home on $lan${wg:+ and $wg} port 53, and name the apps *.$DNS_DOMAIN"
    return 0
  fi
  "$docker" compose -f "$DNS_DIR/compose.yaml" up -d --remove-orphans

  # ---- first run: the admin account, through AdGuard's own setup API
  local api="${DNS_API:-http://127.0.0.1:$DNS_UI_PORT}" hdr pw
  run install -d -m 0700 "$etc"
  if [[ ! -s "$etc/admin-password" ]]; then ( umask 077; gen_secret 12 >"$etc/admin-password" ); fi
  pw="$(cat "$etc/admin-password")"
  wait_http "$api/" "${DNS_WAIT:-60}" "${DNS_SLEEP:-2}" || { warn "AdGuard Home did not come up on $api"; return 1; }
  # the setup endpoints only answer before the first-run setup is done
  if curl -fs -o /dev/null --max-time 10 "$api/control/install/get_addresses"; then
    log "AdGuard Home: first run, creating the admin"
    http_req POST "$api/control/install/configure" "" "$(P="$pw" jq -nc \
      '{web: {ip: "0.0.0.0", port: 3000}, dns: {ip: "0.0.0.0", port: 53}, username: "admin", password: $ENV.P}')" >/dev/null \
      || { warn "AdGuard Home: the first-run setup failed"; return 1; }
    wait_http "$api/" 30 1 || true
  fi
  hdr="$(mktemp)"; chmod 600 "$hdr"
  printf 'Authorization: Basic %s\n' "$(printf 'admin:%s' "$pw" | base64 -w0)" >"$hdr"
  # ---- upstreams: encrypted
  local up
  up="$(printf '%s\n' $DNS_UPSTREAMS | jq -Rnc '[inputs | select(. != "")]')"
  http_req POST "$api/control/dns_config" "$hdr" "$(jq -nc --argjson u "$up" '{upstream_dns: $u, bootstrap_dns: ["9.9.9.9", "1.1.1.1"]}')" >/dev/null \
    || { warn "AdGuard Home: could not set the upstream servers (log in with the password in $etc/admin-password?)"; rm -f "$hdr"; return 1; }
  # ---- local names: <app>.<domain> -> this server (ours are rewritten every run, others are kept)
  local have want name port fails=0
  have="$(http_req GET "$api/control/rewrite/list" "$hdr")" || { rm -f "$hdr"; return 1; }
  while read -r name port; do
    want="$name.$DNS_DOMAIN"
    if ! jq -e --arg d "$want" --arg a "$lan" 'any(.[]; .domain == $d and .answer == $a)' <<<"$have" >/dev/null; then
      # an old answer for the same name (the address changed) goes first
      jq -c --arg d "$want" '.[] | select(.domain == $d)' <<<"$have" | while read -r old; do
        http_req POST "$api/control/rewrite/delete" "$hdr" "$old" >/dev/null || true
      done
      http_req POST "$api/control/rewrite/add" "$hdr" "$(jq -nc --arg d "$want" --arg a "$lan" '{domain: $d, answer: $a}')" >/dev/null \
        && log "local name: $want -> $lan" || fails=$((fails + 1))
    fi
  done < <(_dns_apps; [[ "$LOCAL_HTTPS" == yes ]] && echo "ca 0")
  rm -f "$hdr"

  # ---- HTTPS at home: Caddy, certificates from its local authority
  if [[ "$LOCAL_HTTPS" == yes ]]; then
    have caddy || [[ -n "${CADDY_DIR:-}" ]] || { warn "LOCAL_HTTPS needs the caddy module"; return 1; }
    local sites="# managed by serverforge (dns): HTTPS for the local names, certificates from Caddy's own authority
"
    while read -r name port; do
      sites+="
$name.$DNS_DOMAIN {
	tls internal
	reverse_proxy 127.0.0.1:$port
}
"
    done < <(_dns_apps)
    # the root certificate, for installing on your devices (it is public; plain HTTP on purpose)
    sites+="
http://ca.$DNS_DOMAIN {
	root * /var/lib/caddy/.local/share/caddy/pki/authorities/local
	rewrite * /root.crt
	header Content-Type application/x-x509-ca-cert
	header Content-Disposition \"attachment; filename=serverforge-home-ca.crt\"
	file_server
}
"
    caddy_site local-names <<<"$sites" || fails=$((fails + 1))
  else
    caddy_site_remove local-names
  fi
  [[ $fails -eq 0 ]] || { warn "dns: $fails step(s) need attention"; return 1; }
  ok "DNS with ad blocking on $lan${wg:+ and $wg}; apps at *.$DNS_DOMAIN$( [[ "$LOCAL_HTTPS" == yes ]] && echo " over HTTPS")"
  return 0
}
