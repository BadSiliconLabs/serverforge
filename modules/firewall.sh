#!/usr/bin/env bash
# firewall: ufw (Debian family) or firewalld (RHEL family). Default deny incoming.
# shellcheck shell=bash

_split_csv() { tr ',' ' ' <<<"$1"; }

module_firewall() {
  cfg SSH_PORT "22"
  cfg FW_ALLOW_TCP "80,443"
  cfg FW_ALLOW_UDP ""
  cfg FW_ALLOW_FROM_LAN ""
  if [[ "$FW_ALLOW_FROM_LAN" == "auto" ]]; then
    FW_ALLOW_FROM_LAN="$(trim "$(lan_cidr) $(lan_cidr6)")"   # the LAN's IPv4 subnet and its IPv6 prefixes
    if [[ -n "$FW_ALLOW_FROM_LAN" ]]; then log "FW_ALLOW_FROM_LAN=auto -> $FW_ALLOW_FROM_LAN"
    else warn "FW_ALLOW_FROM_LAN=auto, but this server is not on a private LAN; nothing extra is opened"; fi
  fi

  # every port sshd really listens on stays open, not just SSH_PORT (e.g. after the ssh module
  # had to roll a port change back, or with extra Port lines of your own)
  local ssh_ports="$SSH_PORT" sp
  if have sshd; then
    mkdir -p /run/sshd 2>/dev/null || true
    for sp in $( { sshd -T 2>/dev/null || true; } | awk '$1 == "port" { print $2 }'); do
      [[ " $ssh_ports " == *" $sp "* ]] || ssh_ports+=" $sp"
    done
  fi

  if is_debian_family; then
    pkg_install ufw
    local p ufwdef="${UFW_DEFAULTS:-/etc/default/ufw}"
    # ufw filters IPv6 only with IPV6=yes; with "no" every service would be open over IPv6
    if [[ -f "$ufwdef" ]] && ! grep -q '^IPV6=yes' "$ufwdef"; then
      if grep -q '^IPV6=' "$ufwdef"; then write_file "$ufwdef" 0644 < <(sed 's/^IPV6=.*/IPV6=yes/' "$ufwdef")
      else write_file "$ufwdef" 0644 < <(cat "$ufwdef"; echo "IPV6=yes"); fi
      log "ufw now filters IPv6 too (IPV6=yes)"
    fi
    # allow SSH first so we never cut our own session
    for sp in $ssh_ports; do run ufw allow "${sp}/tcp" comment 'ssh'; done
    run ufw default deny incoming
    run ufw default allow outgoing
    for p in $(_split_csv "$FW_ALLOW_TCP"); do run ufw allow "${p}/tcp"; done
    for p in $(_split_csv "$FW_ALLOW_UDP"); do run ufw allow "${p}/udp"; done
    for p in $FW_ALLOW_FROM_LAN; do run ufw allow from "$p" comment 'lan'; done
    # Docker bypasses ufw for published ports; note it so the user knows
    if have docker || [[ ",${MODULES}," == *",docker,"* ]]; then
      warn "Docker publishes ports directly via iptables and bypasses ufw. Bind containers to 127.0.0.1 or use the DOCKER-USER chain for strict control."
    fi
    if ! ufw status 2>/dev/null | grep -q "Status: active"; then
      run ufw --force enable
    else
      run ufw reload
    fi
  elif is_rhel_family; then
    pkg_install firewalld
    svc_enable_now firewalld
    local p
    for sp in $ssh_ports; do run firewall-cmd --permanent --add-port="${sp}/tcp"; done
    for p in $(_split_csv "$FW_ALLOW_TCP"); do run firewall-cmd --permanent --add-port="${p}/tcp"; done
    for p in $(_split_csv "$FW_ALLOW_UDP"); do run firewall-cmd --permanent --add-port="${p}/udp"; done
    for p in $FW_ALLOW_FROM_LAN; do run firewall-cmd --permanent --add-rich-rule="rule family=$([[ "$p" == *:* ]] && echo ipv6 || echo ipv4) source address=$p accept"; done
    run firewall-cmd --reload
  else
    warn "firewall module: unsupported package manager ($PKG); skipping"
    return 0
  fi
  ok "firewall configured (ssh:${ssh_ports// /,}, tcp:${FW_ALLOW_TCP:-none}, udp:${FW_ALLOW_UDP:-none})"
}
