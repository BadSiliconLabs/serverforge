#!/usr/bin/env bash
# notify: tells you when the server needs you: alerts via ntfy, Telegram or e-mail, a mail relay for system mail, health checks every 15 minutes.
# shellcheck shell=bash
#
#   - sf-notify: sends a message to every channel you configured (ntfy, Telegram, e-mail);
#   - e-mail: with NOTIFY_SMTP_HOST, msmtp becomes the system's sendmail, so mail from cron,
#     unattended-upgrades and smartd reaches NOTIFY_EMAIL too (root's mail is forwarded there);
#   - sf-health (timer, every 15 minutes): failed services, full disks, degraded RAID, SMART,
#     failed or overdue backups, VPN tunnels down, a reboot waiting. One alert when something breaks,
#     one when it is fixed; a daily digest (fail2ban bans, what is still open);
#   - a test message whenever the channels change, so you know they work.
#
# NOTIFY_ROOT (default empty) prefixes every path this module writes, for tests.

_notify_rm() { [[ -f "$1" ]] && grep -q "managed by serverforge" "$1" && run rm -f "$1"; return 0; }

module_notify() {
  cfg NOTIFY_NTFY_URL ""          # e.g. https://ntfy.sh/<a long random topic>  (or your own ntfy server)
  cfg NOTIFY_NTFY_TOKEN ""        # access token, if the topic is protected
  cfg NOTIFY_TELEGRAM_TOKEN ""    # bot token from @BotFather
  cfg NOTIFY_TELEGRAM_CHAT ""     # your chat id (send the bot a message, then ask @userinfobot)
  cfg NOTIFY_EMAIL ""             # where e-mail alerts and system mail go
  cfg NOTIFY_SMTP_HOST ""         # e.g. smtp.example.com (your mail provider's SMTP server)
  cfg NOTIFY_SMTP_PORT "587"      # 587 = STARTTLS, 465 = TLS
  cfg NOTIFY_SMTP_USER ""
  cfg NOTIFY_SMTP_PASS ""
  cfg NOTIFY_SMTP_FROM ""         # default: NOTIFY_SMTP_USER, else root@<hostname>
  cfg NOTIFY_DISK_PCT "90"        # alert when a disk is this full (%)
  cfg NOTIFY_BACKUP_MAX_AGE_H "48"
  cfg NOTIFY_IGNORE_UNITS ""      # services whose failure you do not want to hear about
  cfg NOTIFY_DRIFT "yes"          # tell me when a file serverforge manages was edited by hand
  [[ "$NOTIFY_DRIFT" =~ ^(yes|no)$ ]] || die "NOTIFY_DRIFT must be yes or no"
  local R="${NOTIFY_ROOT:-}" etc="${NOTIFY_ROOT:-}/etc/serverforge/notify" sd="${NOTIFY_ROOT:-}/etc/systemd/system"

  # ---- check the settings
  [[ -z "$NOTIFY_NTFY_URL" || "$NOTIFY_NTFY_URL" =~ ^https?://[^[:space:]\"]+/[^[:space:]\"/]+$ ]] || die "NOTIFY_NTFY_URL must look like https://ntfy.sh/<topic> (got '$NOTIFY_NTFY_URL')"
  [[ -z "$NOTIFY_TELEGRAM_CHAT" || "$NOTIFY_TELEGRAM_CHAT" =~ ^-?[0-9]+$|^@[A-Za-z0-9_]+$ ]] || die "NOTIFY_TELEGRAM_CHAT must be a chat id (a number) or @channelname"
  [[ -z "$NOTIFY_TELEGRAM_TOKEN" || "$NOTIFY_TELEGRAM_TOKEN" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]] || die "NOTIFY_TELEGRAM_TOKEN does not look like a bot token (123456:ABC...)"
  [[ -z "$NOTIFY_EMAIL" || "$NOTIFY_EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || die "NOTIFY_EMAIL is not an e-mail address: '$NOTIFY_EMAIL'"
  [[ -z "$NOTIFY_SMTP_HOST" ]] || valid_hostname "$NOTIFY_SMTP_HOST" || die "NOTIFY_SMTP_HOST is not a host name: '$NOTIFY_SMTP_HOST'"
  [[ "$NOTIFY_SMTP_PORT" =~ ^[0-9]+$ ]] || die "NOTIFY_SMTP_PORT must be a number"
  [[ "$NOTIFY_DISK_PCT" =~ ^[0-9]+$ ]] && (( NOTIFY_DISK_PCT >= 50 && NOTIFY_DISK_PCT <= 99 )) || die "NOTIFY_DISK_PCT must be between 50 and 99"
  [[ "$NOTIFY_BACKUP_MAX_AGE_H" =~ ^[0-9]+$ ]] || die "NOTIFY_BACKUP_MAX_AGE_H must be a number of hours"
  if [[ -n "$NOTIFY_TELEGRAM_TOKEN" && -z "$NOTIFY_TELEGRAM_CHAT" ]] || [[ -z "$NOTIFY_TELEGRAM_TOKEN" && -n "$NOTIFY_TELEGRAM_CHAT" ]]; then
    die "Telegram needs both NOTIFY_TELEGRAM_TOKEN and NOTIFY_TELEGRAM_CHAT"
  fi

  pkg_install curl jq
  write_file "$R/usr/local/sbin/sf-notify" 0755 <"$FORGE_DIR/notify/sf-notify"
  write_file "$R/usr/local/sbin/sf-health" 0755 <"$FORGE_DIR/notify/sf-health"

  # ---- e-mail: msmtp as the system's sendmail
  local from="${NOTIFY_SMTP_FROM:-${NOTIFY_SMTP_USER:-root@$(hostname -f 2>/dev/null || hostname)}}"
  [[ "$from" == *@* ]] || from="$from@$(hostname -f 2>/dev/null || hostname)"
  if [[ -n "$NOTIFY_SMTP_HOST" ]]; then
    [[ -n "$NOTIFY_EMAIL" ]] || die "NOTIFY_SMTP_HOST is set but NOTIFY_EMAIL is empty: where should the mail go?"
    if is_debian_family; then pkg_install msmtp msmtp-mta; else { ensure_epel msmtp || true; pkg_install msmtp; } || warn "msmtp not available (EPEL)"; fi
    local tls_starttls=on auth=on
    [[ "$NOTIFY_SMTP_PORT" == 465 ]] && tls_starttls=off
    [[ -n "$NOTIFY_SMTP_USER" ]] || auth=off
    write_file "$etc/aliases" 0644 <<EOF
# managed by serverforge (notify): mail for local users goes to NOTIFY_EMAIL
root: $NOTIFY_EMAIL
default: $NOTIFY_EMAIL
EOF
    write_file "$R/etc/msmtprc" 0600 <<EOF
# managed by serverforge (notify): rewritten on every run, set NOTIFY_SMTP_* in your config instead
defaults
auth $auth
tls on
tls_starttls $tls_starttls
tls_trust_file /etc/ssl/certs/ca-certificates.crt
syslog LOG_MAIL
aliases /etc/serverforge/notify/aliases

account default
host $NOTIFY_SMTP_HOST
port $NOTIFY_SMTP_PORT
from $from
$( [[ "$auth" == on ]] && printf 'user %s\npassword %s\n' "$NOTIFY_SMTP_USER" "$NOTIFY_SMTP_PASS")
EOF
    if is_debian_family; then
      # unattended-upgrades mails root (forwarded to NOTIFY_EMAIL) when an upgrade goes wrong
      write_file "$R/etc/apt/apt.conf.d/53serverforge-mail" 0644 <<'EOF'
// managed by serverforge (notify)
Unattended-Upgrade::Mail "root";
Unattended-Upgrade::MailReport "only-on-error";
EOF
    fi
  else
    _notify_rm "$R/etc/msmtprc"
    _notify_rm "$etc/aliases"
    _notify_rm "$R/etc/apt/apt.conf.d/53serverforge-mail"
    if [[ -n "$NOTIFY_EMAIL" ]] && ! have sendmail; then
      warn "NOTIFY_EMAIL is set but there is no way to send mail: set NOTIFY_SMTP_HOST (and user/password) to your provider's SMTP server"
    fi
  fi

  # ---- the channels, root-only
  run install -d -m 0700 "$etc"
  write_file "$etc/notify.env" 0600 <<EOF
# managed by serverforge (notify): rewritten on every run, set NOTIFY_* in your config instead
NTFY_URL=$(printf '%q' "$NOTIFY_NTFY_URL")
NTFY_TOKEN=$(printf '%q' "$NOTIFY_NTFY_TOKEN")
TELEGRAM_TOKEN=$(printf '%q' "$NOTIFY_TELEGRAM_TOKEN")
TELEGRAM_CHAT=$(printf '%q' "$NOTIFY_TELEGRAM_CHAT")
EMAIL_TO=$(printf '%q' "$NOTIFY_EMAIL")
EMAIL_FROM=$(printf '%q' "$from")
HOST_LABEL=$(printf '%q' "$(hostname 2>/dev/null || echo server)")
DISK_PCT=$NOTIFY_DISK_PCT
BACKUP_MAX_AGE_H=$NOTIFY_BACKUP_MAX_AGE_H
HEALTH_IGNORE_UNITS=$(printf '%q' "$NOTIFY_IGNORE_UNITS")
HEALTH_DRIFT=$NOTIFY_DRIFT
EOF
  local channels_changed=$FILE_CHANGED

  # ---- health checks every 15 minutes, a digest every morning
  local units_changed=0
  write_file "$sd/sf-health.service" 0644 <<'EOF'
# managed by serverforge (notify)
[Unit]
Description=serverforge health checks (alerts through sf-notify)
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/sf-health
EOF
  [[ "$FILE_CHANGED" -eq 1 ]] && units_changed=1
  write_file "$sd/sf-health.timer" 0644 <<'EOF'
# managed by serverforge (notify)
[Unit]
Description=serverforge health checks, every 15 minutes

[Timer]
OnBootSec=5min
OnUnitActiveSec=15min

[Install]
WantedBy=timers.target
EOF
  [[ "$FILE_CHANGED" -eq 1 ]] && units_changed=1
  write_file "$sd/sf-health-digest.service" 0644 <<'EOF'
# managed by serverforge (notify)
[Unit]
Description=serverforge daily digest
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/sf-health --digest
EOF
  [[ "$FILE_CHANGED" -eq 1 ]] && units_changed=1
  write_file "$sd/sf-health-digest.timer" 0644 <<'EOF'
# managed by serverforge (notify)
[Unit]
Description=serverforge daily digest, every morning

[Timer]
OnCalendar=*-*-* 08:30
Persistent=true

[Install]
WantedBy=timers.target
EOF
  [[ "$FILE_CHANGED" -eq 1 ]] && units_changed=1
  if have systemctl; then
    [[ $units_changed -eq 1 ]] && run systemctl daemon-reload
    run systemctl enable --now --quiet sf-health.timer sf-health-digest.timer
  fi

  # ---- prove the channels work, whenever they change
  local n=0
  [[ -n "$NOTIFY_NTFY_URL" ]] && n=$((n + 1))
  [[ -n "$NOTIFY_TELEGRAM_TOKEN" ]] && n=$((n + 1))
  [[ -n "$NOTIFY_EMAIL" ]] && n=$((n + 1))
  if [[ $n -eq 0 ]]; then
    log "no channel configured: health problems go to the system log only (set NOTIFY_NTFY_URL, Telegram or e-mail)"
  elif [[ $channels_changed -eq 1 && "$DRY_RUN" != 1 ]]; then
    if SF_NOTIFY_ENV="$etc/notify.env" "$R/usr/local/sbin/sf-notify" -t "notifications are on" -T tada \
         "serverforge will tell you here when $(hostname 2>/dev/null || echo this server) needs you: failed services, full disks, RAID, SMART, backups, VPN tunnels."; then
      ok "test message sent to $n channel(s)"
    else
      warn "the test message did not go through: check the NOTIFY_* settings (sudo sf-notify -t test hello shows the errors)"
      return 1
    fi
  elif [[ "$DRY_RUN" == 1 ]]; then
    log "[dry-run] would send a test message to $n channel(s) if they changed"
  fi
  return 0
}
