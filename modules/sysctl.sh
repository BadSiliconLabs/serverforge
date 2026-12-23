#!/usr/bin/env bash
# sysctl: network and kernel hardening plus sensible server tuning.
# shellcheck shell=bash

module_sysctl() {
  write_file /etc/sysctl.d/99-serverforge.conf 0644 <<'EOF'
# managed by serverforge

# --- network hardening ---
# loose (2), not strict (1): strict mode breaks VPN exit nodes / subnet routers (Tailscale warns
# about it), asymmetric routing and multi-homed hosts, for little gain on a server
net.ipv4.conf.all.rp_filter = 2
net.ipv4.conf.default.rp_filter = 2
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.icmp_ignore_bogus_error_responses = 1
net.ipv4.tcp_syncookies = 1
net.ipv4.conf.all.log_martians = 1

# --- kernel hardening ---
kernel.kptr_restrict = 2
kernel.dmesg_restrict = 1
kernel.unprivileged_bpf_disabled = 1
fs.protected_hardlinks = 1
fs.protected_symlinks = 1
fs.suid_dumpable = 0

# --- server tuning ---
vm.swappiness = 10
fs.inotify.max_user_watches = 524288
fs.inotify.max_user_instances = 1024
net.core.somaxconn = 4096
net.ipv4.tcp_fastopen = 3
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF

  # bbr needs the module; try to load but do not fail if absent
  run modprobe tcp_bbr 2>/dev/null || true
  if [[ "$DRY_RUN" != "1" ]]; then
    ensure_line /etc/modules-load.d/serverforge.conf tcp_bbr
    sysctl --system >/dev/null 2>&1 || warn "some sysctl keys were not applicable on this kernel"
  fi

  # swap: add a small swapfile on tiny VPSes with none configured
  if [[ "$DRY_RUN" != "1" ]] && [[ -z "$(swapon --show --noheadings 2>/dev/null)" ]]; then
    local mem_mb
    mem_mb="$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)"
    if [[ "$mem_mb" -lt 2048 ]] && [[ ! -e /swapfile ]]; then
      log "low-memory host (${mem_mb}MB) with no swap: creating 1G swapfile"
      if [[ "$(findmnt -no FSTYPE / 2>/dev/null)" == "btrfs" ]]; then
        warn "root is on btrfs: skipping the swapfile (it needs a dedicated no-COW subvolume)"
      elif { fallocate -l 1G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=1024 status=none; } \
          && chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile; then
        ensure_line /etc/fstab "/swapfile none swap sw 0 0"
      else
        warn "could not create a swapfile; continuing without swap"
        swapoff /swapfile 2>/dev/null || true
        rm -f /swapfile
      fi
    fi
  fi
}
