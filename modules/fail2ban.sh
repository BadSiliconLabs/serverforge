#!/usr/bin/env bash
# fail2ban: ban brute-force SSH attempts.
# shellcheck shell=bash

module_fail2ban() {
  cfg SSH_PORT "22"
  cfg F2B_BANTIME "1h"
  cfg F2B_FINDTIME "10m"
  cfg F2B_MAXRETRY "5"
  cfg F2B_IGNOREIP ""

  ensure_epel fail2ban || true   # RHEL family: fail2ban is in EPEL
  pkg_install fail2ban

  local backend="auto" banaction="iptables-multiport"
  if is_debian_family && have ufw; then banaction="ufw"; fi
  if is_rhel_family && have firewall-cmd; then banaction="firewallcmd-rich-rules"; fi
  # systemd journal backend works on all modern distros without log files (Debian 12+ has no auth.log);
  # it needs the python bindings, which apt would only pull in as a "Recommends"
  if have systemctl; then
    backend="systemd"
    if is_debian_family || is_rhel_family; then pkg_install python3-systemd || warn "python3-systemd not available; fail2ban may not read the journal"; fi
  fi

  write_file /etc/fail2ban/jail.d/serverforge.local 0644 <<EOF
# managed by serverforge
[DEFAULT]
bantime  = $F2B_BANTIME
findtime = $F2B_FINDTIME
maxretry = $F2B_MAXRETRY
ignoreip = 127.0.0.1/8 ::1 $F2B_IGNOREIP
banaction = $banaction
backend = $backend

[sshd]
enabled = true
port    = $SSH_PORT
EOF

  svc_enable_now fail2ban
  [[ "$FILE_CHANGED" -eq 1 ]] && svc_restart fail2ban
  return 0
}
