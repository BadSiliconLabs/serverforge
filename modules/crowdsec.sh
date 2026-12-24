#!/usr/bin/env bash
# crowdsec: CrowdSec instead of (or next to) fail2ban: bans attackers seen here and the ones the community already reported.
# shellcheck shell=bash
#
#   - CrowdSec from its own signed apt repository, with the iptables firewall bouncer (it works with
#     ufw and Docker's rules); SSH failures are read from the journal (Debian 12+ has no auth.log);
#   - the community blocklist comes with it (CrowdSec shares which addresses attacked you, nothing else);
#   - CROWDSEC_WHITELIST: addresses and networks never banned (yours); private ranges are never banned
#     anyway (CrowdSec's own whitelist);
#   - to replace fail2ban, take "fail2ban" out of MODULES: this module then switches it off. With both
#     in MODULES, both run (it works, but each bans on its own).
# Debian/Ubuntu. CROWDSEC_ROOT (tests) prefixes the files it writes; CROWDSEC_CSCLI the cscli command.

module_crowdsec() {
  cfg CROWDSEC_WHITELIST "${F2B_IGNOREIP:-}"
  cfg CROWDSEC_API_PORT "8070"    # its local API (127.0.0.1); CrowdSec's own 8080 is qBittorrent's
  local R="${CROWDSEC_ROOT:-}" cscli="${CROWDSEC_CSCLI:-cscli}" w
  is_debian_family || die "crowdsec: Debian/Ubuntu only for now"
  for w in $CROWDSEC_WHITELIST; do
    [[ "$w" =~ ^[0-9a-fA-F:.]+(/[0-9]{1,3})?$ ]] || die "CROWDSEC_WHITELIST: '$w' is not an address or a network"
  done

  # ---- the repository (same layout as Docker's: a key file and one list file)
  if [[ -z "$R" ]] && ! have crowdsec; then
    local distro="$OS_ID" codename arch
    [[ "$distro" == ubuntu || "$distro" == debian ]] || { [[ "${OS_LIKE:-}" == *ubuntu* ]] && distro=ubuntu || distro=debian; }
    codename="$(. /etc/os-release && echo "${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}")"
    [[ -n "$codename" ]] || die "crowdsec: cannot work out the release codename"
    pkg_install ca-certificates curl gnupg
    run install -m 0755 -d /etc/apt/keyrings
    if [[ ! -s /etc/apt/keyrings/crowdsec.gpg ]]; then
      [[ "$DRY_RUN" == 1 ]] && log "[dry-run] would add CrowdSec's apt key" \
        || curl -fsSL https://packagecloud.io/crowdsec/crowdsec/gpgkey | gpg --dearmor -o /etc/apt/keyrings/crowdsec.gpg
    fi
    arch="$(dpkg --print-architecture)"
    write_file /etc/apt/sources.list.d/crowdsec.list 0644 <<EOF
# managed by serverforge (crowdsec)
deb [arch=$arch signed-by=/etc/apt/keyrings/crowdsec.gpg] https://packagecloud.io/crowdsec/crowdsec/$distro/ $codename main
EOF
    _APT_UPDATED=1
  fi
  [[ "$CROWDSEC_API_PORT" =~ ^[0-9]+$ && "$CROWDSEC_API_PORT" -ge 1024 && "$CROWDSEC_API_PORT" -le 65535 ]] || die "CROWDSEC_API_PORT: a port from 1024 to 65535"
  # the local API port, set BEFORE the packages start it (CrowdSec's .local files override the
  # package's config, which stays as shipped)
  local api="http://127.0.0.1:$CROWDSEC_API_PORT" changed=0
  write_file "$R/etc/crowdsec/config.yaml.local" 0644 <<EOF
# managed by serverforge (crowdsec): the local API on CROWDSEC_API_PORT
api:
  server:
    listen_uri: 127.0.0.1:$CROWDSEC_API_PORT
EOF
  [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
  # Docker's published ports (Jellyfin on the LAN, EXPOSE_*) do not pass INPUT: guard DOCKER-USER too
  local chains="INPUT"
  { have docker || [[ ",${SF_CONFIG_MODULES:-${MODULES:-}}," == *",docker,"* ]]; } && chains="INPUT, DOCKER-USER"
  write_file "$R/etc/crowdsec/bouncers/crowdsec-firewall-bouncer.yaml.local" 0600 <<EOF
# managed by serverforge (crowdsec)
api_url: $api/
iptables_chains: [$chains]
EOF
  [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
  [[ -n "$R" ]] || pkg_install crowdsec crowdsec-firewall-bouncer-iptables
  # the agent's own login to the local API (written by the package, with its password): only the address
  local cred="$R/etc/crowdsec/local_api_credentials.yaml"
  if [[ -f "$cred" ]] && ! grep -qx "url: $api" "$cred"; then
    backup_file "$cred"
    [[ "$DRY_RUN" == 1 ]] || sed -i "s|^url: .*|url: $api|" "$cred"
    changed=1
  fi

  # ---- SSH from the journal; the whitelist. (profiles.yaml, CrowdSec's 4-hour ban, is a package config
  #      file and stays as shipped: an edited one means a question at every upgrade)
  write_file "$R/etc/crowdsec/acquis.d/serverforge-ssh.yaml" 0644 <<'EOF'
# managed by serverforge (crowdsec): SSH logins from the journal
source: journalctl
journalctl_filter:
  - "_SYSTEMD_UNIT=ssh.service"
labels:
  type: syslog
EOF
  [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
  local wl="$R/etc/crowdsec/parsers/s02-enrich/serverforge-whitelist.yaml"
  if [[ -n "$CROWDSEC_WHITELIST" ]]; then
    write_file "$wl" 0644 < <(
      printf '# managed by serverforge (crowdsec): CROWDSEC_WHITELIST, never banned\nname: serverforge/whitelist\ndescription: "addresses from CROWDSEC_WHITELIST"\nwhitelist:\n  reason: "CROWDSEC_WHITELIST"\n'
      local ips=() nets=()
      for w in $CROWDSEC_WHITELIST; do if [[ "$w" == */* ]]; then nets+=("$w"); else ips+=("$w"); fi; done
      if [[ ${#ips[@]} -gt 0 ]]; then printf '  ip:\n'; printf '    - "%s"\n' "${ips[@]}"; fi
      if [[ ${#nets[@]} -gt 0 ]]; then printf '  cidr:\n'; printf '    - "%s"\n' "${nets[@]}"; fi
    )
    [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
  elif [[ -f "$wl" ]]; then
    run rm -f "$wl"; changed=1
  fi

  if [[ "$DRY_RUN" == 1 ]]; then log "[dry-run] would install the Linux/SSH detections and start crowdsec + its firewall bouncer"; return 0; fi
  # the detections: Linux (SSH brute force and more); updated weekly by the package's own timer
  "$cscli" collections install crowdsecurity/linux crowdsecurity/sshd >/dev/null 2>&1 || warn "crowdsec: could not install the Linux/SSH collections (no network?)"
  if [[ -z "$R" ]]; then
    [[ $changed -eq 1 ]] && { svc_restart crowdsec; svc_restart crowdsec-firewall-bouncer; }
    svc_enable_now crowdsec
    svc_enable_now crowdsec-firewall-bouncer
  fi

  # ---- fail2ban: switched off when the config no longer lists it
  if [[ ",${SF_CONFIG_MODULES:-${MODULES:-}}," != *",fail2ban,"* ]]; then
    if [[ -z "$R" ]] && systemctl is-active --quiet fail2ban 2>/dev/null; then
      run systemctl disable --now fail2ban
      log "fail2ban switched off: CrowdSec does its job now (put fail2ban back in MODULES to have both)"
    fi
  else
    warn "fail2ban and crowdsec both run: it works, but each bans on its own (take fail2ban out of MODULES to keep only CrowdSec)"
  fi
  ok "CrowdSec on: SSH brute force and known attackers banned for 4 hours${CROWDSEC_WHITELIST:+ (never: $CROWDSEC_WHITELIST)}"
  return 0
}

# setup.sh --remove crowdsec: stop it (the packages stay: apt remove crowdsec crowdsec-firewall-bouncer-iptables
# if you want them gone), and never leave SSH unguarded: fail2ban comes back when it is installed
remove_crowdsec() {
  run systemctl disable --now crowdsec-firewall-bouncer crowdsec || true
  if have fail2ban-client; then run systemctl enable --now fail2ban && { [[ "$DRY_RUN" == 1 ]] || log "fail2ban is on again"; }; else warn "no fail2ban either: add it to MODULES (SSH brute force is not banned now)"; fi
}
