#!/usr/bin/env bash
# base: hostname, timezone, locale, essential packages.
# shellcheck shell=bash

# _base_hosts_has NAME FILE : the 127.0.1.1 line names NAME (alone or as NAME.domain)
_base_hosts_has() {
  awk -v n="$1" '$1 == "127.0.1.1" { for (i = 2; i <= NF; i++) if ($i == n || index($i, n ".") == 1) f = 1 } END { exit !f }' "$2" 2>/dev/null
}

# _base_hosts_rename OLD NEW FILE : rename OLD (and OLD.domain) to NEW on the 127.0.1.1 line, add it if missing
_base_hosts_rename() {
  local tmp
  tmp="$(mktemp)"
  awk -v old="$1" -v new="$2" '
    $1 == "127.0.1.1" && !done {
      for (i = 2; i <= NF; i++) {
        if ($i == old) $i = new
        else if (index($i, old ".") == 1) $i = new substr($i, length(old) + 1)
      }
      has = 0
      for (i = 2; i <= NF; i++) if ($i == new || index($i, new ".") == 1) has = 1
      if (!has) $0 = $0 " " new
      done = 1
    }
    { print }
    END { if (!done) print "127.0.1.1 " new }' "$3" >"$tmp"
  cat "$tmp" >"$3"   # keeps the file's owner, mode and inode
  rm -f "$tmp"
}

module_base() {
  cfg HOSTNAME_NEW ""
  cfg EXTRA_PACKAGES ""

  local old_name
  old_name="$(hostname)"
  if [[ -n "$HOSTNAME_NEW" && "$old_name" != "$HOSTNAME_NEW" ]]; then
    [[ "$HOSTNAME_NEW" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] \
      || die "HOSTNAME_NEW '$HOSTNAME_NEW' is not a valid host name (letters, digits, '-', max 63, no dots)"
    log "setting hostname to $HOSTNAME_NEW"
    if have hostnamectl; then
      run hostnamectl set-hostname "$HOSTNAME_NEW"
    else
      run hostname "$HOSTNAME_NEW"
      [[ "$DRY_RUN" == "1" ]] || printf '%s\n' "$HOSTNAME_NEW" >/etc/hostname
    fi
    # cloud images reset the hostname at every boot unless cloud-init is told to keep it
    if [[ -d /etc/cloud/cloud.cfg.d ]]; then
      write_file /etc/cloud/cloud.cfg.d/99-serverforge-hostname.cfg 0644 <<<"preserve_hostname: true"
    fi
  fi
  # the 127.0.1.1 line must name this host (sudo and `hostname -f` resolve it). The old name is
  # renamed in place, so a "127.0.1.1 host.example.com host" line keeps its domain.
  if [[ -n "$HOSTNAME_NEW" ]] && ! _base_hosts_has "$HOSTNAME_NEW" "${HOSTS_FILE:-/etc/hosts}"; then
    backup_file "${HOSTS_FILE:-/etc/hosts}"
    [[ "$DRY_RUN" == "1" ]] || _base_hosts_rename "$old_name" "$HOSTNAME_NEW" "${HOSTS_FILE:-/etc/hosts}"
  fi

  if have timedatectl; then
    if [[ ! -e "/usr/share/zoneinfo/$TIMEZONE" ]]; then
      warn "unknown TIMEZONE '$TIMEZONE' (see: timedatectl list-timezones); leaving the timezone as it is"
    elif [[ "$(timedatectl show -p Timezone --value 2>/dev/null)" != "$TIMEZONE" ]]; then
      log "setting timezone to $TIMEZONE"
      run timedatectl set-timezone "$TIMEZONE"
    fi
    run timedatectl set-ntp true || warn "could not enable NTP via timedatectl"
  fi

  local pkgs=(curl wget git vim htop tmux rsync unzip jq ca-certificates gnupg)
  case "$PKG" in
    apt)     pkgs+=(iproute2 dnsutils lsof ncdu smartmontools locales sudo) ;;
    dnf|yum) pkgs=(curl wget git vim-enhanced htop tmux rsync unzip jq ca-certificates gnupg2 iproute bind-utils lsof ncdu smartmontools sudo) ;;
    pacman)  pkgs=(curl wget git vim htop tmux rsync unzip jq ca-certificates gnupg iproute2 bind lsof ncdu smartmontools sudo) ;;
    zypper)  pkgs=(curl wget git vim htop tmux rsync unzip jq ca-certificates gpg2 iproute2 bind-utils lsof ncdu smartmontools sudo) ;;
  esac
  # shellcheck disable=SC2206
  [[ -n "$EXTRA_PACKAGES" ]] && pkgs+=($EXTRA_PACKAGES)

  # one by one, so a package missing on this release (or a typo in EXTRA_PACKAGES) only warns
  if is_debian_family; then
    pkg_refresh
    local p
    for p in "${pkgs[@]}"; do
      pkg_install "$p" || warn "package unavailable: $p"
    done
  else
    pkg_install "${pkgs[@]}" || warn "some packages failed to install"
  fi

  # locale (Debian reads /etc/locale.gen; Ubuntu takes the name as an argument)
  if is_debian_family && have locale-gen; then
    local want="${LOCALE%%.*}.utf8"
    if ! locale -a 2>/dev/null | grep -qix "$want"; then
      log "generating locale $LOCALE"
      if [[ -f /etc/locale.gen ]] && [[ "$DRY_RUN" != "1" ]]; then
        if grep -qE "^#[[:space:]]*${LOCALE} UTF-8" /etc/locale.gen; then
          sed -i "s/^#[[:space:]]*\(${LOCALE} UTF-8\)/\1/" /etc/locale.gen
        elif ! grep -qE "^${LOCALE} UTF-8" /etc/locale.gen; then
          printf '%s UTF-8\n' "$LOCALE" >>/etc/locale.gen
        fi
      fi
      if [[ "$OS_ID" == "ubuntu" ]]; then run locale-gen "$LOCALE" || warn "locale-gen failed"
      else run locale-gen || warn "locale-gen failed"; fi
    fi
    if ! grep -qs "^LANG=\"\{0,1\}${LOCALE}\"\{0,1\}$" /etc/default/locale; then
      run update-locale LANG="$LOCALE" || warn "update-locale failed"
    fi
  fi

  # persistent journal
  if have systemctl && [[ ! -d /var/log/journal ]]; then
    run mkdir -p /var/log/journal
    run systemctl restart systemd-journald || true
  fi

  # small, sane shell defaults for all users (your own ~/.bashrc still wins)
  write_file /etc/profile.d/serverforge.sh 0644 <<'EOF'
# serverforge shell defaults
export HISTSIZE=50000
export HISTFILESIZE=100000
export HISTCONTROL=ignoredups:erasedups
export EDITOR="${EDITOR:-vim}"
alias ll='ls -alhF --color=auto'
alias dc='docker compose'
EOF
}
