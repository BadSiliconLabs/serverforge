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
  cfg CFTUNNEL_HOSTS ""
  cfg CFTUNNEL_ZONE ""
  cfg CFTUNNEL_API_TOKEN ""
  local dir="${CFTUNNEL_DIR:-/srv/appdata/cftunnel}" etc="${CFTUNNEL_ETC:-/etc/serverforge/cftunnel}" docker="${CFTUNNEL_DOCKER:-docker}"
  # the token: from the config, or the one already on the server
  if [[ -z "$CFTUNNEL_TOKEN" && -r "$etc/token.env" ]]; then
    CFTUNNEL_TOKEN="$(sed -n 's/^TUNNEL_TOKEN=//p' "$etc/token.env")"
  fi
  # the API token too (CFTUNNEL_HOSTS): from the config, or kept on the server from an earlier run
  if [[ -z "$CFTUNNEL_API_TOKEN" && -r "$etc/api-token" ]]; then CFTUNNEL_API_TOKEN="$(cat "$etc/api-token")"; fi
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
  [[ "$DRY_RUN" == 1 || -z "$CFTUNNEL_API_TOKEN" ]] || ( umask 077; write_file "$etc/api-token" 0600 <<<"$CFTUNNEL_API_TOKEN" >/dev/null )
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
  # the hostnames to publish (checked before anything runs)
  local hosts=""
  [[ -z "$CFTUNNEL_HOSTS" ]] || hosts="$(_cftunnel_wanted)" || return 1
  if [[ "$DRY_RUN" == 1 ]]; then
    log "[dry-run] would start cloudflared$([[ -n "$hosts" ]] && echo " and publish: $(awk '{printf "%s ", $2}' <<<"$hosts")" || echo " (nothing is published until you add hostnames in Cloudflare)")"
    return 0
  fi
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
    ok "Cloudflare Tunnel connected ($n connection(s))."
    if [[ -n "$CFTUNNEL_HOSTS" || -s "$etc/hosts" ]]; then _cftunnel_publish "$hosts" || return 1
    else log "add public hostnames in Cloudflare (or CFTUNNEL_HOSTS) to publish apps"; fi
  else
    warn "cloudflared started but is not connected to Cloudflare yet (check the token: docker logs cftunnel-cloudflared-1)"
    return 1
  fi
  return 0
}

# _cftunnel_wanted : "app hostname port" per line, from CFTUNNEL_HOSTS (apps this config runs only)
_cftunnel_wanted() {
  # shellcheck disable=SC1091
  declare -F _dns_apps >/dev/null || . "$FORGE_DIR/modules/dns.sh"
  local apps e app host port; apps="$(_dns_apps)"
  [[ "$CFTUNNEL_API_TOKEN" =~ ^[A-Za-z0-9_-]{30,}$ ]] || { warn "CFTUNNEL_HOSTS needs CFTUNNEL_API_TOKEN (a Cloudflare API token: Account > Cloudflare Tunnel > Edit, Zone > DNS > Edit)"; return 1; }
  for e in $CFTUNNEL_HOSTS; do
    app="${e%%=*}"; host="${e#*=}"; [[ "$e" == *=* ]] || host="$app.$CFTUNNEL_ZONE"
    [[ "$e" == *=* || -n "$CFTUNNEL_ZONE" ]] || { warn "CFTUNNEL_HOSTS: '$e' has no hostname: write $e=name.example.com or set CFTUNNEL_ZONE"; return 1; }
    valid_hostname "$host" && [[ "$host" == *.*.* || "$host" == *.* ]] || { warn "CFTUNNEL_HOSTS: '$host' is not a hostname"; return 1; }
    port="$(awk -v n="$app" '$1 == n {print $2; exit}' <<<"$apps")"
    [[ -n "$port" ]] || { warn "CFTUNNEL_HOSTS: '$app' is not an app this config runs (these are: $(awk '{printf "%s ", $1}' <<<"$apps"))"; return 1; }
    echo "$app $host $port"
  done
}

# _cf_api METHOD PATH [JSON] : Cloudflare's API; the token goes in a header read from a 0600 file, never argv
_cf_api() {
  local h out
  h="$(mktemp)"; chmod 600 "$h"; printf 'Authorization: Bearer %s\n' "$CFTUNNEL_API_TOKEN" >"$h"
  out="$(curl -sS --max-time 30 -X "$1" -H @"$h" -H 'Content-Type: application/json' ${3:+--data-binary "$3"} "${CFTUNNEL_API:-https://api.cloudflare.com/client/v4}$2" 2>&1)" || true
  rm -f "$h"
  if [[ "$(jq -r '.success // false' <<<"$out" 2>/dev/null)" != true ]]; then
    warn "Cloudflare API $1 ${2%%\?*}: $(jq -r '[.errors[]?.message] | join("; ")' <<<"$out" 2>/dev/null || echo "${out:0:200}")"
    return 1
  fi
  printf '%s' "$out"
}

# _cftunnel_publish "app host port\n..." : the tunnel's public hostnames = exactly these; their DNS records
_cftunnel_publish() {
  local want="$1" etc="${CFTUNNEL_ETC:-/etc/serverforge/cftunnel}" acct tun target ingress app host port zone zid rec
  [[ "$CFTUNNEL_API_TOKEN" =~ ^[A-Za-z0-9_-]{30,}$ ]] || { warn "unpublishing the hostnames serverforge set needs CFTUNNEL_API_TOKEN"; return 1; }
  # the token is base64 JSON: {"a": account, "t": tunnel, "s": secret}
  acct="$( (base64 -d 2>/dev/null <<<"$CFTUNNEL_TOKEN"; true) | jq -r '.a // empty' 2>/dev/null || true)"
  tun="$( (base64 -d 2>/dev/null <<<"$CFTUNNEL_TOKEN"; true) | jq -r '.t // empty' 2>/dev/null || true)"
  [[ "$acct" =~ ^[A-Za-z0-9]+$ && "$tun" =~ ^[A-Za-z0-9-]+$ ]] || { warn "cannot read the account and tunnel from CFTUNNEL_TOKEN"; return 1; }
  target="$tun.cfargotunnel.com"
  ingress="$(while read -r app host port; do [[ -n "$host" ]] && jq -nc --arg h "$host" --arg s "http://127.0.0.1:$port" '{hostname:$h,service:$s}'; done <<<"$want" \
             | jq -sc '. + [{service:"http_status:404"}] | {config:{ingress:.}}')"
  _cf_api PUT "/accounts/$acct/cfd_tunnel/$tun/configurations" "$ingress" >/dev/null || return 1
  # DNS: a CNAME to the tunnel for each; never over a record that points elsewhere
  touch "$etc/hosts"; chmod 600 "$etc/hosts"
  while read -r app host port; do
    [[ -n "$host" ]] || continue
    zone="$(_cftunnel_zone "$host")" || return 1
    zid="${zone%% *}"
    rec="$(_cf_api GET "/zones/$zid/dns_records?name=$host" | jq -c '.result[0] // empty')" || return 1
    if [[ -z "$rec" ]]; then
      _cf_api POST "/zones/$zid/dns_records" "$(jq -nc --arg n "$host" --arg c "$target" '{type:"CNAME",name:$n,content:$c,proxied:true,comment:"managed by serverforge (cftunnel)"}')" >/dev/null || return 1
      log "published $app at https://$host"
    elif [[ "$(jq -r '.type + " " + .content' <<<"$rec")" != "CNAME $target" ]]; then
      warn "$host already has a DNS record ($(jq -r '.type + " " + .content' <<<"$rec")): left as it is, so $app is not reachable there"
      continue
    fi
    grep -qx "$host $zid" "$etc/hosts" || echo "$host $zid" >>"$etc/hosts"
  done <<<"$want"
  # hostnames taken out of the list: their records go (only ours: a CNAME to this tunnel)
  local h z left=""
  while read -r h z; do
    [[ -n "$h" ]] || continue
    if awk '{print $2}' <<<"$want" | grep -qx "$h"; then left+="$h $z"$'\n'; continue; fi
    rec="$(_cf_api GET "/zones/$z/dns_records?name=$h" | jq -c '.result[0] // empty')" || { left+="$h $z"$'\n'; continue; }
    if [[ -n "$rec" && "$(jq -r '.type + " " + .content' <<<"$rec")" == "CNAME $target" ]]; then
      _cf_api DELETE "/zones/$z/dns_records/$(jq -r .id <<<"$rec")" >/dev/null && log "unpublished https://$h"
    fi
  done <"$etc/hosts"
  printf '%s' "$left" >"$etc/hosts"
  ok "public hostnames: $(awk 'NF {printf "%s ", $2}' <<<"$want")"
  return 0
}

# _cftunnel_zone HOST : "zone_id zone_name" of the longest suffix of HOST that is a zone in the account
_cftunnel_zone() {
  local cand="$1" r
  while [[ "$cand" == *.* ]]; do
    r="$(_cf_api GET "/zones?name=$cand" | jq -r '.result[0] | select(.id) | .id + " " + .name')" || return 1
    [[ -n "$r" ]] && { echo "$r"; return 0; }
    cand="${cand#*.}"
  done
  warn "no Cloudflare zone for $1 in this account (CFTUNNEL_ZONE, or add the domain to Cloudflare)"
  return 1
}

remove_cftunnel() { return 0; }   # setup.sh --remove: the container and its files go with the manifest; the token stays like every secret
