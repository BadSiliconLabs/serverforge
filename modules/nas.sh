#!/usr/bin/env bash
# nas: Samba shares (and optional NFS exports) under NAS_SHARE_ROOT.
# shellcheck shell=bash
#
# Access is limited to this machine's LAN and the VPN subnet (WireGuard or Tailscale, when present),
# both in Samba itself and in the firewall, so the shares are never offered to the internet.

# Samba has its own password database: ask for one, or generate one and keep it root-only
_nas_set_smb_password() {
  local pw="" pw2="" generated=0 dir=/etc/serverforge/nas
  if is_interactive; then
    pw="$(ask_secret "Samba (network share) password for $NAS_SAMBA_USER (empty = generate one)")"
    [[ -n "$pw" ]] && pw2="$(ask_secret "Repeat password")"
    if [[ -n "$pw" && "$pw" != "$pw2" ]]; then warn "passwords differ; generating one instead"; pw=""; fi
  fi
  [[ -n "$pw" ]] || { pw="$(gen_secret 12)"; generated=1; }
  printf '%s\n%s\n' "$pw" "$pw" | smbpasswd -a -s "$NAS_SAMBA_USER" >/dev/null || { warn "smbpasswd failed; run: sudo smbpasswd -a $NAS_SAMBA_USER"; return 0; }
  if [[ $generated -eq 1 ]]; then
    install -d -m 700 "$dir"
    ( umask 077; printf '%s\n' "$pw" >"$dir/smb-password-$NAS_SAMBA_USER" )
    ok "Samba password generated for $NAS_SAMBA_USER: sudo cat $dir/smb-password-$NAS_SAMBA_USER"
  else
    ok "Samba password set for $NAS_SAMBA_USER"
  fi
}

# the VPN subnets whose clients may use the shares
_nas_vpn_nets() {
  local wg="/etc/wireguard/${WG_INTERFACE:-wg0}.conf" addr
  if [[ -r "$wg" ]]; then
    addr="$(sed -n 's/^[[:space:]]*Address[[:space:]]*=[[:space:]]*\([0-9.]*\/[0-9]*\).*/\1/p' "$wg" | head -n1)"
    [[ -n "$addr" ]] && printf '%s ' "$(cidr_network "$addr")"
  fi
  if [[ "${VPN_TYPE:-}" == "tailscale" ]] || have tailscale; then printf '%s ' "100.64.0.0/10"; fi
  return 0
}

# Samba renamed "smb encrypt" to "server smb encrypt" in 4.15
_nas_encrypt_line() {
  local v
  v="$(smbd -V 2>/dev/null | grep -oE '[0-9]+\.[0-9]+' | head -n1)" || v=""
  if [[ -n "$v" ]] && { [[ "${v%%.*}" -lt 4 ]] || [[ "${v%%.*}" -eq 4 && "${v#*.}" -lt 15 ]]; }; then
    echo "   smb encrypt = desired"
  else
    echo "   server smb encrypt = desired"
  fi
}

module_nas() {
  cfg NAS_SHARE_ROOT "/srv/storage"
  cfg NAS_SAMBA_SHARES "public"
  cfg NAS_SAMBA_USER "$ADMIN_USER"
  cfg NAS_ENABLE_NFS "no"
  cfg FW_ALLOW_FROM_LAN ""
  if [[ -z "$FW_ALLOW_FROM_LAN" || "$FW_ALLOW_FROM_LAN" == "auto" ]]; then
    FW_ALLOW_FROM_LAN="$(lan_cidr)"
    [[ -n "$FW_ALLOW_FROM_LAN" ]] && log "detected LAN $FW_ALLOW_FROM_LAN"
  fi
  cfg NAS_NFS_CLIENTS "$FW_ALLOW_FROM_LAN"

  # IPv4 LAN + VPN, plus IPv6 on the LAN (link-local and the LAN's prefixes): Windows often
  # reaches \\host over IPv6 first, and a refusal there is an error, not a fallback to IPv4
  local vpn_nets allowed allowed6
  vpn_nets="$(_nas_vpn_nets)"
  allowed="$(trim "$FW_ALLOW_FROM_LAN $vpn_nets")"
  allowed6="$(trim "fe80::/10 $(lan_cidr6)")"
  if [[ -n "$allowed" ]]; then
    log "shares will be reachable from: $allowed $allowed6"
  else
    warn "no private LAN or VPN found: the shares will only be reachable from this machine. Set FW_ALLOW_FROM_LAN or add the vpn module."
    allowed6=""
  fi

  if ! id "$NAS_SAMBA_USER" >/dev/null 2>&1; then
    if [[ "$DRY_RUN" == "1" ]]; then
      warn "user '$NAS_SAMBA_USER' does not exist yet (it would be created by the user module)"
    else
      die "NAS_SAMBA_USER '$NAS_SAMBA_USER' does not exist (run the user module first)"
    fi
  fi
  local group
  group="$(id -gn "$NAS_SAMBA_USER" 2>/dev/null || echo "$NAS_SAMBA_USER")"

  pkg_install samba
  run mkdir -p "$NAS_SHARE_ROOT"

  local conf="" s
  for s in ${NAS_SAMBA_SHARES//,/ }; do
    [[ "$s" =~ ^[A-Za-z0-9._-]+$ ]] || die "invalid share name: $s"
    if [[ ! -d "$NAS_SHARE_ROOT/$s" ]]; then
      run mkdir -p "$NAS_SHARE_ROOT/$s"
      run chown "$NAS_SAMBA_USER:$group" "$NAS_SHARE_ROOT/$s"
      run chmod 2775 "$NAS_SHARE_ROOT/$s"
    fi
    conf+="
[$s]
   path = $NAS_SHARE_ROOT/$s
   browseable = yes
   read only = no
   valid users = $NAS_SAMBA_USER
   create mask = 0664
   directory mask = 2775
"
  done

  # your own shares/settings go here: serverforge never touches this file after creating it
  if [[ ! -f /etc/samba/smb.local.conf && "$DRY_RUN" != "1" ]]; then
    install -d -m 0755 /etc/samba
    cat >/etc/samba/smb.local.conf <<'EOF'
# Your own Samba shares and settings. serverforge rewrites smb.conf, but never this file.
# Example:
# [photos]
#    path = /srv/storage/photos
#    valid users = alice
#    read only = no
EOF
  fi

  local check=(true)
  have testparm && check=(testparm -s {})
  write_file_checked /etc/samba/smb.conf 0644 "${check[@]}" <<EOF
# managed by serverforge: re-runs rewrite this file. Put your own shares in /etc/samba/smb.local.conf
[global]
   server role = standalone server
   workgroup = WORKGROUP
   server string = %h NAS
   map to guest = never
   server min protocol = SMB2
$(_nas_encrypt_line)
   log file = /var/log/samba/log.%m
   max log size = 1000
   load printers = no
   printing = bsd
   printcap name = /dev/null
   disable spoolss = yes
   # only this machine, the LAN and the VPN may connect
   hosts allow = 127.0.0.1 ::1 $allowed $allowed6
   hosts deny = ALL
$conf
include = /etc/samba/smb.local.conf
EOF

  local unit="smbd"
  svc_exists smbd || unit="smb"
  svc_enable_now "$unit"
  [[ "$FILE_CHANGED" -eq 1 ]] && svc_restart "$unit"

  if [[ "$DRY_RUN" != "1" ]] && ! pdbedit -L 2>/dev/null | grep -q "^$NAS_SAMBA_USER:"; then
    _nas_set_smb_password
  fi

  # firewall: SMB (and NFS) for the LAN and VPN only; nothing is opened to the internet
  local net
  if is_debian_family && have ufw; then
    for net in $allowed $allowed6; do
      run ufw allow from "$net" to any port 139,445 proto tcp comment 'serverforge smb'
      if is_true "$NAS_ENABLE_NFS"; then run ufw allow from "$net" to any port 2049 proto tcp comment 'serverforge nfs'; fi
    done
  elif have firewall-cmd && firewall-cmd --state >/dev/null 2>&1; then
    for net in $allowed; do
      run firewall-cmd --permanent --add-rich-rule="rule family=ipv4 source address=$net service name=samba accept"
      if is_true "$NAS_ENABLE_NFS"; then run firewall-cmd --permanent --add-rich-rule="rule family=ipv4 source address=$net service name=nfs accept"; fi
    done
    run firewall-cmd --reload
  fi

  # ---- NFS (optional) ----
  if is_true "$NAS_ENABLE_NFS"; then
    [[ -n "$NAS_NFS_CLIENTS" ]] || die "NAS_ENABLE_NFS=yes needs NAS_NFS_CLIENTS (e.g. 192.168.1.0/24): no private LAN was detected"
    if is_debian_family; then pkg_install nfs-kernel-server; else pkg_install nfs-utils; fi
    local exports="" c
    for c in $NAS_NFS_CLIENTS; do
      exports+="$NAS_SHARE_ROOT $c(rw,sync,no_subtree_check,root_squash)
"
    done
    write_file /etc/exports 0644 < <(printf '%s' "# managed by serverforge
$exports")
    local nfs_unit="nfs-kernel-server"
    svc_exists nfs-kernel-server || nfs_unit="nfs-server"
    svc_enable_now "$nfs_unit"
    [[ "$FILE_CHANGED" -eq 1 ]] && run exportfs -ra
  fi
  return 0
}
