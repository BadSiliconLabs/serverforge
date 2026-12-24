#!/usr/bin/env bash
# ddns: dynamic DNS: keeps a name (DuckDNS or Cloudflare) pointing at this home's public address, every 5 minutes.
# shellcheck shell=bash
#
#   DDNS_PROVIDER="duckdns"     DDNS_DOMAINS="myhome"          (myhome.duckdns.org) DDNS_TOKEN=<duckdns token>
#   DDNS_PROVIDER="cloudflare"  DDNS_DOMAINS="home.example.com" DDNS_TOKEN=<API token: Zone > DNS > Edit>
#   DDNS_PROXIED="no"           cloudflare only: "yes" puts the name behind Cloudflare's proxy (web only)
# The token goes to /etc/serverforge/ddns/ddns.env (root-only). The address is checked with two services
# that must agree; a private address (CGNAT) is refused with an explanation. A failed update fails
# sf-ddns.service, which sf-health (notify module) reports. Use the name for WG_ENDPOINT, *_DOMAIN ...
# DDNS_ROOT (default empty) prefixes every path this module writes, for tests.

module_ddns() {
  cfg DDNS_PROVIDER ""
  cfg DDNS_DOMAINS ""
  cfg DDNS_TOKEN ""
  cfg DDNS_PROXIED "no"
  local R="${DDNS_ROOT:-}" etc d
  etc="$R/etc/serverforge/ddns"
  [[ "$DDNS_PROVIDER" =~ ^(duckdns|cloudflare)$ ]] || die "DDNS_PROVIDER must be duckdns or cloudflare"
  [[ -n "$DDNS_DOMAINS" ]] || die "DDNS_DOMAINS is empty (duckdns: your subdomain, e.g. myhome; cloudflare: home.example.com)"
  for d in $DDNS_DOMAINS; do
    valid_hostname "$d" || die "DDNS_DOMAINS: '$d' is not a valid name"
    [[ "$DDNS_PROVIDER" != cloudflare || "$d" == *.* ]] || die "DDNS_DOMAINS: '$d' needs its zone (e.g. home.example.com)"
  done
  [[ "$DDNS_PROXIED" =~ ^(yes|no)$ ]] || die "DDNS_PROXIED must be yes or no"
  # the token: from the config, or the one already on the server
  if [[ -z "$DDNS_TOKEN" && -r "$etc/ddns.env" ]]; then
    DDNS_TOKEN="$( ( set +u; . "$etc/ddns.env"; printf '%s' "${DDNS_TOKEN:-}" ) )"
  fi
  [[ -n "$DDNS_TOKEN" || "$DRY_RUN" == 1 ]] || die "DDNS_TOKEN is empty (duckdns: on duckdns.org after signing in; cloudflare: My Profile > API Tokens, Zone > DNS > Edit)"
  [[ -z "$DDNS_TOKEN" || "$DDNS_TOKEN" =~ ^[A-Za-z0-9_.-]+$ ]] || die "DDNS_TOKEN has characters no provider uses"
  pkg_install curl jq

  run install -d -m 0700 "$etc"
  local changed=0
  write_file "$etc/ddns.env" 0600 <<EOF
# managed by serverforge (ddns): set DDNS_* in your config and re-run to change
DDNS_PROVIDER=$DDNS_PROVIDER
DDNS_DOMAINS="$DDNS_DOMAINS"
DDNS_TOKEN=${DDNS_TOKEN:-<from your config>}
DDNS_PROXIED=$DDNS_PROXIED
EOF
  [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
  write_file "$R/usr/local/sbin/sf-ddns" 0755 <"$FORGE_DIR/ddns/sf-ddns"
  write_file "$R/etc/systemd/system/sf-ddns.service" 0644 <<'EOF'
# managed by serverforge (ddns)
[Unit]
Description=serverforge: keep the dynamic DNS name on this home's public address
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/sf-ddns
EOF
  [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
  write_file "$R/etc/systemd/system/sf-ddns.timer" 0644 <<'EOF'
# managed by serverforge (ddns)
[Unit]
Description=serverforge: check the public address every 5 minutes

[Timer]
OnBootSec=1min
OnUnitActiveSec=5min

[Install]
WantedBy=timers.target
EOF
  [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
  if [[ -z "$R" && "$DRY_RUN" != 1 ]] && have systemctl; then
    [[ $changed -eq 1 ]] && run systemctl daemon-reload
    run systemctl enable --now --quiet sf-ddns.timer
  fi
  [[ "$DRY_RUN" == 1 ]] && { log "[dry-run] would point $DDNS_DOMAINS at this home's public address ($DDNS_PROVIDER)"; return 0; }
  # the first update now, so a mistake shows up in this run and not in a journal later
  local out force=()
  [[ $changed -eq 1 ]] && force=(--force)
  if out="$(SF_DDNS_ENV="$etc/ddns.env" SF_DDNS_STATE="${DDNS_STATE:-$R/var/lib/serverforge/ddns}" "$R/usr/local/sbin/sf-ddns" "${force[@]}" 2>&1)"; then
    [[ -n "$out" ]] && log "${out#sf-ddns: }"
    ok "dynamic DNS: $DDNS_DOMAINS follows this home's public address ($DDNS_PROVIDER, every 5 minutes)"
  else
    warn "${out#sf-ddns: }"
    return 1
  fi
  return 0
}
