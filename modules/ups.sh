#!/usr/bin/env bash
# ups: a UPS on USB (NUT): a clean shutdown before the battery runs out, and a message when the power goes and comes back.
# shellcheck shell=bash
#
#   - NUT in standalone mode: the driver talks to the UPS (usbhid-ups fits most USB models), upsd
#     listens on localhost only, upsmon watches it with a generated password;
#   - when the UPS reports "on battery" you get a message (sf-notify, when the notify module runs);
#     when it reports "battery low", the server shuts down cleanly (UPS_SHUTDOWN_CMD) and you are told;
#     back on mains, a lost connection to the UPS, a battery to replace: all reported too;
#   - NUT 2.8 says "primary" where 2.7 said "master": the right word is picked from the installed version.
# UPS_ETC / UPS_SBIN (tests) move /etc/nut and the notify helper.

module_ups() {
  cfg UPS_DRIVER "usbhid-ups"        # see: https://networkupstools.org/stable-hcl.html
  cfg UPS_PORT "auto"
  cfg UPS_NAME "ups"
  cfg UPS_DESC "UPS"
  cfg UPS_SHUTDOWN_CMD "/sbin/shutdown -h +0 'UPS battery low: serverforge shuts the server down'"
  local etc="${UPS_ETC:-/etc/nut}" sbin="${UPS_SBIN:-/usr/local/sbin}"
  [[ "$UPS_NAME" =~ ^[a-z][a-z0-9_-]{0,30}$ ]] || die "UPS_NAME must be a simple name (letters, digits, - and _)"
  [[ "$UPS_DRIVER" =~ ^[a-z0-9_-]+$ ]] || die "UPS_DRIVER '$UPS_DRIVER' is not a NUT driver name"

  if is_debian_family; then pkg_install nut-client nut-server || die "NUT is not available"; else pkg_install nut || die "NUT is not available"; fi

  # "primary" (NUT 2.8+) or "master" (2.7)
  local ver role=primary
  ver="$(upsd -V 2>/dev/null | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n1)" || ver=""
  if [[ -n "$ver" ]] && [[ "${ver%%.*}" -lt 2 || ( "${ver%%.*}" -eq 2 && "$(cut -d. -f2 <<<"$ver")" -lt 8 ) ]]; then role=master; fi

  # the monitor's password: made once, kept in upsd.users / upsmon.conf (root:nut 0640)
  local pw=""
  [[ -r "$etc/upsd.users" ]] && pw="$(sed -n 's/^[[:space:]]*password[[:space:]]*=[[:space:]]*//p' "$etc/upsd.users" | head -n1)"
  [[ -n "$pw" ]] || pw="$(gen_secret 12)"

  local grp=nut; getent group nut >/dev/null 2>&1 || grp=root
  _nut_file() { write_file "$etc/$1" 0640; [[ "$DRY_RUN" == 1 || ! -e "$etc/$1" ]] || chown "root:$grp" "$etc/$1" 2>/dev/null || true; }
  local changed=0
  _nut_file nut.conf <<'EOF'
# managed by serverforge (ups)
MODE=standalone
EOF
  [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
  _nut_file ups.conf <<EOF
# managed by serverforge (ups)
[$UPS_NAME]
  driver = $UPS_DRIVER
  port = $UPS_PORT
  desc = "$UPS_DESC"
EOF
  [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
  _nut_file upsd.conf <<'EOF'
# managed by serverforge (ups): only this machine talks to upsd
LISTEN 127.0.0.1 3493
EOF
  [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
  _nut_file upsd.users <<EOF
# managed by serverforge (ups)
[upsmon]
  password = $pw
  upsmon $role
EOF
  [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
  _nut_file upsmon.conf <<EOF
# managed by serverforge (ups)
MONITOR $UPS_NAME@localhost 1 upsmon $pw $role
MINSUPPLIES 1
SHUTDOWNCMD "$UPS_SHUTDOWN_CMD"
NOTIFYCMD $sbin/sf-ups-notify
POLLFREQ 5
POLLFREQALERT 5
DEADTIME 25
FINALDELAY 5
NOTIFYFLAG ONLINE SYSLOG+EXEC
NOTIFYFLAG ONBATT SYSLOG+EXEC
NOTIFYFLAG LOWBATT SYSLOG+EXEC
NOTIFYFLAG FSD SYSLOG+EXEC
NOTIFYFLAG COMMOK SYSLOG+EXEC
NOTIFYFLAG COMMBAD SYSLOG+EXEC
NOTIFYFLAG SHUTDOWN SYSLOG+EXEC
NOTIFYFLAG REPLBATT SYSLOG+EXEC
NOTIFYFLAG NOCOMM SYSLOG+EXEC
EOF
  [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
  # upsmon runs NOTIFYCMD as the unprivileged nut user, which must not read the alert channels'
  # secrets: it only drops the event in a spool; a root path unit sends it (sf-ups-events)
  local spool="${UPS_SPOOL:-/run/serverforge-ups}"
  write_file "$sbin/sf-ups-notify" 0755 <<EOF
#!/bin/sh
# managed by serverforge (ups): upsmon (as user nut) calls this; the event is sent by sf-ups-events (root)
logger -t sf-ups -- "\$NOTIFYTYPE: \$*"
f="\$(mktemp "$spool/.ev.XXXXXX")" || exit 0
printf '%s\n%s\n' "\$NOTIFYTYPE" "\$*" >"\$f" && mv "\$f" "$spool/\$(date +%s)-\${f##*.ev.}.ev"
exit 0
EOF
  write_file "$sbin/sf-ups-events" 0755 <<EOF
#!/bin/sh
# managed by serverforge (ups): send the UPS events upsmon dropped in $spool (runs as root)
for f in $spool/*.ev; do
  [ -f "\$f" ] || continue
  type="\$(sed -n 1p "\$f")"; msg="\$(sed -n '2,\$p' "\$f")"
  case "\$type" in ONBATT|LOWBATT|FSD|SHUTDOWN|COMMBAD|NOCOMM) prio=urgent ;; REPLBATT) prio=high ;; *) prio=default ;; esac
  [ -x /usr/local/sbin/sf-notify ] && printf '%s\n' "\$msg" | /usr/local/sbin/sf-notify -t "UPS: \$type" -p "\$prio" -T electric_plug
  rm -f "\$f"
done
EOF
  write_file "${UPS_TMPFILES:-/etc/tmpfiles.d}/serverforge-ups.conf" 0644 <<EOF
# managed by serverforge (ups): where upsmon drops events (writable by the nut group only)
d $spool 0770 root $grp -
EOF
  local sd="${UPS_UNITS:-/etc/systemd/system}"
  write_file "$sd/sf-ups-events.service" 0644 <<EOF
# managed by serverforge (ups)
[Unit]
Description=serverforge: send UPS events

[Service]
Type=oneshot
ExecStart=$sbin/sf-ups-events
EOF
  write_file "$sd/sf-ups-events.path" 0644 <<EOF
# managed by serverforge (ups)
[Unit]
Description=serverforge: watch for UPS events

[Path]
DirectoryNotEmpty=$spool
Unit=sf-ups-events.service

[Install]
WantedBy=paths.target
EOF
  if [[ -z "${UPS_ETC:-}" ]] && have systemctl && [[ "$DRY_RUN" != 1 ]]; then
    systemd-tmpfiles --create "${UPS_TMPFILES:-/etc/tmpfiles.d}/serverforge-ups.conf" 2>/dev/null || install -d -m 0770 -g "$grp" "$spool"
    systemctl daemon-reload
    systemctl enable --now --quiet sf-ups-events.path
    local unit
    for unit in nut-driver-enumerator.service nut-driver.target nut-driver@"$UPS_NAME".service nut-driver.service nut-server.service nut-monitor.service; do
      systemctl list-unit-files "$unit" >/dev/null 2>&1 || continue
      [[ $changed -eq 1 ]] && systemctl restart "$unit" 2>/dev/null
      systemctl enable --now "$unit" >/dev/null 2>&1 || true
    done
    sleep 3
    if upsc "$UPS_NAME@localhost" ups.status >/dev/null 2>&1; then
      ok "UPS '$UPS_NAME' online: $(upsc "$UPS_NAME@localhost" ups.status 2>/dev/null), battery $(upsc "$UPS_NAME@localhost" battery.charge 2>/dev/null || echo '?')%"
    else
      warn "the UPS does not answer yet (driver $UPS_DRIVER, port $UPS_PORT): is it plugged in by USB? (see: journalctl -u 'nut-*')"
      return 1
    fi
  fi
  return 0
}
