#!/usr/bin/env bash
# links: the connection manager: named network links (lan=wlan0 wan=eth0), which apps answer on which link, replies back out the link they came in on.
# shellcheck shell=bash
#
#   NET_LINKS="lan=wlan0 wan=eth0"   name your connections once; the rest of the config uses the names
#   EXPOSE_jellyfin="lan wan"        Jellyfin answers on both connections, nowhere else
#   EXPOSE_navidrome="lan"           Navidrome only at home
#
# sf-links (a service that starts before Docker) keeps it in place as addresses and routes change:
#   - one routing table per link, and replies leave through the link the request came in on
#     (connection marks), so a public request on the wired line is never answered over the Wi-Fi;
#   - exposed apps are published on all IPv4 addresses, and DOCKER-USER (Docker's published ports
#     bypass ufw) accepts new connections to them only from their links.
# The main routing table is never changed. NET_LINKS="" removes everything again.
# LINKS_ROOT (default empty) prefixes every path this module writes, for tests.

# the host port of each media app (what EXPOSE_<app> opens)
_links_port() {
  case "$1" in
    jellyfin) echo 8096 ;; navidrome) echo 4533 ;; audiobookshelf) echo 13378 ;; jellyseerr) echo 5055 ;; sonarr) echo 8989 ;; radarr) echo 7878 ;;
    lidarr) echo 8686 ;; prowlarr) echo 9696 ;; bazarr) echo 6767 ;; qbittorrent) echo 8080 ;; sabnzbd) echo 8085 ;;
    *) return 1 ;;
  esac
}

module_links() {
  cfg NET_LINKS ""
  local R="${LINKS_ROOT:-}" etc="${LINKS_ROOT:-}/etc/serverforge/links" sd="${LINKS_ROOT:-}/etc/systemd/system"

  if [[ -z "$NET_LINKS" ]]; then
    if [[ -f "$etc/links.env" ]]; then
      log "NET_LINKS is empty: removing the connection manager"
      if have systemctl; then run systemctl disable --now --quiet sf-links.service || true; fi
      [[ -x "$R/usr/local/sbin/sf-links" && "$DRY_RUN" != 1 ]] && SF_LINKS_ENV="$etc/links.env" "$R/usr/local/sbin/sf-links" down
      run rm -f "$etc/links.env" "$sd/sf-links.service"
    fi
    return 0
  fi

  # ---- check the settings
  local pair name dev names=" " n=0
  for pair in $NET_LINKS; do
    [[ "$pair" =~ ^([a-z][a-z0-9]{0,9})=([A-Za-z0-9._@-]{1,15})$ ]] || die "NET_LINKS: '$pair' is not name=interface (e.g. lan=wlan0)"
    name="${BASH_REMATCH[1]}" dev="${BASH_REMATCH[2]}"
    [[ "$names" != *" $name "* ]] || die "NET_LINKS: the name '$name' is used twice"
    names+="$name "; n=$((n + 1))
    if [[ -z "$R" ]] && ! ip link show dev "$dev" >/dev/null 2>&1; then warn "link $name: there is no interface $dev right now (it is used when it appears)"; fi
  done
  (( n <= 9 )) || die "NET_LINKS: at most 9 links"
  local var app want l expose=""
  for var in $(compgen -v EXPOSE_ || true); do
    app="${var#EXPOSE_}"; want="${!var}"
    [[ -n "$want" ]] || continue
    local port; port="$(_links_port "$app")" || die "$var: '$app' is not an app serverforge publishes (jellyfin, navidrome, jellyseerr, the *arr apps, qbittorrent, sabnzbd)"
    for l in $want; do [[ "$names" == *" $l "* ]] || die "$var: '$l' is not one of NET_LINKS ($(trim "$names"))"; done
    expose+="${expose:+ }$app=$port:${want// /,}"
  done

  pkg_install iptables python3 || warn "iptables/python3 missing: sf-links needs them"
  write_file "$R/usr/local/sbin/sf-links" 0755 <"$FORGE_DIR/links/sf-links"
  # the service runs "sf-links watch" for good: a new sf-links only takes over when it is restarted
  # (else the old one, still in memory, puts the old rules back at the next network event)
  local bin_changed=$FILE_CHANGED
  write_file "$etc/links.env" 0644 <<EOF
# managed by serverforge (links): rewritten on every run, set NET_LINKS / EXPOSE_<app> in your config
LINKS=$(printf '%q' "$NET_LINKS")
EXPOSE=$(printf '%q' "$expose")
EOF
  local env_changed=$FILE_CHANGED
  write_file "$sd/sf-links.service" 0644 <<'EOF'
# managed by serverforge (links)
[Unit]
Description=serverforge connection manager (named links, per-app reachability, return routing)
Wants=network-online.target
After=network-online.target
# the firewall rules for exposed apps must be there before Docker publishes their ports
Before=docker.service

[Service]
ExecStart=/usr/local/sbin/sf-links watch
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
  local unit_changed=$FILE_CHANGED
  if have systemctl; then
    [[ $unit_changed -eq 1 ]] && run systemctl daemon-reload
    run systemctl enable --now --quiet sf-links.service
    if [[ $env_changed -eq 1 || $unit_changed -eq 1 || $bin_changed -eq 1 ]]; then run systemctl restart sf-links.service; fi
  fi
  # apply once now as well, so what follows (the media module) finds it in place
  if [[ "$DRY_RUN" != 1 ]]; then SF_LINKS_ENV="$etc/links.env" "$R/usr/local/sbin/sf-links" apply >/dev/null || warn "sf-links apply reported a problem (see: sudo sf-links status)"; fi
  log "links: $NET_LINKS${expose:+; reachable: $expose}"
  return 0
}
