#!/usr/bin/env bash
# updates: apply pending updates and enable unattended security updates.
# shellcheck shell=bash

module_updates() {
  cfg AUTO_REBOOT "no"
  cfg AUTO_REBOOT_TIME "04:00"

  if is_debian_family; then
    pkg_refresh
    run "${APT_ENV[@]}" apt-get "${APT_OPTS[@]}" -y -qq upgrade
    pkg_install unattended-upgrades apt-listchanges

    local reboot="false"
    is_true "$AUTO_REBOOT" && reboot="true"

    write_file /etc/apt/apt.conf.d/20auto-upgrades 0644 <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF

    write_file /etc/apt/apt.conf.d/52serverforge-unattended 0644 <<EOF
// managed by serverforge
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
Unattended-Upgrade::Automatic-Reboot "$reboot";
Unattended-Upgrade::Automatic-Reboot-Time "$AUTO_REBOOT_TIME";
EOF
    svc_enable_now unattended-upgrades || true
  elif is_rhel_family; then
    run "$PKG" -y -q upgrade
    pkg_install dnf-automatic
    run sed -i 's/^apply_updates.*/apply_updates = yes/' /etc/dnf/automatic.conf || true
    run systemctl enable --now dnf-automatic.timer
  else
    warn "updates module: automatic updates not implemented for $PKG; running a one-off upgrade only"
    case "$PKG" in
      pacman) warn "Arch: partial upgrades are unsafe; update manually with pacman -Syu" ;;
      zypper) run zypper -n -q update ;;
    esac
  fi
}
