#!/usr/bin/env bash
# lib/steps.sh - "live" manual instructions.
#
# For everything serverforge cannot (or should not) do for you, each steps_<module> function
# runs right after its module, with the same config and the real state of the machine, and
# records ONLY what is still needed, filled in with this server's real IP, ports, users and paths.
# setup.sh prints them at the end of the run; `sudo ./setup.sh --steps` shows them again any time.
# shellcheck shell=bash

# _s_emit TITLE BODY : write the note, or clear it when there is nothing left to do
_s_emit() {
  if [[ -n "$2" ]]; then printf '%s' "$2" | step_note "$1"; else step_clear; fi
  return 0
}

_s_has() { [[ ",${MEDIA_SERVICES//[[:space:]]/}," == *",$1,"* ]]; }
_s_mod() { [[ ",${MODULES//[[:space:]]/}," == *",$1,"* ]]; }

# the address the internet sees (DNS records, VPN endpoints); looked up once per run
_S_PUBLIC_IP=""
_s_public_ip() {
  if [[ -z "$_S_PUBLIC_IP" ]]; then
    local ip
    ip="$(server_ip)"
    if [[ "$ip" == "<server-ip>" ]] || ipv4_is_private "$ip"; then ip="$(public_ipv4)"; fi
    _S_PUBLIC_IP="${ip:-<your public IP>}"
  fi
  printf '%s' "$_S_PUBLIC_IP"
}
# behind a home router? then ports must be forwarded to this machine's LAN address
# (prints a leading newline, so it can be appended to the end of the previous line of a note)
_s_nat_note() { # PORTS-TEXT
  local ip; ip="$(server_ip)"
  if ipv4_is_private "$ip"; then printf '\n    This server is behind a router (LAN address %s): forward %s to it there.' "$ip" "$1"; fi
  return 0
}

# ------------------------------------------------------------------ user / ssh / firewall

steps_user() {
  local body="" home
  if ! user_has_password "$ADMIN_USER" && ! is_true "${ADMIN_PASSWORDLESS_SUDO:-no}"; then
    body+="  - Set a password for '$ADMIN_USER' (sudo will ask for it; until then root login stays as it was):
        sudo passwd $ADMIN_USER
    (or set ADMIN_PASSWORD_HASH in config.env, made with  openssl passwd -6 , and re-run  -m user,ssh)
"
  fi
  home="$(getent passwd "$ADMIN_USER" 2>/dev/null | cut -d: -f6)" || home=""
  if [[ -z "$home" || ! -s "$home/.ssh/authorized_keys" ]]; then
    body+="  - No SSH key is installed for '$ADMIN_USER'. From YOUR computer run:
        ssh-copy-id -p ${SSH_PORT:-22} $ADMIN_USER@$(server_ip)
    then re-run:  sudo ./setup.sh -m ssh   (this switches password logins off)
"
  fi
  _s_emit "User '$ADMIN_USER'" "$body"
}

steps_ssh() {
  local body conf=/etc/ssh/sshd_config.d/00-serverforge.conf
  body="  - BEFORE you close this session, open a SECOND terminal on your computer and check you can log in:
        ssh -p ${SSH_PORT:-22} $ADMIN_USER@$(server_ip)
    If that fails, fix it from this still-open session (settings: $conf).
    If you do get locked out, use your provider's web/VNC console.
"
  if grep -qs '^PasswordAuthentication yes' "$conf"; then
    body+="  - Password logins are still ON because no SSH key was found for the allowed user(s).
    Install a key (see the 'User' step), then run:  sudo ./setup.sh -m ssh
"
  fi
  if grep -qs 'admin-not-ready' "$conf"; then
    body+="  - Root login and AllowUsers were NOT restricted, because '$ADMIN_USER' cannot use sudo yet
    (it needs a password, or ADMIN_PASSWORDLESS_SUDO=yes). Fix that, then:  sudo ./setup.sh -m user,ssh
"
  fi
  if [[ "${SSH_PORT:-22}" != "22" ]]; then
    body+="  - SSH now listens on port $SSH_PORT. Allow it in your cloud provider's firewall too, and use  ssh -p $SSH_PORT ...
    Once a login on the new port works, close the old one:  sudo ufw delete allow 22/tcp
"
  fi
  _s_emit "SSH" "$body"
}

steps_ssh2fa() {
  local u b=""
  case "${SSH_2FA:-no}" in
    enroll)
      for u in ${SSH_ALLOW_USERS:-${ADMIN_USER:-admin}}; do [[ "$u" == root ]] || b+="        sudo sf-2fa-qr $u
"; done
      b="  - Add the two-factor secret to your authenticator app (Aegis, 2FAS, Google Authenticator...): show it with
$b    Keep the emergency codes it prints somewhere offline. Then set SSH_2FA=\"yes\" and run:  sudo ./setup.sh -m ssh2fa
" ;;
    yes) b="  - SSH now asks for your key and then the 6-digit code. Keep this session open and test a NEW login first.
    Lost the phone? Use one of the emergency codes (sudo sf-2fa-qr <user> shows them on the server).
" ;;
  esac
  _s_emit "Two-factor SSH" "$b"
}

steps_firewall() {
  local body
  body="  - If your hosting provider has its own firewall / security group, open the same ports there:
        ssh ${SSH_PORT:-22}/tcp, web ${FW_ALLOW_TCP:-none}${FW_ALLOW_UDP:+, udp $FW_ALLOW_UDP}
  - Check the rules any time:  sudo ufw status verbose
"
  if _s_mod docker || have docker; then
    body+="  - Docker publishes ports around ufw. Bind your own containers to 127.0.0.1 (as the media stack does)
    and put Caddy or the VPN in front of them.
"
  fi
  _s_emit "Firewall" "$body"
}

steps_updates() {
  local body=""
  if [[ -f /var/run/reboot-required ]]; then
    body="  - A reboot is needed to finish updates (new kernel/libraries):  sudo reboot
    then log back in with  ssh -p ${SSH_PORT:-22} $ADMIN_USER@$(server_ip)
"
  fi
  _s_emit "Updates" "$body"
}

# ------------------------------------------------------------------ docker / caddy

steps_anvil() {
  local body="" u rc share="/usr/local/share/anvil"
  if is_true "${ANVIL_ZSH:-yes}"; then
    for u in ${ANVIL_ZSH_USERS:-${ADMIN_USER:-admin}}; do
      rc="${ANVIL_ROOT:-}$(getent passwd "$u" 2>/dev/null | cut -d: -f6)/.zshrc"
      [[ -f "$rc" ]] && ! grep -qF "$share/zshrc" "$rc" || continue
      body+="  - $u already had a ~/.zshrc, so it was left alone. For the Anvil prompt, add this line to it:
        source $share/zshrc
"
    done
  fi
  _s_emit "Anvil" "$body"
}

steps_apps() {
  local b="" d="${DNS_DOMAIN:-}"
  [[ " ${APPS:-} " == *" vaultwarden "* ]] && b+="  - Vaultwarden: needs HTTPS in the browser (https://vaultwarden.${d:-<domain>} with LOCAL_HTTPS). Invite people from
    /admin with the token:  sudo cat /etc/serverforge/apps/vaultwarden-admin-token   (sign-ups are off)
"
  [[ " ${APPS:-} " == *" syncthing "* ]] && b+="  - Syncthing: open its UI (http://127.0.0.1:8384 through a tunnel, or https://syncthing.${d:-<domain>}), set a GUI password, add your devices.
"
  [[ " ${APPS:-} " == *" paperless "* ]] && b+="  - Paperless: user admin, password:  sudo cat /etc/serverforge/apps/paperless-admin-password   (drop files in ${APPS_DATA:-/srv/appdata/apps}/paperless/consume)
"
  [[ " ${APPS:-} " == *" forgejo "* ]] && b+="  - Forgejo: https://forgejo.${d:-<domain>} (or http://127.0.0.1:3001), user forge-admin, password:  sudo cat /etc/serverforge/apps/forgejo-admin-password
    Sign-ups are closed: add people from Site administration. Git over SSH: ssh://git@<this server>:${FORGEJO_SSH_PORT:-2223}/<user>/<repo>.git
"
  if [[ " ${APPS:-} " == *" uptime "* ]]; then
    local mon="" name port
    # shellcheck disable=SC1091
    declare -F _dns_apps >/dev/null || . "${FORGE_DIR:-.}/modules/dns.sh" 2>/dev/null || true
    if declare -F _dns_apps >/dev/null; then
      while read -r name port; do [[ -n "$port" && "$name" != uptime ]] && mon+="      $name  http://127.0.0.1:$port
"; done < <(_dns_apps)
    fi
    b+="  - Uptime Kuma: open it NOW and create its admin (the first visitor does): https://uptime.${d:-<domain>} or
    $(tunnel_cmd 3002)  then http://127.0.0.1:3002
    Add an HTTP monitor per app (it runs on this server's network, so these addresses work):
${mon}    and its alerts (Settings > Notifications: ntfy, Telegram, e-mail ...).
"
  fi
  _s_emit "Apps" "$b"
}

steps_sso() {
  local d="${SSO_DOMAIN:-${DNS_DOMAIN:-home.arpa}}"
  _s_emit "Single sign-on" "  - One login for the admin pages: https://auth.$d . Your accounts and passwords:  sudo cat /etc/serverforge/sso/passwords.env
    (the *arr apps then show their own login too: their generated login is in /etc/serverforge/media/credentials.env)
$( [[ "${SSO_2FA:-no}" == yes ]] && echo "  - Two factors: the first login asks you to register a TOTP app; the link is written to
    ${SSO_DIR:-/srv/appdata/authelia}/config/notification.txt (sudo cat it), as there is no mail server.")
"
}

steps_dns() {
  local ip d="${DNS_DOMAIN:-home.arpa}" body
  ip="$(server_ip)"
  body="  - Make your devices use it: in your router's DHCP settings set the DNS server to $ip (or set it on each device).
    Then ads are blocked everywhere at home and your apps have names: http://jellyfin.$d:8096 ...
  - AdGuard Home's admin page: user 'admin', password:  sudo cat /etc/serverforge/dns/admin-password
    open it with  $(tunnel_cmd "${DNS_UI_PORT:-3000}")  then http://127.0.0.1:${DNS_UI_PORT:-3000}
"
  if [[ "${LOCAL_HTTPS:-no}" == yes ]]; then
    body+="  - HTTPS at home: on each device open http://ca.$d/ , install the certificate as trusted (once), then use
    https://jellyfin.$d , https://photos.$d , https://dns.$d ...
"
  fi
  _s_emit "Home DNS" "$body"
}

steps_links() {
  local body=""
  [[ -n "${NET_LINKS:-}" ]] || { _s_emit "Connections" ""; return 0; }
  body+="  - See the connections, where apps answer and how replies are routed:  sudo sf-links status
"
  if [[ " $NET_LINKS " == *" wan="* || -n "$(compgen -v EXPOSE_ 2>/dev/null)" ]]; then
    body+="  - An app exposed on a public connection also needs the port forwarded on that line's router
    (if it is behind one), and ideally HTTPS (JELLYFIN_DOMAIN with the caddy module) instead of plain HTTP.
"
  fi
  _s_emit "Connections" "$body"
}

steps_cftunnel() {
  local etc="${CFTUNNEL_ETC:-/etc/serverforge/cftunnel}" h
  if [[ -n "${CFTUNNEL_HOSTS:-}" ]]; then   # serverforge sets the hostnames itself (Cloudflare's API)
    local pub=""
    while read -r h _; do [[ -n "$h" ]] && pub+="      https://$h
"; done <"$etc/hosts" 2>/dev/null
    _s_emit "Cloudflare Tunnel" "  - Published (CFTUNNEL_HOSTS; serverforge keeps Cloudflare's public hostnames and DNS records to this list):
${pub:-      (none yet: see the log of the last run)
}  - Only Jellyfin, Jellyseerr, Immich and Nextcloud are made for the open internet (their own logins). Put
    Cloudflare Access (Zero Trust > Access > Applications) in front of anything else.
"
    return 0
  fi
  local b="  - In Cloudflare Zero Trust > Networks > Tunnels > your tunnel > Public hostnames, add a name per app
    you want on the internet, with the service type HTTP and these addresses (cloudflared runs on this server):
" pair
  for pair in $_S_MEDIA_PAIRS; do _s_has "${pair%%:*}" && b+="      ${pair%%:*}  http://127.0.0.1:${pair##*:}
"; done
  _s_mod photos && b+="      photos  http://127.0.0.1:${PHOTOS_PORT:-2283}
"
  _s_mod cloud && b+="      cloud  http://127.0.0.1:${CLOUD_PORT:-8081}
"
  b+="  - Only Jellyfin, Jellyseerr, Immich and Nextcloud are made for the open internet (their own logins). Put
    Cloudflare Access (Zero Trust > Access > Applications) in front of anything else, e.g. the *arr apps.
  - Nothing is published until you add a hostname there; removing it there unpublishes it at once.
"
  _s_emit "Cloudflare Tunnel" "$b"
}

steps_crowdsec() {
  _s_emit "CrowdSec" "  - Who is banned now and why:  sudo cscli decisions list      What it sees:  sudo cscli metrics
  - Banned yourself by mistake:  sudo cscli decisions delete --ip <your address>   (and add it to CROWDSEC_WHITELIST)
  - Optional: a free account at app.crowdsec.net shows your alerts on a web console; enroll with the key it gives you:
      sudo cscli console enroll <key>     then accept the machine there and:  sudo systemctl restart crowdsec
"
}

steps_ddns() {
  local st
  st="$(sf-ddns --status 2>/dev/null)" || st=""
  _s_emit "Dynamic DNS" "  - ${st#sf-ddns: }
  - Use the name instead of the address: WG_ENDPOINT=\"${DDNS_DOMAINS%% *}$( [[ "${DDNS_PROVIDER:-}" == duckdns && "${DDNS_DOMAINS%% *}" != *.* ]] && echo .duckdns.org)\" (vpn), or for a *_DOMAIN.
  - It is checked every 5 minutes:  sudo sf-ddns --status
"
}

steps_notify() {
  local body="" ch=""
  [[ -n "${NOTIFY_NTFY_URL:-}" ]] && ch+=" ntfy"
  [[ -n "${NOTIFY_TELEGRAM_TOKEN:-}" ]] && ch+=" Telegram"
  [[ -n "${NOTIFY_EMAIL:-}" ]] && ch+=" e-mail"
  if [[ -z "$ch" ]]; then
    body+="  - No alert channel yet: problems only go to the system log. Quickest: install the ntfy app on your phone,
    subscribe to a long random topic, set NOTIFY_NTFY_URL=\"https://ntfy.sh/<that topic>\" and run:  sudo ./setup.sh -m notify
"
  elif [[ -n "${NOTIFY_NTFY_URL:-}" ]]; then
    body+="  - Subscribe to ${NOTIFY_NTFY_URL} in the ntfy app (phone or desktop) to receive the alerts.
"
  fi
  [[ -n "$body" ]] && body+="  - What is wrong right now:  sudo sf-health --status      Send yourself something:  sudo sf-notify -t test hello
"
  _s_emit "Notifications" "$body"
}

steps_pool() {
  _s_emit "Storage pool" "  - Your pool is at ${POOL_MOUNT:-/srv/storage}: put MEDIA_ROOT (and NAS_SHARE_ROOT) inside it, e.g. MEDIA_ROOT=\"${POOL_MOUNT:-/srv/storage}/media\".
$( [[ -n "${POOL_PARITY:-}" ]] && echo "  - Parity is synced every night at ${POOL_SYNC_TIME:-03:30}; the first sync now saves time:  sudo sf-snapraid
  - If a disk dies: replace it, mount the new one at the same place, then  sudo snapraid -d d<N> -m fix")
"
}

steps_gpu() {
  local etc="${GPU_ETC:-/etc/serverforge/gpu}" gj body=""
  gj="$etc/gpu.json"
  if [[ -r "$etc/nvidia-pending" ]]; then
    _s_emit "GPU" "  - Reboot once to load the NVIDIA driver ($(head -n1 "$etc/nvidia-pending")):  sudo reboot
  - Then run serverforge again: it records what the card can do and Jellyfin starts using it.
"
    return 0
  fi
  [[ -r "$gj" ]] && have jq || { _s_emit "GPU" ""; return 0; }
  local vendor
  vendor="$(jq -r .vendor "$gj")"
  if jq -e '.reboot_pending' "$gj" >/dev/null; then
    if [[ "$vendor" == nvidia ]]; then body+="  - Reboot once so the new NVIDIA driver is the one running:  sudo reboot
"
    else body+="  - Reboot once to load the GPU's GuC/HuC firmware (low-power encoding):  sudo reboot
"
    fi
  fi
  if jq -e '.other_gpus' "$gj" >/dev/null; then
    body+="  - $(jq -r '.other_gpus | join(", ")' "$gj"): not used for video (GPU_NVIDIA=yes sets it up and uses it instead).
"
  fi
  if [[ -n "$body" || "$vendor" == nvidia ]]; then
    body+="  - In use for video: $(jq -r '.model + " (" + (.method | ascii_upcase) + ")"' "$gj"). Watch it work:  $(case "$vendor" in nvidia) echo "nvidia-smi dmon -s u" ;; intel) echo "sudo intel_gpu_top" ;; *) echo "sudo radeontop" ;; esac)
"
  fi
  [[ "$vendor" == nvidia ]] && body+="  - GeForce cards allow a limited number of simultaneous NVENC encodes (the driver's limit); Quadro/RTX A-series have none.
"
  _s_emit "GPU" "$body"
}

steps_docker() {
  _s_emit "Docker" "  - Log out and back in once so '$ADMIN_USER' picks up the docker group (or run: newgrp docker).
  - Smoke test:  docker run --rm hello-world
"
}

steps_caddy() {
  local ip; ip="$(_s_public_ip)"
  _s_emit "Caddy (HTTPS reverse proxy)" "  - Point your domain at this server: create a DNS A record  app.example.com -> $ip  (AAAA too if you use IPv6).
  - Ports 80 and 443 must be open here AND at your provider/router (80 is needed for certificate issuance).$(_s_nat_note "TCP 80 and 443")
  - Edit /etc/caddy/Caddyfile. Uncomment/adapt a block, e.g.:
        jellyfin.example.com {
            reverse_proxy 127.0.0.1:8096
        }
    Delete the first comment line ('managed by serverforge') so re-runs never overwrite your edits.
  - Apply:  sudo caddy validate --config /etc/caddy/Caddyfile && sudo systemctl reload caddy
  - Certificates are issued automatically on first visit; watch:  sudo journalctl -u caddy -f
"
}

# ------------------------------------------------------------------ storage / nas

steps_raid() {
  local md="/dev/${RAID_NAME:-md0}" body
  body="  - The array builds in the background and is usable immediately; progress:  cat /proc/mdstat
  - Check health/details:  sudo mdadm --detail $md
  - Check each disk's SMART status:  sudo smartctl -a /dev/sdX
  - A RAID is not a backup. Enable the 'backup' module (or copy important data elsewhere).
  - Reboot once when convenient and confirm  $md  comes back mounted at ${RAID_MOUNT:-/srv/storage}.
"
  _s_emit "RAID" "$body"
}

steps_nas() {
  local user="${NAS_SAMBA_USER:-$ADMIN_USER}" ip s body="" allow
  ip="$(server_ip)"
  if ! pdbedit -L 2>/dev/null | grep -q "^$user:"; then
    body+="  - Give '$user' a Samba password (separate from the login password):
        sudo smbpasswd -a $user
"
  fi
  # live: who may connect, straight from smb.conf
  allow="$(sed -n 's/^[[:space:]]*hosts allow[[:space:]]*=[[:space:]]*//p' /etc/samba/smb.conf 2>/dev/null | head -n1)"
  allow="$(trim "$(sed 's#127\.0\.0\.1##; s#::1 ##; s#::1$##; s#fe80::/10##' <<<"$allow" | tr -s ' ')")"
  if [[ -n "$(sed -n 's/^[[:space:]]*hosts allow//p' /etc/samba/smb.conf 2>/dev/null)" && -z "$allow" ]]; then
    body+="  - The shares are only reachable from this machine: no private LAN or VPN was found.
    Set FW_ALLOW_FROM_LAN (e.g. 192.168.1.0/24) or add the vpn module, then:  sudo ./setup.sh -m nas
"
  elif [[ -n "$allow" ]]; then
    body+="  - Shares are open to: $allow (LAN/VPN only; nothing is reachable from the internet).
"
  fi
  if [[ -r "/etc/serverforge/nas/smb-password-$user" ]]; then
    body+="  - The Samba password serverforge generated for '$user':  sudo cat /etc/serverforge/nas/smb-password-$user
"
  fi
  body+="  - Connect from your computers (user '$user'):
"
  local shares="${NAS_SAMBA_SHARES:-public}"
  for s in ${shares//,/ }; do
    body+="        Windows   \\\\$ip\\$s      macOS  Finder > Go > Connect to Server:  smb://$ip/$s
        Linux     sudo mount -t cifs //$ip/$s /mnt/$s -o username=$user,uid=\$(id -u)
"
  done
  if is_true "${NAS_ENABLE_NFS:-no}"; then
    body+="  - NFS from an allowed client:  sudo mount -t nfs $ip:${NAS_SHARE_ROOT:-/srv/storage} /mnt/nas
"
  fi
  _s_emit "NAS" "$body"
}

# ------------------------------------------------------------------ vpn / backup

steps_vpn() {
  local ip body="" pub addr base last peer_ip
  ip="$(server_ip)"
  if [[ "${VPN_TYPE:-wireguard}" == "tailscale" ]]; then
    local ts="${TAILSCALE_BIN:-tailscale}" st="" dnsname="" tsip=""
    st="$("$ts" status --json 2>/dev/null || true)"
    dnsname="$(jq -r '.Self.DNSName // empty' <<<"$st" 2>/dev/null | sed 's/\.$//' || true)"
    tsip="$("$ts" ip -4 2>/dev/null | head -1 || true)"
    if [[ "$(jq -r '.BackendState // empty' <<<"$st" 2>/dev/null || true)" != Running ]]; then
      body+="  - Log this server in to your tailnet:  sudo tailscale up --hostname=${TAILSCALE_HOSTNAME:-$(hostname -s 2>/dev/null)}
    Open the URL it prints in a browser and approve the machine (or set TAILSCALE_AUTHKEY and run again).
"
    fi
    body+="  - In the Tailscale admin console (login.tailscale.com > Machines > this server): 'Disable key expiry', so it
    does not drop out of the tailnet in 180 days.
"
    [[ -n "${TAILSCALE_ROUTES:-}" || "${TAILSCALE_EXIT_NODE:-no}" == yes ]] && body+="  - Same place, Edit route settings: approve the subnet routes (${TAILSCALE_ROUTES:-}) and/or the exit node.
    Then on each device: use them (tailscale up --accept-routes on Linux; the apps have a switch).
"
    if [[ -n "${TAILSCALE_SERVE:-}" ]]; then
      body+="  - Admin console > DNS: turn on MagicDNS and HTTPS Certificates (once per tailnet). Then, from your devices:
"
      local a
      for a in ${TAILSCALE_SERVE}; do
        local pt; pt="$(declare -F _dns_apps >/dev/null && _dns_apps | awk -v n="$a" '$1 == n {print $2; exit}')"
        body+="      $a   https://${dnsname:-<this server>.<your tailnet>.ts.net}:${pt:-<port>}
"
      done
    fi
    _s_mod dns && [[ -n "$tsip" ]] && body+="  - The home names (dashboard.${DNS_DOMAIN:-home.arpa} ...) from anywhere: admin console > DNS > Nameservers > Add
    nameserver > Custom: $tsip, 'Restrict to domain' ${DNS_DOMAIN:-home.arpa} (split DNS; the AdGuard here answers).
"
    _s_emit "VPN (Tailscale)" "$body"; return 0
  fi
  if compgen -G "/etc/wireguard/clients/*.conf" >/dev/null; then
    local c names="" ep
    for c in /etc/wireguard/clients/*.conf; do names+=" $(basename "$c" .conf)"; done
    ep="$(sed -n 's/^Endpoint = //p' "$c" 2>/dev/null)"
    body="  - Clients connect to  ${ep:-<endpoint>}  (UDP ${WG_PORT:-51820}): open it at your provider, or on your router.$(_s_nat_note "UDP ${WG_PORT:-51820}")
  - Client configs are ready (names:$names). Show one as a QR code to scan with the WireGuard phone app:
        sudo qrencode -t ansiutf8 < /etc/wireguard/clients/<name>.conf
    or copy the file to a computer:  sudo cat /etc/wireguard/clients/<name>.conf   (contains a private key: treat as a password)
  - Add more devices: put names in WG_CLIENTS and re-run  sudo ./setup.sh -m vpn
  - Verify:  sudo wg show
"
    _s_emit "VPN (WireGuard)" "$body"; return 0
  fi
  pub="$(cat /etc/wireguard/server.pub 2>/dev/null)" || pub="<server public key: sudo cat /etc/wireguard/server.pub>"
  addr="${WG_ADDRESS:-10.8.0.1/24}"; base="${addr%/*}"; last="${base##*.}"; peer_ip="${base%.*}.$((last + 1))"
  body="  - Forward UDP ${WG_PORT:-51820} on your router to this server (skip on a VPS; just open it at the provider).
  - Add a device (laptop/phone). On THAT device generate keys (wg genkey | tee priv | wg pubkey) or use the
    WireGuard app's 'empty tunnel', then register its PUBLIC key here:
        printf '\n[Peer]\nPublicKey = %s\nAllowedIPs = %s/32\n' '<DEVICE_PUBLIC_KEY>' '$peer_ip' | sudo tee -a /etc/wireguard/${WG_INTERFACE:-wg0}.conf >/dev/null
        sudo bash -c 'wg syncconf ${WG_INTERFACE:-wg0} <(wg-quick strip ${WG_INTERFACE:-wg0})'
  - The device's config:
        [Interface]
        PrivateKey = <DEVICE_PRIVATE_KEY>
        Address = $peer_ip/32
        DNS = 1.1.1.1

        [Peer]
        PublicKey = $pub
        Endpoint = $ip:${WG_PORT:-51820}
        AllowedIPs = ${base%.*}.0/24        # only VPN + server; use 0.0.0.0/0 to send ALL traffic through here
        PersistentKeepalive = 25
  - Verify:  sudo wg show
"
  _s_emit "VPN (WireGuard)" "$body"
}

steps_backup() {
  local body="" repo
  repo="$(sed -n 's/^RESTIC_REPOSITORY=//p' /etc/restic/env 2>/dev/null)"
  body="  - SAVE THE RESTIC PASSWORD somewhere that is NOT this server (password manager). Without it the backups are unreadable:
        sudo cat /etc/restic/password
  - Run the first backup now and watch it:
        sudo systemctl start serverforge-backup.service
        sudo journalctl -u serverforge-backup -f
  - If this server ever dies: on the new machine, clone serverforge and run
        sudo RESTIC_PASSWORD_FILE=<file with that password> ./setup.sh --rebuild ${repo:-<repository>}
    (settings, passwords, VPN/SSH keys, app data and the config come back; then a dry run, then the run)
  - Prove restores work (do this once, it is the whole point):
        sudo bash -c 'set -a; . /etc/restic/env; [ -r /etc/restic/env.local ] && . /etc/restic/env.local; set +a; restic restore latest --target /tmp/restore-test --include /etc/hostname && cat /tmp/restore-test/etc/hostname'
  - Next scheduled run:  systemctl list-timers serverforge-backup.timer
"
  if [[ "$repo" == /* ]]; then
    body+="  - The repository ($repo) is on this machine: it does not survive this machine dying. Point
    RESTIC_REPOSITORY at another host or cloud storage (credentials go in /etc/restic/env.local).
"
  fi
  _s_emit "Backups (restic)" "$body"
}

# ------------------------------------------------------------------ media stack

_S_MEDIA_PAIRS="jellyfin:8096 jellyseerr:5055 navidrome:4533 audiobookshelf:13378 jellystat:3003 sonarr:8989 radarr:7878 lidarr:8686 prowlarr:9696 bazarr:6767 qbittorrent:8080 sabnzbd:8085"

_s_media_urls() { # prints "  name  http://127.0.0.1:port" for each enabled service
  local pair name port
  for pair in $_S_MEDIA_PAIRS; do
    name="${pair%%:*}"; port="${pair##*:}"
    if _s_has "$name"; then printf '        %-12s http://127.0.0.1:%s\n' "$name" "$port"; fi
  done
  return 0
}

_s_media_ports() {
  local pair name
  for pair in $_S_MEDIA_PAIRS; do
    name="${pair%%:*}"
    if _s_has "$name"; then printf '%s ' "${pair##*:}"; fi
  done
  return 0
}

# where Jellyfin can be reached besides the tunnel, and which apps go out through a VPN
_s_media_reach() {
  local out="" r ip
  if [[ -n "${JELLYFIN_DOMAIN:-}" ]]; then
    out+="  - Jellyfin for everyone: point DNS for ${JELLYFIN_DOMAIN} at $(_s_public_ip), then  https://${JELLYFIN_DOMAIN}$(_s_nat_note "TCP 80 and 443")
"
  elif [[ -n "${JELLYFIN_BIND:-}" && "${JELLYFIN_BIND}" != 127.0.0.1 && "${JELLYFIN_BIND}" != localhost ]]; then
    ip="${JELLYFIN_BIND}"; [[ "$ip" == lan ]] && ip="$(server_ip)"
    out+="  - Jellyfin on your home network (TVs, phones, the Jellyfin apps):  http://$ip:8096
"
    [[ "${JELLYFIN_DISCOVERY:-yes}" == yes ]] && out+="    The Jellyfin apps on the same network list the server by themselves (no address to type).
"
  else
    out+="    (For TVs and phones at home set JELLYFIN_BIND=\"lan\"; for outside, JELLYFIN_DOMAIN with the 'caddy' module.)
"
  fi
  for r in ${MEDIA_ROUTES:-}; do
    [[ "${r#*=}" == direct ]] && continue
    out+="  - ${r%%=*} goes out through the VPN tunnel '${r#*=}' only. Check the address it uses:
        sudo docker exec media-tunnel-${r#*=}-1 wget -qO- https://ipinfo.io/ip
"
  done
  printf '%s' "$out"
}

steps_medialib() {
  _s_emit "Library catalog (medialib)" "  - Your library, independent of Jellyfin:  medialib stats   medialib search <words>   medialib missing-subs en
    medialib export --csv library.csv     JSON API (on the server): http://127.0.0.1:${MEDIALIB_PORT:-8787}/api/stats
  - The first full scan runs in the background (big libraries take a while):  journalctl -u medialib-scan -f
"
}

steps_media() {
  local ports gpu
  ports="$(_s_media_ports)"
  if [[ -e /dev/dri ]]; then
    gpu="  - GPU found: in Jellyfin > Dashboard > Playback > Transcoding choose VAAPI/QSV for hardware transcoding."
  else
    gpu="  - No GPU (/dev/dri) on this host, so Jellyfin will transcode on the CPU. Prefer clients that direct-play."
  fi
  # shellcheck disable=SC2086
  _s_emit "Media stack: how to reach it" "  - Every web UI listens on this server's localhost only (safe by default). To open them from YOUR computer, run
    this in a terminal there and leave it running:
        $(tunnel_cmd $ports)
    then browse to:
$(_s_media_urls)
$(_s_media_reach)
  - Put your media in:  ${MEDIA_ROOT}/movies  ${MEDIA_ROOT}/tv  ${MEDIA_ROOT}/music
    (downloads land in ${MEDIA_ROOT}/downloads; keep everything on one filesystem so imports are instant hardlinks).
$gpu
"
}

# does this *arr still need its first-visit login set up? (0 = yes / unknown)
_s_arr_auth_pending() {
  local app="$1" port ver key m
  case "$app" in
    sonarr) port=8989; ver=v3 ;; radarr) port=7878; ver=v3 ;;
    lidarr) port=8686; ver=v1 ;; prowlarr) port=9696; ver=v1 ;;
    *) return 1 ;;
  esac
  local ov="ML_PORT_${app^^}"; [[ -z "${!ov:-}" ]] || port="${!ov}"
  key="$(sed -n '/<ApiKey>/{s:.*<ApiKey>\(.*\)</ApiKey>.*:\1:p;q}' "$MEDIA_CONFIG_ROOT/$app/config.xml" 2>/dev/null)" || key=""
  [[ -n "$key" ]] || return 0
  # the key goes to curl on stdin, not on its command line
  m="$(printf 'header = "X-Api-Key: %s"\n' "$key" | curl -s --max-time 5 -K - "http://${ML_HOST:-127.0.0.1}:${port}/api/$ver/config/host" 2>/dev/null | jq -r '.authenticationMethod // "unknown"' 2>/dev/null)" || m="unknown"
  [[ "$m" == "none" || "$m" == "unknown" ]]
}

# command that prints an app's API key (shown as a command so the key never lands in logs)
_s_keycmd() { printf "sudo sed -n '/<ApiKey>/{s:.*<ApiKey>\\\\(.*\\\\)</ApiKey>.*:\\\\1:p;q}' %s/%s/config.xml" "$MEDIA_CONFIG_ROOT" "$1"; }

# Jellyseerr is configured by medialink when it can; this says whether it still needs the manual wizard
_s_jellyseerr_done() {
  local port="${ML_PORT_JELLYSEERR:-5055}"
  [[ "$(curl -s --max-time 5 "http://${ML_HOST:-127.0.0.1}:$port/api/v1/settings/public" 2>/dev/null | jq -r '.initialized // false' 2>/dev/null)" == "true" ]]
}

# Bazarr was connected by medialink (its settings file says it uses Sonarr or Radarr)
_s_bazarr_linked() { grep -qE '^  use_(sonarr|radarr): true$' "${MEDIA_CONFIG_ROOT:-/srv/appdata}/bazarr/config/config.yaml" 2>/dev/null; }

steps_medialink() {
  local body="" ports app creds pend="" n=0 s_login=0
  ML_DIR="${ML_DIR:-/etc/serverforge/media}"; creds="$ML_DIR/credentials.env"
  ports="$(_s_media_ports)"

  n=$((n+1)); body+="  $n. Open the web UIs from YOUR computer (they are localhost-only on the server). In a terminal there, leave running:
        $(tunnel_cmd $ports)
     then use http://127.0.0.1:<port> as listed in the 'Media stack' note.
"
  n=$((n+1)); s_login=$n; body+="  $n. Logins serverforge generated are in  $creds  (root only):  sudo cat $creds
        qBittorrent -> QBIT_USER / QBIT_PASS      Jellyfin -> JF_USER / JF_PASS      Navidrome -> ND_USER / ND_PASS
        Sonarr/Radarr/Lidarr/Prowlarr -> ARR_USER / ARR_PASS (one shared login)$(_s_has jellystat && printf '      Jellystat -> JS_USER / JS_PASS' || true)
     Change them in each app if you like, then update that file so re-runs keep working.
"
  for app in sonarr radarr lidarr prowlarr; do
    if _s_has "$app" && _s_arr_auth_pending "$app"; then pend+="$app "; fi
  done
  if [[ -n "$pend" ]]; then
    n=$((n+1)); body+="  $n. First visit to  ${pend}: each app makes you create its own login (Authentication = Forms, then a username
     and password) so nobody on your network can open it. Do this once per app. The API keys stay the same, so
     everything serverforge connected keeps working.
"
  fi
  if _s_has jellyfin; then
    n=$((n+1)); body+="  $n. Jellyfin (http://127.0.0.1:8096): sign in with the admin from step $s_login. The libraries (Movies, Shows, Music) exist;
     they fill up as soon as files appear in ${MEDIA_ROOT}. Add family accounts under Dashboard > Users.
     Dashboard > Plugins shows what serverforge installed; plugin settings (e.g. an OpenSubtitles login) are yours to enter.
"
  fi
  if _s_has jellyseerr && ! _s_jellyseerr_done; then
    n=$((n+1)); body+="  $n. Jellyseerr (http://127.0.0.1:5055) - one-time wizard (serverforge could not do it for you), because it signs users in through Jellyfin:
       a. 'Sign in with Jellyfin' > server URL  http://jellyfin:8096  > the Jellyfin admin from step $s_login > Save.
       b. Sync libraries > enable Movies and Shows > Continue.
       c. Add Radarr:  Hostname  radarr   Port  7878   API key  (show it: $(_s_keycmd radarr))
          then Test > pick the quality profile and root folder  /data/movies.
       d. Add Sonarr:  Hostname  sonarr   Port  8989   API key  (show it: $(_s_keycmd sonarr))
          then Test > quality profile, root folder  /data/tv, enable season folders.
       e. Finish. Requests made here now flow to Radarr/Sonarr > downloaders > Jellyfin automatically.
"
  fi
  if _s_has bazarr && _s_bazarr_linked; then
    n=$((n+1)); body+="  $n. Bazarr (http://127.0.0.1:6767) is connected to Sonarr/Radarr and looks for subtitles in: ${BAZARR_LANGUAGES:-${JELLYFIN_METADATA_LANG:-en}}.
$( [[ "${BAZARR_PROVIDERS:-auto}" == none ]] && echo "     One thing left: Settings > Providers > add at least one (most want your own free account, e.g. OpenSubtitles.com)." \
   || echo "     Providers that need no account are on (subtitles inside the files, YIFY, TVsubtitles, Subf2m). For more
     and better matches add one with a free account of yours: Settings > Providers > OpenSubtitles.com.")
"
  elif _s_has bazarr; then
    n=$((n+1)); body+="  $n. Bazarr (http://127.0.0.1:6767) - subtitles:
       a. Settings > Sonarr: enable, Address  sonarr  Port  8989  API key  ($(_s_keycmd sonarr)) > Test > Save.
       b. Settings > Radarr: enable, Address  radarr  Port  7878  API key  ($(_s_keycmd radarr)) > Test > Save.
       c. Settings > Languages: add your language(s) and a Languages Profile, set it as default.
       d. Settings > Providers: add at least one (e.g. OpenSubtitles.com needs your own free account).
"
  fi
  if _s_has prowlarr && ! grep -qvE '^[[:space:]]*(#|$)' "$ML_DIR/indexers.list" 2>/dev/null; then
    n=$((n+1)); body+="  $n. You have no indexers yet (nothing downloads without them). Either:
       - add lines to  $ML_DIR/indexers.list  (format in the README) and run:  sudo ./setup.sh -m medialink -y
       - or add them in Prowlarr (http://127.0.0.1:9696) > Indexers > Add Indexer; they sync to Sonarr/Radarr by themselves.
     Then Prowlarr > Indexers > the 'test all' button, and fix any red ones (bad key, or tick FlareSolverr).
"
  fi
  if _s_has sabnzbd && ! grep -qvE '^[[:space:]]*(#|$)' "$ML_DIR/usenet.list" 2>/dev/null; then
    n=$((n+1)); body+="  $n. SABnzbd has no Usenet provider (needed only if you use Usenet). Add lines to  $ML_DIR/usenet.list
     and re-run:  sudo ./setup.sh -m medialink -y     (or SABnzbd > Config > Servers > Add Server)
     Provider details are on your Usenet provider's account page: host, port 563, SSL on, username, password.
"
  fi
  if _s_has sonarr || _s_has radarr; then
    n=$((n+1)); body+="  $n. Add your first title: Sonarr/Radarr > Add New. Check Settings > Profiles and pick your quality profile.
     Everything else (client, folders, categories) is already set.
"
  fi
  if _s_has qbittorrent && [[ " ${MEDIA_ROUTES:-} " != *" qbittorrent="* || " ${MEDIA_ROUTES:-} " == *" qbittorrent=direct "* ]]; then
    n=$((n+1)); body+="  $n. Privacy: torrent traffic leaves this server's real IP. If that matters, send qBittorrent through a VPN
     tunnel before using public trackers: MEDIA_ROUTES=\"qbittorrent=<name>\" in your config (see TUNNELS_DIR). Usenet is unaffected.
"
  fi
  _s_emit "Media apps: finish the parts that need YOUR accounts" "$body"
}

# ------------------------------------------------------------------ dockerui / dashboard
steps_dockerui() {
  local port="${DOCKERUI_PORT:-9000}" bind="${DOCKERUI_BIND:-127.0.0.1}" body=""
  body+="  - Portainer (Docker management UI) is listening on $bind:$port.
"
  if [[ "$bind" == "127.0.0.1" ]]; then
    body+="    From YOUR computer:  $(tunnel_cmd "$port")
    then open  http://127.0.0.1:$port
"
  else
    body+="    Open  http://$(server_ip):$port   (plain HTTP: use a VPN or put Caddy in front)
"
  fi
  body+="  - Login: user '${PORTAINER_USER:-${DOCKERUI_USER:-admin}}', password:  sudo cat ${DOCKERUI_CRED_DIR:-/etc/serverforge/dockerui}/credentials.env
"
  [[ "${DOCKERUI_ACCESS:-full}" == readonly ]] && body+="  - Read-only: Portainer sees containers, logs and stats, but every change is refused (DOCKERUI_ACCESS=readonly).
    Its buttons still show; they fail with \"forbidden\". Manage containers with docker compose on the server.
"
  _s_emit "Docker UI (Portainer)" "$body"
}

steps_dashboard() {
  local port="${DASH_PORT:-8880}" bind="${DASH_BIND:-127.0.0.1}" body="" conf="/etc/serverforge/dashboard"
  if [[ -n "${DASH_DOMAIN:-}" ]]; then
    body+="  - Point DNS for ${DASH_DOMAIN} at $(_s_public_ip) (A/AAAA record), then open  https://${DASH_DOMAIN}
    Caddy fetches the certificate by itself once ports 80/443 are reachable.$(_s_nat_note "TCP 80 and 443")
"
  elif [[ "$bind" == "127.0.0.1" || "$bind" == "localhost" ]]; then
    body+="  - From YOUR computer:  $(tunnel_cmd "$port")
    then open  http://127.0.0.1:$port
"
  else
    body+="  - Open  http://$(server_ip):$port  (plain HTTP: keep it on a LAN/VPN)
"
  fi
  body+="  - Login: user '${DASH_USER:-admin}', password:  sudo cat $conf/password
    (change it:  sudo ./setup.sh -m dashboard  with DASH_PASSWORD set in your config)
"
  _s_emit "Dashboard" "$body"
}

# ------------------------------------------------------------------ iptv (Tunarr / ErsatzTV)

steps_iptv() {
  local engine="${IPTV_ENGINE:-tunarr}" svc cport port reach url body name guide m3u filler hw=""
  case "$engine" in
    ersatztv) name="ErsatzTV"; svc=ersatztv; cport=8409; guide="/iptv/xmltv.xml"; m3u="/iptv/channels.m3u" ;;
    *)        name="Tunarr";   svc=tunarr;   cport=8000; guide="/api/xmltv.xml";  m3u="/api/channels.m3u" ;;
  esac
  port="${IPTV_PORT:-$cport}"
  filler="$(_iptv_filler_in "${MEDIA_ROOT:-/srv/media}" "${IPTV_FILLER_DIR:-${MEDIA_ROOT:-/srv/media}/filler}")"
  [[ "${IPTV_HW_ACCEL:-yes}" == yes && -e "${IPTV_DRI:-/dev/dri}" ]] && hw=1
  reach="$(_s_reach "" "${IPTV_BIND:-127.0.0.1}" "$port")"
  url="$(head -n1 <<<"$reach")"
  body="1. Open $name:
$(tail -n +2 <<<"$reach")
"
  if [[ "$url" == http://127.0.0.1:* ]]; then
    body+="    It has no login of its own, which is why it stays on localhost. You watch through Jellyfin anyway.
"
  else
    body+="    It has no login of its own: anyone who can reach that address can change your channels.
    IPTV_BIND=127.0.0.1 (the default) keeps it private; you watch through Jellyfin anyway.
"
  fi
  body+="2. Connect it to Jellyfin:
  - In Jellyfin: Dashboard > API Keys (under Advanced) > +, name it '$svc', copy the key.
"
  if [[ "$engine" == ersatztv ]]; then
    body+="  - In ErsatzTV: Media Sources > Jellyfin > Add: address  http://jellyfin:8096  and that API key,
    then pick the libraries to synchronize.
"
  else
    body+="  - In Tunarr: Settings > Sources > Add > Jellyfin: URL  http://jellyfin:8096  and that API key,
    then pick the libraries to synchronize.
"
  fi
  body+="  - Your media is mounted at /data, the same path as in Jellyfin, so files play straight from disk
    (no path replacements needed).
3. Build channels: themed channels, a series in order, movie blocks, music, filler and blank spots.
  - Bumpers, idents, fake ads and other filler: put them in ${IPTV_FILLER_DIR:-${MEDIA_ROOT:-/srv/media}/filler}
    ($filler inside $name), add that folder as a local \"Other Videos\" library, and use it for filler.
"
  if [[ -n "$hw" ]]; then
    body+="  - The GPU is passed through: choose VAAPI or QSV (device /dev/dri/renderD128) in $name's FFmpeg settings.
"
  fi
  body+="4. Add the channels to Jellyfin: Dashboard > Live TV.
  - Tuner Devices > + > type 'HD Homerun', URL  http://$svc:$cport
  - TV Guide Data Providers > + > XMLTV, File or URL  http://$svc:$cport$guide
    (these names work because Jellyfin and $name share the media stack's network)
5. Dashboard > Scheduled Tasks > 'Refresh Guide' > run, then open Live TV in any Jellyfin app
   (TV, phone, browser) and tune in. Changed a schedule later? Run 'Refresh Guide' again.
  - Other IPTV players (VLC, TiviMate, Kodi), wherever this address is reachable:
        playlist  $url$m3u
        guide     $url$guide
"
  _s_emit "Live TV channels: $name" "$body"
}

# ------------------------------------------------------------------ cloud (Nextcloud) / photos (Immich)

# how a browser reaches a service: "URL|instructions" for domain, LAN or tunnel access
_s_reach() { # domain bind port [extra tunnel ports...]
  local domain="$1" bind="$2" port="$3"; shift 3
  if [[ -n "$domain" ]]; then
    printf '%s\n' "https://$domain"
    printf '  - Point DNS for %s at %s (A record), then open  https://%s\n    Caddy gets the certificate by itself once ports 80/443 are reachable.%s\n    At home without "NAT loopback"? Add a local DNS record (router or Pi-hole):  %s -> %s\n' \
      "$domain" "$(_s_public_ip)" "$domain" "$(_s_nat_note "TCP 80 and 443")" "$domain" "$(server_ip)"
  elif [[ "$bind" == "127.0.0.1" || -z "$bind" ]]; then
    printf '%s\n' "http://127.0.0.1:$port"
    printf '  - From YOUR computer, keep this running:  %s\n    then open  http://127.0.0.1:%s\n    (Phones and other devices: set a domain for HTTPS, or bind to the LAN.)\n' "$(tunnel_cmd "$port" "$@")" "$port"
  else
    local ip="$bind"
    [[ "$bind" == "lan" ]] && ip="$(server_ip)"
    printf '%s\n' "http://$ip:$port"
    printf '  - Open  http://%s:%s  from any device on your LAN (plain HTTP: fine at home, never over the internet).\n    Give this server a fixed LAN address (a DHCP reservation in your router): the service is bound to it.\n' "$ip" "$port"
  fi
}

steps_cloud() {
  local etc="${CLOUD_ETC:-/etc/serverforge/cloud}" port="${CLOUD_PORT:-8081}" reach url body extra=()
  [[ "${CLOUD_OFFICE:-collabora}" == "collabora" ]] && extra=("${CLOUD_OFFICE_PORT:-9980}")
  reach="$(_s_reach "${CLOUD_DOMAIN:-}" "${CLOUD_BIND:-127.0.0.1}" "$port" "${extra[@]}")"
  url="$(head -n1 <<<"$reach")"
  body="$(tail -n +2 <<<"$reach")
  - Sign in as '${CLOUD_ADMIN_USER:-admin}'. Its password, and the first passwords of the family accounts:
        sudo cat $etc/credentials.env
    Ask everyone to change theirs: avatar > Personal settings > Security.
"
  if [[ "$url" == http://127.0.0.1:* ]]; then
    body+="  - Phones and sync clients need to reach it without a tunnel: set CLOUD_DOMAIN (HTTPS, from anywhere)
    or CLOUD_BIND=lan (at home), then:  sudo ./setup.sh -m cloud
"
  else
    body+="  - Your devices:
        computers  Nextcloud desktop client (nextcloud.com/install), server address  $url
        phones     the Nextcloud app; for calendar and contacts DAVx5 (Android) or Settings > Calendar/Contacts (iPhone):
                   server  $url/remote.php/dav , your user name and an app password (Settings > Security > Devices & sessions)
"
  fi
  if [[ "${CLOUD_OFFICE:-collabora}" == "collabora" ]]; then
    body+="  - Office: open any .docx .xlsx .pptx .odt in Files and it opens in the browser, editable together in real time.
"
  fi
  body+="  - Let Nextcloud send e-mail (password resets, share notifications): Administration settings > Basic settings > Email server.
  - Check Administration settings > Overview once; it lists anything else worth fixing on your setup.
  - Updates (Nextcloud moves one major version at a time):  cd ${CLOUD_DIR:-/srv/appdata/cloud} && sudo docker compose pull && sudo docker compose up -d
"
  local what="drive, calendar, contacts"
  [[ "${CLOUD_OFFICE:-collabora}" == "collabora" ]] && what+=", office"
  _s_emit "Your cloud: Nextcloud ($what)" "$body"
}

steps_photos() {
  local etc="${PHOTOS_ETC:-/etc/serverforge/photos}" port="${PHOTOS_PORT:-2283}" reach url body
  reach="$(_s_reach "${PHOTOS_DOMAIN:-}" "${PHOTOS_BIND:-127.0.0.1}" "$port")"
  url="$(head -n1 <<<"$reach")"
  body="$(tail -n +2 <<<"$reach")
  - Sign in with the admin e-mail and password (family accounts are in the same file):
        sudo cat $etc/credentials.env
    The first sign-in walks you through a few choices (theme, map, storage template).
"
  if [[ "$url" == http://127.0.0.1:* ]]; then
    body+="  - Phones back up only when they can reach Immich: set PHOTOS_DOMAIN (HTTPS, from anywhere) or PHOTOS_BIND=lan
    (at home), then:  sudo ./setup.sh -m photos
"
  else
    body+="  - On each phone: install the Immich app, server  $url , sign in, then tap the cloud icon and turn on backup.
"
  fi
  body+="  - Coming from Google Photos: export with Google Takeout, then import with immich-go (github.com/simulot/immich-go),
    which keeps dates, albums and locations.
  - Updates:  cd ${PHOTOS_DIR:-/srv/appdata/photos} && sudo docker compose pull && sudo docker compose up -d
    (read the release notes first when the major version changes)
"
  _s_emit "Your photos: Immich" "$body"
}

steps_gateway() {
  local etc="${GATEWAY_ROOT:-}/etc/serverforge/gateway" body="" f url=""
  [[ -n "${GATEWAY_DOMAIN:-}" ]] && url="https://$GATEWAY_DOMAIN"
  [[ -n "${GATEWAY_URL:-}" ]] && url="$GATEWAY_URL"
  [[ -z "$url" && -n "${DNS_DOMAIN:-}" && "${LOCAL_HTTPS:-no}" == yes ]] && url="https://gateway.$DNS_DOMAIN"
  if [[ -z "$url" ]]; then
    body+="  - The app has no address to reach this server: set GATEWAY_DOMAIN (a public name), the dns module with
    LOCAL_HTTPS=\"yes\" (gateway.<DNS_DOMAIN> at home), or GATEWAY_URL, then run  sudo ./setup.sh -m gateway
"
  elif [[ -n "${GATEWAY_DOMAIN:-}" ]]; then
    body+="  - Point DNS for ${GATEWAY_DOMAIN} at $(_s_public_ip) (A/AAAA record); Caddy fetches the certificate itself.$(_s_nat_note "TCP 80 and 443")
"
  fi
  for f in "$etc"/keys/*.sfkey; do
    [[ -e "$f" ]] || continue
    body+="  - Keyfile waiting to go to its device: $f
    In the app: Add server > scan it (sudo qrencode -t ANSIUTF8 < $f) or import the file. Then delete it here:
    sudo rm $f
"
  done
  [[ -s "$etc/passwords.env" ]] && body+="  - Passwords of the new accounts:  sudo cat $etc/passwords.env   (each person changes theirs:
    sudo sf-gateway user passwd NAME; then delete that line)
"
  _s_emit "Gateway (serverforge app)" "$body"
}
