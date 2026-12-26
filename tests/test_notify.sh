#!/usr/bin/env bash
# notify: sf-notify (channels, secrets never on a command line, exit codes), sf-health (each check,
# one alert per problem, resolved messages, the digest), and modules/notify.sh in a scratch root.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
mkdir -p "$T/bin"
stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" >"$T/bin/$1"; chmod +x "$T/bin/$1"; }
# curl: records its arguments and the configuration it reads (-K - or -K file), succeeds unless CURL_FAIL
stub curl "echo \"ARGV: \$*\" >>'$T/curl.log'
cfg=''; prev=''
for a in \"\$@\"; do [[ \"\$prev\" == -K ]] && cfg=\"\$a\"; prev=\"\$a\"; done
if [[ \"\$cfg\" == - ]]; then cat >>'$T/curl.log'; elif [[ -n \"\$cfg\" ]]; then cat \"\$cfg\" >>'$T/curl.log'; cat >>'$T/curl.body'; fi
echo '--' >>'$T/curl.log'
[[ -z \"\${CURL_FAIL:-}\" ]]"
stub sendmail "cat >>'$T/mail.log'; echo '--' >>'$T/mail.log'; [[ -z \"\${MAIL_FAIL:-}\" ]]"
stub logger "echo \"logger \$*\" >>'$T/logger.log'"
export PATH="$T/bin:$PATH"

echo "== sf-notify"
cat >"$T/notify.env" <<'EOF'
NTFY_URL=https://ntfy.example/sf-topic-123
NTFY_TOKEN=tk_SECRETNTFY
TELEGRAM_TOKEN=123456:SECRETBOT
TELEGRAM_CHAT=4242
EMAIL_TO=me@example.com
EMAIL_FROM=server@example.com
HOST_LABEL=forge01
EOF
SF_NOTIFY_ENV="$T/notify.env" "$HERE/notify/sf-notify" -t 'Disk "full"' -p urgent -T warning "disk /srv is 97% full" && ok "sent" || bad "sf-notify failed"
grep -q 'url = "https://ntfy.example/sf-topic-123"' "$T/curl.log" && grep -q 'header = "Priority: 5"' "$T/curl.log" && grep -q "header = \"Title: Disk 'full'\"" "$T/curl.log" \
  && grep -q 'header = "Tags: warning"' "$T/curl.log" && ok "ntfy: topic, title, urgent priority, tags" || bad "ntfy request: $(cat "$T/curl.log")"
grep -q 'url = "https://api.telegram.org/bot123456:SECRETBOT/sendMessage"' "$T/curl.log" && jq -e '.chat_id == "4242" and (.text | test("disk /srv is 97% full"))' "$T/curl.body" >/dev/null \
  && ok "Telegram: bot URL and message" || bad "Telegram request"
! grep -qE '^ARGV:.*SECRET' "$T/curl.log" && ok "no token on a command line (curl reads them from stdin / a 0600 file)" || bad "a token reached curl's arguments"
grep -q '^Subject: \[forge01\] Disk "full"' "$T/mail.log" && grep -q '^To: me@example.com' "$T/mail.log" && grep -q '^X-Priority: 1' "$T/mail.log" && ok "e-mail: subject, recipient, priority" || bad "mail: $(cat "$T/mail.log")"
echo "piped text" | SF_NOTIFY_ENV="$T/notify.env" "$HERE/notify/sf-notify" -t piped && grep -q "piped text" "$T/mail.log" && ok "message from stdin" || bad "stdin message"
set +e
CURL_FAIL=1 SF_NOTIFY_ENV="$T/notify.env" "$HERE/notify/sf-notify" "one channel left" 2>/dev/null; rc1=$?
CURL_FAIL=1 MAIL_FAIL=1 SF_NOTIFY_ENV="$T/notify.env" "$HERE/notify/sf-notify" "nothing works" 2>/dev/null; rc2=$?
SF_NOTIFY_ENV="$T/none.env" "$HERE/notify/sf-notify" "nobody listening"; rc3=$?
"$HERE/notify/sf-notify" -p loud x 2>/dev/null; rc4=$?
set -e
[[ $rc1 -eq 0 && $rc2 -eq 1 ]] && ok "succeeds if one channel works, fails if none does" || bad "exit codes $rc1/$rc2"
[[ $rc3 -eq 0 ]] && grep -q "nobody listening" "$T/logger.log" && ok "no channel: goes to the system log" || bad "no-channel case"
[[ $rc4 -eq 2 ]] && ok "bad priority refused" || bad "bad priority accepted"

echo "== sf-health"
H="$T/health"; mkdir -p "$H/proc" "$H/var/run"
stub sfn "{ echo \"TITLE=\$2 PRIO=\$4\"; cat; echo '--'; } >>'$T/alerts.log'"
cat >"$H/proc/mdstat" <<'EOF'
Personalities : [raid1]
md0 : active raid1 sdc1[1]
      976630464 blocks super 1.2 [2/1] [_U]

md1 : active raid1 sdd1[1] sde1[0]
      976630464 blocks super 1.2 [2/2] [UU]

unused devices: <none>
EOF
echo 95 >"$T/diskpct"
stub df "printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/sda1 100 50 50 50%% /\n/dev/sdb1 100 95 5 %s%% /srv\n' \"\$(cat '$T/diskpct')\""
stub systemctl "case \"\$*\" in
  *'--state=failed'*) [[ -f '$T/nginx-failed' ]] && echo 'nginx.service loaded failed failed A web server' ;;
  'is-enabled --quiet serverforge-backup.timer') exit 0 ;;
  *'-p Result'*) echo exit-code ;;
  *'-p ExecMainExitTimestamp'*) echo 'Wed 2026-12-23 03:00:00 CET' ;;
esac; exit 0"
touch "$T/nginx-failed"
stub smartctl "case \"\$1\" in --scan) echo '/dev/sda -d sat # ATA'; echo '/dev/nvme0 -d nvme # NVMe' ;;
  -H) [[ \"\$2\" == /dev/sda ]] && echo 'SMART overall-health self-assessment test result: FAILED!' || echo 'SMART overall-health self-assessment test result: PASSED' ;; esac"
stub docker "echo 'media-tunnel-proton-1 Up 3 minutes (unhealthy)'"
stub timeout 'shift; "$@"'
stub fail2ban-client "printf 'Status for the jail: sshd\n   |- Total banned:\t7\n'"
# a managed file edited by hand: one drift problem (it is in the 6)
mkdir -p "$H/var/lib/serverforge" "$H/etc/ssh"; echo "Port 22" >"$H/etc/ssh/sf.conf"; echo "ok" >"$H/etc/kept.conf"
printf '/etc/ssh/sf.conf\t%s\tssh\tr1\n/etc/kept.conf\t%s\tbase\tr1\n' "$(sha256sum <<<"Port 2222" | cut -d' ' -f1)" "$(sha256sum <"$H/etc/kept.conf" | cut -d' ' -f1)" >"$H/var/lib/serverforge/managed.tsv"
health() { SF_HEALTH_ROOT="$H" SF_HEALTH_STATE="$T/state" SF_NOTIFY_ENV="$T/none.env" SF_NOTIFY_BIN="$T/bin/sfn" "$HERE/notify/sf-health" "$@"; }
health
a="$(cat "$T/alerts.log" 2>/dev/null)"
grep -q "TITLE=7 problem(s) PRIO=urgent" <<<"$a" && ok "one alert listing all 7 problems, urgent" || bad "first alert: $a"
for want in "service nginx.service failed" "disk /srv is 95% full" "RAID array /dev/md0 is degraded \[_U\]" "disk /dev/sda reports a SMART failure" "the last backup failed (exit-code)" "VPN tunnel proton is not healthy" "1 managed file(s) changed by hand or removed (e.g. /etc/ssh/sf.conf)"; do
  grep -q "$want" <<<"$a" && ok "found: ${want//\\/}" || bad "missing: $want"
done
grep -q "md1" <<<"$a" && bad "healthy array reported" || ok "healthy array and disk not reported"
: >"$T/alerts.log"; health
[[ ! -s "$T/alerts.log" ]] && ok "second run: nothing repeated" || bad "repeated alerts: $(cat "$T/alerts.log")"
echo 97 >"$T/diskpct"; health
grep -q "TITLE=1 problem(s)" "$T/alerts.log" && grep -q "97% full" "$T/alerts.log" && ok "a disk filling further alerts again" || bad "no alert for 97%"
: >"$T/alerts.log"; rm -f "$T/nginx-failed"; sed -i 's/\[_U\]/[UU]/' "$H/proc/mdstat"; health
grep -q "TITLE=2 problem(s) resolved PRIO=low" "$T/alerts.log" && grep -q "resolved: service nginx.service failed" "$T/alerts.log" && grep -q "resolved: RAID array /dev/md0" "$T/alerts.log" \
  && ok "fixed problems reported once as resolved" || bad "resolved: $(cat "$T/alerts.log")"
set +e; out="$(health --status)"; rc=$?; set -e
[[ $rc -eq 1 ]] && grep -q "97% full" <<<"$out" && ok "--status lists what is open, exits 1" || bad "--status ($rc): $out"
: >"$T/alerts.log"; health --digest
grep -q "TITLE=daily digest" "$T/alerts.log" && grep -q "fail2ban: 7 address" "$T/alerts.log" && ok "daily digest with the fail2ban bans" || bad "digest: $(cat "$T/alerts.log")"
: >"$T/alerts.log"; health --digest
! grep -q "daily digest" "$T/alerts.log" && ok "digest only once a day" || bad "second digest"

echo "== the module, in a scratch root"
R="$T/root"; mkdir -p "$R/etc/systemd/system"
stub dpkg 'exit 0'
stub systemctl "echo \"systemctl \$*\" >>'$T/calls.log'"
: >"$T/curl.log"
run_notify() (
  set -Eeuo pipefail
  export DRY_RUN=0 ASSUME_YES=1 FORGE_DIR="$HERE" NOTIFY_ROOT="$R" BACKUP_DIR="$T/backups" CURRENT_MODULE=notify
  export NOTIFY_NTFY_URL="https://ntfy.example/sf-topic-123" NOTIFY_NTFY_TOKEN="tk_SECRETNTFY"
  export NOTIFY_EMAIL="me@example.com" NOTIFY_SMTP_HOST="smtp.example.com" NOTIFY_SMTP_USER="me@example.com" NOTIFY_SMTP_PASS='p@ss "word"'
  for kv in "$@"; do export "${kv?}"; done
  # shellcheck disable=SC1091
  . "$HERE/lib/common.sh"; detect_os; PKG=apt
  # shellcheck disable=SC1091
  . "$HERE/modules/notify.sh"
  module_notify
)
set +e; run_notify >"$T/m1.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "module run failed"; tail "$T/m1.log"; }
[[ -x "$R/usr/local/sbin/sf-notify" && -x "$R/usr/local/sbin/sf-health" ]] && ok "sf-notify and sf-health installed" || bad "scripts missing"
[[ "$(stat -c %a "$R/etc/serverforge/notify/notify.env")" == 600 && "$(stat -c %a "$R/etc/serverforge/notify")" == 700 ]] && ok "channels file root-only" || bad "notify.env permissions"
[[ "$(stat -c %a "$R/etc/msmtprc")" == 600 ]] && grep -qx 'host smtp.example.com' "$R/etc/msmtprc" && grep -qx 'tls_starttls on' "$R/etc/msmtprc" \
  && grep -qx 'password p@ss "word"' "$R/etc/msmtprc" && grep -qx 'aliases /etc/serverforge/notify/aliases' "$R/etc/msmtprc" && ok "msmtp: server, STARTTLS, password, root-only" || bad "msmtprc"
grep -qx 'root: me@example.com' "$R/etc/serverforge/notify/aliases" && ok "root's mail forwarded to you" || bad "aliases"
grep -q 'Unattended-Upgrade::Mail "root";' "$R/etc/apt/apt.conf.d/53serverforge-mail" && ok "unattended-upgrades mails on errors" || bad "apt mail setting"
grep -q 'OnUnitActiveSec=15min' "$R/etc/systemd/system/sf-health.timer" && grep -q 'OnCalendar=\*-\*-\* 08:30' "$R/etc/systemd/system/sf-health-digest.timer" \
  && grep -q "enable --now --quiet sf-health.timer sf-health-digest.timer" "$T/calls.log" && ok "health timer (15 min) and digest timer enabled" || bad "timers"
grep -q 'header = "Title: notifications are on"' "$T/curl.log" && grep -q "test message sent" "$T/m1.log" && ok "test message sent through the new channels" || bad "no test message"
: >"$T/curl.log"; set +e; run_notify >"$T/m2.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || bad "second run failed"
[[ ! -s "$T/curl.log" ]] && ok "second run: no second test message" || bad "test message repeated"
set +e; run_notify NOTIFY_SMTP_PORT=465 >/dev/null 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] && grep -qx 'tls_starttls off' "$R/etc/msmtprc" && ok "port 465: TLS from the start" || bad "port 465"
set +e; CURL_FAIL=1 MAIL_FAIL=1 run_notify NOTIFY_NTFY_URL="https://ntfy.example/other-topic" >"$T/m3.log" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -q "test message did not go through" "$T/m3.log" && ok "channels that do not work fail the module" || bad "broken channel accepted (rc=$rc)"
run_notify NOTIFY_SMTP_HOST="" >/dev/null 2>&1
[[ ! -e "$R/etc/msmtprc" && ! -e "$R/etc/apt/apt.conf.d/53serverforge-mail" ]] && ok "SMTP removed again when unset" || bad "msmtp leftovers"
for bad_setting in "NOTIFY_NTFY_URL=ntfy.sh" "NOTIFY_TELEGRAM_CHAT=4242" "NOTIFY_EMAIL=nope" "NOTIFY_DISK_PCT=100"; do
  set +e; run_notify "$bad_setting" >"$T/bad.log" 2>&1; rc=$?; set -e
  [[ $rc -ne 0 ]] && ok "refused: $bad_setting" || bad "accepted: $bad_setting"
done

[[ $fail -eq 0 ]] && echo "NOTIFY TESTS PASSED" || { echo "NOTIFY TESTS FAILED"; exit 1; }
