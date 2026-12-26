#!/usr/bin/env bash
# gateway: one login for the serverforge app (username + password + a keyfile per device): status, media, the web apps signed in, approved server changes.
# shellcheck shell=bash
#
#   GATEWAY_USERS="admin:admin maria:family"   accounts (admin = everything, family = media only); their
#                                             passwords are generated once: /etc/serverforge/gateway/passwords.env
#   GATEWAY_DEVICES="admin:phone maria:tablet"  a keyfile for each (/etc/serverforge/gateway/keys/): move it to
#                                             that device (or scan its QR code in the app), then delete it here
#   GATEWAY_DOMAIN=""      a public name with a real certificate (Caddy); else the app reaches it at home as
#                          https://gateway.<DNS_DOMAIN> (dns module with LOCAL_HTTPS), the local certificate
#                          authority's fingerprint written into each keyfile so the app trusts exactly this server
#   GATEWAY_URL=""         or say where the app finds it (e.g. a Cloudflare Tunnel or Tailscale name)
#   GATEWAY_PORT="8890"    on 127.0.0.1 only: HTTPS comes from Caddy
#   GATEWAY_SSH="yes"      admins open an SSH terminal in the app: the gateway carries it to sshd here, sshd
#                          still checks the login; each device's key (added from the app, with the password)
#                          is accepted only through the gateway (from="127.0.0.1") and goes when it is revoked
# The gateway runs setup.sh for approved changes, so it runs as root; it listens on 127.0.0.1 only.
# GATEWAY_ROOT (tests) prefixes what it writes; GATEWAY_PY the python that runs sf-gateway.

module_gateway() {
  cfg GATEWAY_USERS "${ADMIN_USER:-admin}:admin"
  cfg GATEWAY_DEVICES ""
  cfg GATEWAY_DOMAIN ""
  cfg GATEWAY_URL ""
  cfg GATEWAY_PORT "8890"
  cfg GATEWAY_SSH "yes"
  [[ "$GATEWAY_SSH" =~ ^(yes|no)$ ]] || die "GATEWAY_SSH must be yes or no"
  local R="${GATEWAY_ROOT:-}" etc py="${GATEWAY_PY:-python3}" u role d
  etc="$R/etc/serverforge/gateway"
  [[ "$GATEWAY_PORT" =~ ^[0-9]+$ ]] || die "GATEWAY_PORT must be a port number"
  [[ -z "$GATEWAY_DOMAIN" ]] || valid_hostname "$GATEWAY_DOMAIN" || die "GATEWAY_DOMAIN '$GATEWAY_DOMAIN' is not a valid name"
  for u in $GATEWAY_USERS; do
    [[ "$u" =~ ^[a-z][a-z0-9._-]{0,31}:(admin|family)$ ]] || die "GATEWAY_USERS: '$u' is not name:admin or name:family"
  done
  for d in $GATEWAY_DEVICES; do
    [[ "$d" =~ ^[a-z][a-z0-9._-]{0,31}:[a-z][a-z0-9._-]{0,31}$ ]] || die "GATEWAY_DEVICES: '$d' is not user:device (e.g. admin:phone)"
    [[ " $GATEWAY_USERS " == *" ${d%%:*}:"* ]] || die "GATEWAY_DEVICES: '${d%%:*}' is not in GATEWAY_USERS"
  done
  [[ -n "$R" ]] || pkg_install python3-cryptography qrencode git jq || die "python3-cryptography is needed"

  # where the app finds it, and which certificate to trust
  local url="$GATEWAY_URL" ca=""
  if [[ -z "$url" && -n "$GATEWAY_DOMAIN" ]]; then url="https://$GATEWAY_DOMAIN"
  elif [[ -z "$url" && -n "${DNS_DOMAIN:-}" && "${LOCAL_HTTPS:-no}" == yes ]]; then url="https://gateway.$DNS_DOMAIN"
  fi
  [[ -n "$url" ]] || warn "gateway: no address for the app yet: set GATEWAY_DOMAIN, or the dns module with LOCAL_HTTPS, or GATEWAY_URL"
  local root_crt="${GATEWAY_CA_CRT:-$R/var/lib/caddy/.local/share/caddy/pki/authorities/local/root.crt}" i
  if [[ -z "$GATEWAY_DOMAIN" && -z "$GATEWAY_URL" && -n "$url" && "$DRY_RUN" != 1 ]]; then
    # Caddy makes its local authority with the first local site (dns module): give it a moment on a first run
    for ((i = 0; i < ${GATEWAY_CA_WAIT:-20}; i++)); do [[ -r "$root_crt" ]] && break; sleep 1; done
    [[ -r "$root_crt" ]] || warn "gateway: Caddy's local certificate authority is not there yet, so the keyfiles wait for the next run (sudo ./setup.sh -m gateway)"
  fi
  local defer=0
  [[ -z "$GATEWAY_DOMAIN" && -z "$GATEWAY_URL" && ! -r "$root_crt" ]] && defer=1
  if [[ -z "$GATEWAY_DOMAIN" && -z "$GATEWAY_URL" && -r "$root_crt" ]]; then
    ca="$(openssl x509 -in "$root_crt" -outform DER 2>/dev/null | sha256sum | cut -d' ' -f1)"
  fi

  # the web apps the app can open: local names at home (signed in through Authelia where it guards them)
  local services="[]" name port fam auth protect=""
  # (no jq yet only in a dry run on a fresh machine, where nothing is written anyway: the lists stay empty)
  if [[ -n "${DNS_DOMAIN:-}" && "${LOCAL_HTTPS:-no}" == yes ]] && have jq; then
    # shellcheck disable=SC1091
    . "$FORGE_DIR/modules/dns.sh"
    protect=" $(_dns_sso_protect) "
    services="$(while read -r name port; do
        [[ "$name" == gateway || "$name" == dashboard ]] && continue
        case "$name" in jellyfin|jellyseerr|navidrome|audiobookshelf|photos) fam=true ;; *) fam=false ;; esac
        [[ "$protect" == *" $name "* ]] && auth=authelia || auth=own
        jq -nc --arg n "$name" --arg u "https://$name.$DNS_DOMAIN" --argjson f "$fam" --arg a "$auth" '{name: $n, url: $u, family: $f, auth: $a}'
      done < <(_dns_apps) | jq -sc '.')"
  fi
  local nas_root="" nas_shares="[]"
  if [[ ",${SF_CONFIG_MODULES:-${MODULES:-}}," == *",nas,"* ]] && have jq; then   # the app browses the shares (read-only)
    nas_root="${NAS_SHARE_ROOT:-/srv/storage}"
    nas_shares="$(tr ',' '\n' <<<"${NAS_SAMBA_SHARES:-public}" | sed 's/^ *//; s/ *$//' | { grep -E '^[A-Za-z0-9._-]{1,64}$' || true; } | jq -Rsc 'split("\n") | map(select(. != ""))')"
  fi
  local sso_url="" sso_host=""
  if [[ ",${SF_CONFIG_MODULES:-${MODULES:-}}," == *",sso,"* && -n "${DNS_DOMAIN:-}" ]]; then sso_url="http://127.0.0.1:9091"; sso_host="auth.$DNS_DOMAIN"; fi

  run install -d -m 0700 "$etc" "$etc/keys" "$R/var/lib/serverforge/gateway"
  local cfgpath; cfgpath="$(readlink -f "${CONFIG_FILE:-$FORGE_DIR/config.env}" 2>/dev/null || echo "${CONFIG_FILE:-}")"
  write_file "$etc/gateway.json" 0600 < <(jq -n --argjson port "$GATEWAY_PORT" --arg db "$R/var/lib/serverforge/gateway/gateway.db" --arg url "$url" \
    --arg name "$(hostname 2>/dev/null || echo server)" --arg ca "$ca" --arg caf "$([[ -n "$ca" ]] && echo "$root_crt")" --arg forge "$FORGE_DIR" --arg cfg "$cfgpath" \
    --arg ml "http://127.0.0.1:${MEDIALIB_PORT:-8787}" --arg sso "$sso_url" --arg ssoh "$sso_host" --argjson svc "$services" \
    --argjson ssh "$([[ "$GATEWAY_SSH" == yes ]] && echo true || echo false)" --argjson sshport "${SSH_PORT:-22}" --arg sshuser "${ADMIN_USER:-}" --arg nasroot "$nas_root" --argjson nasshares "$nas_shares" \
    '{port: $port, db: $db, server_url: $url, server_name: $name, ca_sha256: $ca, ca_file: $caf, forge_dir: $forge, config_path: $cfg,
      medialib_url: $ml, sso_url: $sso, sso_host: $ssoh, sso_passwords: "/etc/serverforge/sso/passwords.env",
      media_etc: "/etc/serverforge/media", jellyfin_url: "http://127.0.0.1:8096", services: $svc,
      ssh_enabled: $ssh, ssh_port: $sshport, ssh_user: $sshuser,
      addon_dirs: [($forge + "/addons"), "/etc/serverforge/addons"], nas_root: $nasroot, nas_shares: $nasshares}')
  local changed=$FILE_CHANGED
  write_file "$R/usr/local/sbin/sf-gateway" 0755 <"$FORGE_DIR/gateway/sf-gateway"
  [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
  write_file "$R/etc/systemd/system/sf-gateway.service" 0644 <<EOF
# managed by serverforge (gateway)
[Unit]
Description=serverforge gateway (the app's login and API) on 127.0.0.1:$GATEWAY_PORT
After=network-online.target

[Service]
Environment=SF_GATEWAY_CONFIG=/etc/serverforge/gateway/gateway.json
ExecStart=/usr/local/sbin/sf-gateway serve
Restart=on-failure
PrivateTmp=yes
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
  [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
  if [[ "$DRY_RUN" == 1 ]]; then log "[dry-run] would start the gateway and create the accounts: $GATEWAY_USERS"; return 0; fi

  # accounts (a password generated once, root-only) and device keyfiles (made once each)
  local gw=("$py" "$R/usr/local/sbin/sf-gateway") pwfile="$etc/passwords.env" existing
  export SF_GATEWAY_CONFIG="$etc/gateway.json"
  existing=" $("${gw[@]}" user list 2>/dev/null | awk '{print $1}' | tr '\n' ' ') "
  for u in $GATEWAY_USERS; do
    role="${u#*:}" u="${u%%:*}"
    [[ "$existing" == *" $u "* ]] && continue
    local pw; pw="$(gen_secret 12)"
    ( umask 077; printf '%s_PASSWORD=%s\n' "$u" "$pw" >>"$pwfile" )
    printf '%s\n' "$pw" | "${gw[@]}" user add "$u" --role "$role" >/dev/null || { warn "gateway: could not add $u"; return 1; }
    log "gateway: account $u ($role); its password is in $pwfile (change it with: sudo sf-gateway user passwd $u)"
  done
  for d in $GATEWAY_DEVICES; do
    [[ $defer -eq 0 && -n "$url" ]] || break
    local kf="$etc/keys/${d%%:*}-${d#*:}.sfkey"
    local line; line="$("${gw[@]}" device list "${d%%:*}" 2>/dev/null | awk -v d="${d#*:}" '$2 == d' || true)"
    if [[ "$line" == *REVOKED* ]]; then
      warn "gateway: $d was revoked, so no new keyfile is made for it (a new one: sudo sf-gateway device add ${d%%:*} ${d#*:})"; continue
    fi
    [[ -n "$line" ]] && continue
    "${gw[@]}" device add "${d%%:*}" "${d#*:}" --out "$kf" --no-qr >/dev/null || { warn "gateway: could not make the keyfile for $d"; return 1; }
    log "gateway: keyfile for $d in $kf (show its QR code: sudo qrencode -t ANSIUTF8 < $kf)"
  done
  if [[ -z "$R" ]] && have systemctl; then
    [[ $changed -eq 1 ]] && run systemctl daemon-reload
    run systemctl enable --quiet sf-gateway.service
    if [[ $changed -eq 1 ]]; then run systemctl restart sf-gateway.service; else run systemctl start sf-gateway.service; fi
  fi
  # a public name of its own: HTTPS through Caddy
  if [[ -n "$GATEWAY_DOMAIN" ]]; then
    caddy_site gateway <<CADDY || return 1
# managed by serverforge (gateway)
$GATEWAY_DOMAIN {
	reverse_proxy 127.0.0.1:$GATEWAY_PORT
}
CADDY
  else
    caddy_site_remove gateway
  fi
  backup_paths gateway "$R/var/lib/serverforge/gateway" "$etc"
  ok "gateway on 127.0.0.1:$GATEWAY_PORT${url:+, the app connects to $url}"
  return 0
}

# setup.sh --remove gateway: the service (its files go with the manifest); accounts and keys stay, like every secret
remove_gateway() { run systemctl disable --now sf-gateway.service || true; caddy_site_remove gateway; return 0; }
