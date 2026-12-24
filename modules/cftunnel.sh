#!/usr/bin/env bash
# cftunnel: Cloudflare Tunnel: your apps reachable from the internet without opening a port (works behind CGNAT).
# shellcheck shell=bash
#
#   CFTUNNEL_TOKEN="eyJ..."   the tunnel's token (Cloudflare Zero Trust > Networks > Tunnels > create one,
#                             type cloudflared: the token is in the install command it shows)
# cloudflared runs as a container with host networking, so it reaches the apps on 127.0.0.1. WHAT is
# published, under which name, is set in Cloudflare (the tunnel's "Public hostnames"): nothing is
# reachable until you add a hostname there, and only what you add. The manual steps list the local
# address of each app to enter. Put Cloudflare Access in front of anything that is not meant for
# everyone. The token is kept root-only (/etc/serverforge/cftunnel/token.env), never in the compose file.
# CFTUNNEL_DIR / CFTUNNEL_ETC / CFTUNNEL_DOCKER (tests) move things.

module_cftunnel() {
  cfg CFTUNNEL_TOKEN ""
  cfg CFTUNNEL_IMAGE "cloudflare/cloudflared:2026.11.2"
  local dir="${CFTUNNEL_DIR:-/srv/appdata/cftunnel}" etc="${CFTUNNEL_ETC:-/etc/serverforge/cftunnel}" docker="${CFTUNNEL_DOCKER:-docker}"
  # the token: from the config, or the one already on the server
  if [[ -z "$CFTUNNEL_TOKEN" && -r "$etc/token.env" ]]; then
    CFTUNNEL_TOKEN="$(sed -n 's/^TUNNEL_TOKEN=//p' "$etc/token.env")"
  fi
  [[ -n "$CFTUNNEL_TOKEN" || "$DRY_RUN" == 1 ]] || die "CFTUNNEL_TOKEN is empty: create a tunnel in Cloudflare Zero Trust > Networks > Tunnels (type cloudflared) and copy its token"
  [[ -z "$CFTUNNEL_TOKEN" || "$CFTUNNEL_TOKEN" =~ ^[A-Za-z0-9_=-]{40,}$ ]] || die "CFTUNNEL_TOKEN does not look like a tunnel token (a long base64 string starting with eyJ)"
  [[ "$CFTUNNEL_IMAGE" =~ ^[A-Za-z0-9./:@_-]+$ ]] || die "CFTUNNEL_IMAGE is not an image name"
  if ! have docker && [[ -z "${CFTUNNEL_DOCKER:-}" ]]; then
    # shellcheck disable=SC1091
    . "$FORGE_DIR/modules/docker.sh"; module_docker
  fi
  run install -d -m 0700 "$etc"
  run install -d -m 0755 "$dir"
  [[ "$DRY_RUN" == 1 ]] || ( umask 077; write_file "$etc/token.env" 0600 <<<"TUNNEL_TOKEN=$CFTUNNEL_TOKEN" >/dev/null )
  write_file "$dir/compose.yaml" 0644 <<EOF
# managed by serverforge (cftunnel). What is published is set in Cloudflare (the tunnel's public hostnames).
name: cftunnel
services:
  cloudflared:
    image: $CFTUNNEL_IMAGE
    restart: unless-stopped
    network_mode: host
    command: tunnel --no-autoupdate --metrics 127.0.0.1:20241 run
    env_file: ["$etc/token.env"]
EOF
  if [[ "$DRY_RUN" == 1 ]]; then log "[dry-run] would start cloudflared (nothing is published until you add hostnames in Cloudflare)"; return 0; fi
  "$docker" compose -f "$dir/compose.yaml" config -q || { warn "generated compose file is invalid: $dir/compose.yaml"; return 1; }
  "$docker" compose -f "$dir/compose.yaml" up -d --remove-orphans
  # connected? /ready answers 200 only once Cloudflare accepted the tunnel (a bad token never gets there;
  # the connection counters count attempts too). Not up yet = curl fails: a reason to wait, not to stop
  local _i n="" r
  for _i in $(seq 1 "${CFTUNNEL_WAIT:-30}"); do
    r="$(curl -s --max-time 2 -w '\n%{http_code}' http://127.0.0.1:20241/ready 2>/dev/null || true)"
    if [[ "${r##*$'\n'}" == 200 ]]; then n="$(jq -r '.readyConnections // empty' <<<"${r%$'\n'*}" 2>/dev/null || true)"; n="${n:-1}"; break; fi
    sleep "${CFTUNNEL_SLEEP:-2}"
  done
  if [[ -n "$n" && "$n" != 0 ]]; then
    ok "Cloudflare Tunnel connected ($n connection(s)). Add public hostnames in Cloudflare to publish apps."
  else
    warn "cloudflared started but is not connected to Cloudflare yet (check the token: docker logs cftunnel-cloudflared-1)"
    return 1
  fi
  return 0
}

remove_cftunnel() { return 0; }   # setup.sh --remove: the container and its files go with the manifest; the token stays like every secret
