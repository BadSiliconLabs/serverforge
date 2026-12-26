#!/usr/bin/env bash
# dashboard: optional, password-protected server overview page.
#   - lists every web service and port on the machine (auto-discovered, with their titles)
#   - btop-style live CPU / memory / network / disk I/O / processes
#   - disks, RAID health, temperatures, failed services, Docker containers
# Read-only. Runs as an unprivileged, sandboxed systemd service on 127.0.0.1 unless you say otherwise.
# Docker is shown through a separate tiny root service that writes a snapshot file, so the web app
# itself never gets the Docker socket (which would be root-equivalent).
# shellcheck shell=bash

_dash_is_local() { [[ "$1" == "127.0.0.1" || "$1" == "localhost" || "$1" == "::1" ]]; }

module_dashboard() {
  cfg DASH_PORT "8880"
  cfg DASH_BIND "127.0.0.1"
  cfg DASH_USER "admin"
  cfg DASH_TITLE "$(hostname)"
  cfg DASH_DOCKER "auto"        # auto | yes | no : show Docker containers
  cfg DASH_DOMAIN ""            # optional: serve over HTTPS through Caddy at this domain
  cfg DASH_LINKS ""             # extra cards: "Name|https://url|note;Name2|https://url2|note2"
  cfg DASH_PASSWORD ""          # empty = use the saved one or generate one
  cfg DASH_ALLOWED_HOSTS ""     # extra host names the page may be opened under (space separated)
  cfg DASH_AUTH "password"      # password | sso: at home (https://dashboard.<DNS_DOMAIN>) the single sign-on's login

  [[ "$DASH_PORT" =~ ^[0-9]+$ && "$DASH_PORT" -ge 1 && "$DASH_PORT" -le 65535 ]] || die "DASH_PORT must be a port number"
  [[ "$DASH_BIND" == "localhost" || "$DASH_BIND" =~ ^[0-9.]+$|^[0-9a-fA-F:]+$ ]] || die "DASH_BIND must be an IP address (e.g. 127.0.0.1 or 0.0.0.0)"
  [[ "$DASH_USER" =~ ^[A-Za-z0-9._@-]{1,64}$ ]] || die "DASH_USER may only contain letters, digits and . _ @ -"
  [[ -z "$DASH_DOMAIN" ]] || valid_hostname "$DASH_DOMAIN" || die "DASH_DOMAIN '$DASH_DOMAIN' is not a valid domain name"
  [[ "$DASH_BIND" == "localhost" ]] && DASH_BIND="127.0.0.1"
  [[ "$DASH_AUTH" =~ ^(password|sso)$ ]] || die "DASH_AUTH must be password or sso"
  if [[ "$DASH_AUTH" == sso ]] && [[ ",${SF_CONFIG_MODULES:-${MODULES:-}}," != *",sso,"* || "${LOCAL_HTTPS:-no}" != yes ]]; then
    die "DASH_AUTH=sso needs the sso and dns modules with LOCAL_HTTPS=\"yes\" (the login is Authelia's, at https://dashboard.<DNS_DOMAIN>)"
  fi

  local app=/opt/serverforge-dashboard conf=/etc/serverforge/dashboard svc=serverforge-dash
  local pwfile="$conf/password" changed=0

  have python3 || pkg_install python3
  have jq || pkg_install jq

  if ! _dash_is_local "$DASH_BIND" && [[ -z "$DASH_DOMAIN" ]]; then
    warn "dashboard bound to $DASH_BIND without HTTPS: the password and session cookie cross the network in clear text. Prefer 127.0.0.1 + SSH tunnel, a VPN, or DASH_DOMAIN (Caddy HTTPS)."
  fi

  # --- service user
  if ! id "$svc" >/dev/null 2>&1; then
    run useradd --system --no-create-home --shell /usr/sbin/nologin "$svc"
  fi
  # older versions gave the web app the docker group (root-equivalent); take it back
  if id -nG "$svc" 2>/dev/null | tr ' ' '\n' | grep -qx docker; then
    run gpasswd -d "$svc" docker >/dev/null
    changed=1
  fi

  # --- application files (root-owned, so the service cannot modify its own code)
  if [[ "$DRY_RUN" != "1" ]]; then
    if [[ ! -d "$app" ]] || ! diff -rq -x __pycache__ "$FORGE_DIR/dashboard" "$app" >/dev/null 2>&1; then
      rm -rf "$app"; mkdir -p "$app"
      cp -a "$FORGE_DIR/dashboard/." "$app/"
      rm -rf "$app/__pycache__"
      chown -R root:root "$app"; chmod -R go-w,a+rX "$app"
      changed=1; log "installed dashboard to $app"
    fi
  else
    log "[dry-run] would install dashboard to $app"
  fi

  run install -d -m 0750 -o root -g "$svc" "$conf"

  # --- credentials: the password file is the source of truth, the service only sees a hash
  local pw="$DASH_PASSWORD" generated=0
  if [[ "$DRY_RUN" != "1" ]]; then
    [[ -z "$pw" && -s "$pwfile" ]] && pw="$(cat "$pwfile")"
    if [[ -z "$pw" ]]; then pw="$(gen_secret 12)"; generated=1; fi
    ( umask 077; printf '%s' "$pw" >"$pwfile" ); chmod 600 "$pwfile"; chown root:root "$pwfile"
    if ! printf '%s' "$pw" | python3 "$app/app.py" --check-password --auth-file "$conf/auth.json" --user "$DASH_USER"; then
      printf '%s' "$pw" | python3 "$app/app.py" --set-password --auth-file "$conf/auth.json" --user "$DASH_USER" >/dev/null
      changed=1
      [[ $generated -eq 1 ]] && ok "generated a dashboard password (stored in $pwfile)"
    fi
    chown root:"$svc" "$conf/auth.json"; chmod 640 "$conf/auth.json"
  fi

  # --- docker visibility, through a snapshot file written by a separate root service
  local snap="" dsvc="serverforge-dash-docker"
  if [[ "$DASH_DOCKER" != "no" ]] && have docker; then
    snap="/run/$svc/docker.json"
    write_file "/etc/systemd/system/$dsvc.service" 0644 <<UNIT
# managed by serverforge (dashboard)
[Unit]
Description=serverforge dashboard: Docker snapshot (containers; where the VPN tunnels come out, asked inside them)
After=docker.service

[Service]
User=root
Group=$svc
UMask=0027
RuntimeDirectory=$svc
RuntimeDirectoryMode=0750
RuntimeDirectoryPreserve=yes
ExecStart=/usr/bin/python3 $app/app.py --docker-snapshot --socket /var/run/docker.sock --out $snap --interval 10
Restart=always
RestartSec=10
NoNewPrivileges=yes
CapabilityBoundingSet=
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
PrivateNetwork=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
LockPersonality=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
RestrictNamespaces=yes
RestrictAddressFamilies=AF_UNIX
SystemCallArchitectures=native
SystemCallFilter=@system-service
MemoryMax=64M

[Install]
WantedBy=multi-user.target
UNIT
    if [[ "$DRY_RUN" != "1" && "$FILE_CHANGED" -eq 1 ]]; then systemctl daemon-reload; fi
    svc_enable_now "$dsvc"
    if [[ "$DRY_RUN" != "1" && ( "$FILE_CHANGED" -eq 1 || $changed -eq 1 ) ]]; then svc_restart "$dsvc"; fi
  elif [[ -f "/etc/systemd/system/$dsvc.service" ]]; then
    log "Docker view off: removing $dsvc"
    run systemctl disable --now "$dsvc" || true
    run rm -f "/etc/systemd/system/$dsvc.service"
    run systemctl daemon-reload
  fi

  # --- how busy the GPU is (gpu module), through a snapshot file written by a separate root service: intel_gpu_top
  #     needs root (the GPU's performance counters); AMD's sysfs and nvidia-smi go the same way, so it is one file
  local gsnap="" gsvc="serverforge-dash-gpu" gj="${GPU_ETC:-/etc/serverforge/gpu}/gpu.json"
  if [[ -f "$gj" ]]; then
    gsnap="/run/serverforge-gpu/load.json"   # readable by everyone: anvil shows it too (nothing secret in it)
    write_file "/etc/systemd/system/$gsvc.service" 0644 <<UNIT
# managed by serverforge (dashboard)
[Unit]
Description=serverforge dashboard: GPU load (intel_gpu_top, amdgpu sysfs or nvidia-smi)

[Service]
User=root
UMask=0022
RuntimeDirectory=serverforge-gpu
RuntimeDirectoryMode=0755
ExecStart=/usr/bin/python3 $app/app.py --gpu-snapshot --gpu-json $gj --out $gsnap --interval 5
Restart=always
RestartSec=30
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateNetwork=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
LockPersonality=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
RestrictAddressFamilies=AF_UNIX
MemoryMax=64M
CPUQuota=10%

[Install]
WantedBy=multi-user.target
UNIT
    if [[ "$DRY_RUN" != "1" && "$FILE_CHANGED" -eq 1 ]]; then systemctl daemon-reload; fi
    svc_enable_now "$gsvc"
    if [[ "$DRY_RUN" != "1" && ( "$FILE_CHANGED" -eq 1 || $changed -eq 1 ) ]]; then svc_restart "$gsvc"; fi
  elif [[ -f "/etc/systemd/system/$gsvc.service" ]]; then
    log "no GPU set up any more: removing $gsvc"
    run systemctl disable --now "$gsvc" || true
    run rm -f "/etc/systemd/system/$gsvc.service"
    run systemctl daemon-reload
  fi

  # --- its local name at home: https://dashboard.<DNS_DOMAIN> (dns module with LOCAL_HTTPS; Caddy there
  #     sends the same proxy secret as for DASH_DOMAIN)
  local local_name=""
  [[ ",${SF_CONFIG_MODULES:-${MODULES:-}}," == *",dns,"* && -n "${DNS_DOMAIN:-}" && "${LOCAL_HTTPS:-no}" == yes ]] && local_name="dashboard.${DNS_DOMAIN,,}"

  # --- where the page may be opened from (DNS-rebinding guard when it only listens on localhost)
  local hosts=() h
  if _dash_is_local "$DASH_BIND"; then
    hosts=(localhost 127.0.0.1 ::1)
    [[ -n "$DASH_DOMAIN" ]] && hosts+=("${DASH_DOMAIN,,}")
    [[ -n "$local_name" ]] && hosts+=("$local_name")
    for h in $DASH_ALLOWED_HOSTS; do hosts+=("${h,,}"); done
  fi

  # --- config (no secrets in here)
  local links='[]' n u d
  if [[ -n "$DASH_LINKS" ]]; then
    links="$(while IFS='|' read -r n u d; do
        n="$(trim "$n")"; u="$(trim "$u")"; d="$(trim "${d:-}")"
        [[ -n "$n" && "$u" =~ ^https?:// ]] || continue
        jq -nc --arg n "$n" --arg u "$u" --arg d "$d" '{name:$n,url:$u,note:$d}'
      done < <(tr ';' '\n' <<<"$DASH_LINKS") | jq -sc '.')"
  fi
  # DASH_AUTH=sso: Caddy's home site for the dashboard asks Authelia first and then adds this secret with the
  # user's name (Remote-User); only a request carrying it is believed (the dns module writes that site)
  local sso_secret="" sso_logout=""
  if [[ "$DASH_AUTH" == sso && "$DRY_RUN" != "1" ]]; then
    install -d -m 0750 -o root -g "$svc" "$conf" 2>/dev/null || true
    [[ -s "$conf/sso_secret" ]] || ( umask 077; gen_secret 24 >"$conf/sso_secret" )
    sso_secret="$(cat "$conf/sso_secret")"; sso_logout="https://auth.${DNS_DOMAIN:-home.arpa}/logout"
  fi
  local trust=false proxy_secret=""
  if [[ -n "$DASH_DOMAIN" || -n "$local_name" ]]; then
    trust=true
    if [[ "$DRY_RUN" != "1" ]]; then
      [[ -s "$conf/proxy_secret" ]] || ( umask 077; gen_secret 24 >"$conf/proxy_secret" )
      proxy_secret="$(cat "$conf/proxy_secret")"
    fi
  fi
  write_file "$conf/config.json" 0640 < <(jq -n \
    --arg bind "$DASH_BIND" --argjson port "$DASH_PORT" --arg title "$DASH_TITLE" --arg auth "$conf/auth.json" \
    --arg sshu "${ADMIN_USER:-admin}" --argjson sshp "${SSH_PORT:-22}" --arg host "$(server_ip)" \
    --arg snap "$snap" --arg gsnap "$gsnap" --argjson links "${links:-[]}" --argjson trust "$trust" --arg ps "$proxy_secret" --arg svc "$svc" \
    --arg ss "$sso_secret" --arg sl "$sso_logout" \
    --args '{bind:$bind, port:$port, title:$title, auth_file:$auth, ssh_user:$sshu, ssh_port:$sshp, public_host:$host,
             docker_snapshot:$snap, gpu_snapshot:$gsnap, links:$links, names:{}, trust_proxy:$trust, proxy_secret:$ps, allowed_hosts:$ARGS.positional,
             audit_file:("/var/lib/" + $svc + "/audit.jsonl"), sso_secret:$ss, sso_logout:$sl}' "${hosts[@]}")
  [[ "$DRY_RUN" == "1" ]] || { chown root:"$svc" "$conf/config.json"; [[ "$FILE_CHANGED" -eq 1 ]] && changed=1; }

  # --- systemd unit (sandboxed: no capabilities, read-only filesystem, own tmp, syscall filter)
  write_file /etc/systemd/system/$svc.service 0644 <<UNIT
# managed by serverforge (dashboard)
[Unit]
Description=serverforge dashboard
After=network.target

[Service]
User=$svc
Group=$svc
ExecStart=/usr/bin/python3 $app/app.py --config $conf/config.json
Restart=on-failure
RestartSec=3
UMask=0077
NoNewPrivileges=yes
CapabilityBoundingSet=
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
LockPersonality=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
RestrictNamespaces=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
SystemCallArchitectures=native
SystemCallFilter=@system-service
MemoryMax=256M
# the one place it may write: its log of what was done from it (audit.jsonl), root and the dashboard only
StateDirectory=$svc
StateDirectoryMode=0700

[Install]
WantedBy=multi-user.target
UNIT
  [[ "$DRY_RUN" == "1" ]] || { [[ "$FILE_CHANGED" -eq 1 ]] && { changed=1; systemctl daemon-reload; }; }

  svc_enable_now "$svc"
  [[ $changed -eq 1 && "$DRY_RUN" != "1" ]] && svc_restart "$svc"

  if [[ "$DRY_RUN" != "1" ]]; then
    local i up=0
    for ((i = 0; i < 30; i++)); do
      curl -fs -o /dev/null --max-time 2 "http://127.0.0.1:$DASH_PORT/healthz" && { up=1; break; }
      sleep 1
    done
    [[ $up -eq 1 ]] || { warn "dashboard did not answer on 127.0.0.1:$DASH_PORT; see: journalctl -u $svc -n 50"; return 1; }
  fi

  # --- firewall: only if you asked it to listen beyond localhost
  if ! _dash_is_local "$DASH_BIND" && is_debian_family && have ufw; then
    local lan="${FW_ALLOW_FROM_LAN:-}"
    [[ -z "$lan" || "$lan" == "auto" ]] && lan="$(lan_cidr)"
    if [[ -n "$lan" ]]; then
      local net
      for net in $lan; do run ufw allow from "$net" to any port "$DASH_PORT" proto tcp comment 'dashboard (LAN only)'; done
    else
      warn "no private LAN detected, so the dashboard port is NOT opened in the firewall. Use Caddy (DASH_DOMAIN), a VPN or an SSH tunnel."
    fi
  fi

  # --- optional HTTPS through Caddy. Caddy adds a secret header that proves a request really came
  #     through it: only then does the app believe X-Forwarded-For (the login limit is per client).
  if [[ -n "$DASH_DOMAIN" ]]; then
    caddy_site dashboard 0640 <<CADDY || return 1
# managed by serverforge (dashboard)
$DASH_DOMAIN {
	encode zstd gzip
	reverse_proxy 127.0.0.1:$DASH_PORT {
		header_up X-Serverforge-Proxy "$proxy_secret"
	}
}
CADDY
  else
    caddy_site_remove dashboard
  fi
  return 0
}

# setup.sh --remove dashboard: its firewall rule for the LAN (the files and units go with the manifest)
remove_dashboard() {
  ufw_delete_comment 'dashboard (LAN only)'
  # its code (a copy made at install; its password in /etc/serverforge/dashboard stays, like every secret)
  [[ -d /opt/serverforge-dashboard ]] && run rm -rf /opt/serverforge-dashboard
  return 0
}
