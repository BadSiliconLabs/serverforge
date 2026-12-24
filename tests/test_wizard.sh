#!/usr/bin/env bash
# setup.sh --wizard with scripted answers: validation and re-asking, dependencies added by
# themselves, the saved file (0600, loads cleanly, no passwords), the dry run it chains into,
# editing an existing file (its values are the defaults, unknown settings kept, backup made),
# and saying no to saving.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap '[[ -n "${KEEP:-}" ]] && echo "kept $T" || rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }

# a fixed private address, whatever machine runs the test
mkdir -p "$T/bin"
cat >"$T/bin/ip" <<'EOS'
#!/usr/bin/env bash
case "$*" in
  *"route get"*) echo "1.1.1.1 via 192.168.1.1 dev eth0 src 192.168.1.20 uid 0" ;;
  *) exit 0 ;;
esac
EOS
chmod +x "$T/bin/ip"
# the wizard chains into "sudo setup.sh -n" when it is not root: run it as is, whatever this machine's sudo wants
printf '#!/bin/sh\nexec "$@"\n' >"$T/bin/sudo"; chmod +x "$T/bin/sudo"
F="$T/conf/config.env"

wizard() { # answers on stdin -> RC, output in $T/out
  set +e
  PATH="$T/bin:$PATH" SF_WIZARD_LAN="" SF_WIZARD_DRI="$T/no-gpu" "$HERE/setup.sh" --wizard -c "$F" >"$T/out" 2>&1
  RC=$?
  set -e
}
# shellcheck disable=SC1090
val() { ( set +u; . "$F"; printf '%s' "${!1}" ); }

echo "== a new config, with a few wrong answers on the way"
answers=(
  'bad_host!' nas01 Mars/Olympus Europe/Rome it_IT.UTF-8   # host name and time zone asked again
  alex 2 'not a github name!' alexdev n                     # admin, GitHub keys, sudo with password
  99999 2222 n                                              # SSH port asked again, no auto-reboot
  "4 5 8 9 11"                                              # media, live TV, cloud, photos, backups
  -                                                         # docker data root: default
  "" "" "" "" "" "" y "" y y ""                             # media folders and apps (+ Jellyseerr), on the LAN, VPN, wiring
  "" ""                                                     # Tunarr, filler folder
  1 cloud.example.com "" "maria luca" ""                    # cloud over HTTPS, users, office
  2 "" "maria@example.com bad@" "maria@example.com" n       # photos on the LAN, e-mail asked again, no ML
  "sftp:backup@nas:/restic"                                 # backups
  not-an-email me@example.com                               # Let's Encrypt e-mail asked again
  y 1 n                                                     # save, dry run, then not for real
)
wizard < <(printf '%s\n' "${answers[@]}")
[[ $RC -eq 0 ]] && ok "wizard finished" || { bad "wizard failed (rc=$RC)"; tail -25 "$T/out"; }
[[ -f "$F" && "$(stat -c %a "$F")" == 600 ]] && ok "config saved, root-only (0600)" || bad "config file missing or readable by others"
grep -q "letters, digits and '-' only" "$T/out" && grep -q "not a known time zone" "$T/out" && grep -q "a port is a number" "$T/out" \
  && grep -q "a GitHub user name" "$T/out" && grep -q "'bad@'" "$T/out" && ok "wrong answers explained and asked again" || bad "validation messages"
[[ "$(val HOSTNAME_NEW)" == nas01 && "$(val TIMEZONE)" == Europe/Rome && "$(val SSH_PORT)" == 2222 && "$(val ADMIN_GITHUB_USER)" == alexdev ]] \
  && ok "answers recorded" || bad "basic answers: $(grep -E '^(HOSTNAME_NEW|TIMEZONE|SSH_PORT|ADMIN_GITHUB_USER)=' "$F")"
M="$(val MODULES)"
[[ "$M" == "base,user,ssh,firewall,fail2ban,updates,sysctl,anvil,docker,caddy,medialib,media,medialink,iptv,cloud,photos,backup" ]] \
  && ok "baseline + roles, with Docker (needed by the apps) and Caddy (needed by the domain) added" || bad "MODULES=$M"
[[ "$(val MEDIA_SERVICES)" == "jellyfin,sonarr,radarr,prowlarr,qbittorrent,sabnzbd,jellyseerr" ]] && ok "media apps as chosen" || bad "MEDIA_SERVICES=$(val MEDIA_SERVICES)"
[[ "$(val JELLYFIN_COUNTRY)" == IT && "$(val JELLYFIN_METADATA_LANG)" == it ]] && ok "Jellyfin language follows the locale" || bad "Jellyfin locale"
[[ "$(val JELLYFIN_BIND)" == lan && "$(val MEDIA_ROUTES)" == "qbittorrent=vpn" ]] && grep -q "/etc/serverforge/tunnels/vpn.env" "$T/out" \
  && ok "Jellyfin on the LAN; torrents through a VPN, and where its settings go" || bad "JELLYFIN_BIND=$(val JELLYFIN_BIND) MEDIA_ROUTES=$(val MEDIA_ROUTES)"
[[ "$(val CLOUD_DOMAIN)" == cloud.example.com && "$(val CLOUD_USERS)" == "maria luca" && "$(val PHOTOS_BIND)" == lan && "$(val PHOTOS_ML)" == no ]] \
  && ok "cloud over HTTPS, photos on the LAN" || bad "cloud/photos answers"
[[ "$(val CADDY_EMAIL)" == me@example.com && "$(val RESTIC_REPOSITORY)" == "sftp:backup@nas:/restic" ]] && ok "certificate e-mail and backup target" || bad "caddy/backup"
! grep -qE '^[A-Z_]*_PASSWORD(_HASH)?=' "$F" && ok "no passwords in the file (the modules generate them)" || bad "a password setting was written"
grep -q "dry run finished: nothing was changed" "$T/out" && grep -q "Later:  sudo" "$T/out" && ok "chained into a dry run, then stopped as asked" || { bad "dry run step"; tail -15 "$T/out"; }

echo "== editing it again: Enter everywhere keeps everything"
printf '\n# my own tweak\nF2B_MAXRETRY="3"\n' >>"$F"
before="$(grep -vE '^#|^$|^F2B' "$F" | sort)"
wizard </dev/null     # no input at all: every question takes its default
[[ $RC -eq 0 ]] && ok "wizard finished on defaults alone" || { bad "edit run failed"; tail -20 "$T/out"; }
[[ "$(grep -vE '^#|^$|^F2B' "$F" | sort)" == "$before" ]] && ok "every value came back as the default" || { bad "values changed"; diff <(echo "$before") <(grep -vE '^#|^$|^F2B' "$F" | sort) || true; }
grep -q "^# ---- kept from your previous config ----" "$F" && grep -qx 'F2B_MAXRETRY="3"' "$F" && ok "settings the wizard does not ask about are kept" || bad "own setting lost"
ls "$T/conf"/config.env.bak-* >/dev/null 2>&1 && ok "previous version backed up" || bad "no backup of the old file"

echo "== the other roles: Docker UI, NAS, WireGuard, dashboard on the LAN"
F="$T/nas.env"
answers=(
  "" "" "" admin 3 y 22 n            # defaults, no key yet, passwordless sudo
  "2 3 6 7 10"                       # docker UI, Caddy, NAS, VPN, dashboard
  -                                  # docker data root
  /srv/storage "public,family" y     # NAS with NFS
  1 "phone laptop" n -               # WireGuard, two clients, split tunnel, detect endpoint
  2                                  # dashboard on the LAN
  -                                  # no Let's Encrypt e-mail
  y 3                                # save, stop
)
wizard < <(printf '%s\n' "${answers[@]}")
[[ $RC -eq 0 ]] && ok "wizard finished" || { bad "wizard failed (rc=$RC)"; tail -20 "$T/out"; }
[[ "$(val MODULES)" == "base,user,ssh,firewall,fail2ban,updates,sysctl,anvil,docker,dockerui,vpn,nas,caddy,dashboard" ]] && ok "Docker added for the Docker UI" || bad "MODULES=$(val MODULES)"
[[ "$(val NAS_SAMBA_SHARES)" == "public,family" && "$(val NAS_ENABLE_NFS)" == yes && "$(val VPN_TYPE)" == wireguard && "$(val WG_CLIENTS)" == "phone laptop" ]] \
  && ok "NAS shares and WireGuard clients" || bad "nas/vpn answers"
[[ "$(val DASH_BIND)" == 192.168.1.20 ]] && grep -q "plain HTTP" "$T/out" && ok "dashboard on the LAN address, with the clear-text warning" || bad "DASH_BIND=$(val DASH_BIND)"
[[ -z "$(val ADMIN_SSH_PUBKEY)$(val ADMIN_GITHUB_USER)" && "$(val ADMIN_PASSWORDLESS_SUDO)" == yes ]] && ok "no key for now, passwordless sudo" || bad "user answers"

echo "== saying no to saving"
F="$T/other.env"
wizard < <(printf '%s\n' "" "" "" admin 3 n 22 n "" n)
[[ $RC -ne 0 && ! -e "$F" ]] && grep -q "Nothing saved" "$T/out" && ok "nothing written" || bad "file written although declined"

[[ $fail -eq 0 ]] && echo "WIZARD TESTS PASSED" || { echo "WIZARD TESTS FAILED"; exit 1; }
