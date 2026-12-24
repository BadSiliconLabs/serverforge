#!/usr/bin/env bash
# setup.sh --rebuild with a real restic repository: a fake old server (settings, passwords, VPN and SSH
# host keys, registered app data, /home, and things that must NOT come back: fstab, machine-id) is
# backed up, then restored into an empty "new machine"; the config comes back with the disk-erasing
# switches off; a wrong password and an empty repository stop it. Skipped without restic.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
command -v restic >/dev/null || { echo "SKIP: restic not installed"; exit 0; }
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
O="$T/old"   # the old server's files, at their real paths under $O
mkdir -p "$O/etc/serverforge/backup.d" "$O/etc/restic" "$O/etc/wireguard" "$O/etc/ssh" "$O/home/admin" "$O/srv/appdata/apps/vaultwarden" "$O/srv/media"
printf 'MODULES="base,raid,pool,apps"\nRAID_I_UNDERSTAND_DATA_LOSS="yes"\nPOOL_FORMAT=yes\nAPPS="vaultwarden"\n' >"$O/etc/serverforge/config.env"
echo "vault-admin-token" >"$O/etc/serverforge/vaultwarden-admin-token"
printf '/srv/appdata/apps\n' >"$O/etc/serverforge/backup.d/apps.paths"
echo "RESTIC_REPOSITORY=/old/place" >"$O/etc/restic/env"
echo "[Interface]" >"$O/etc/wireguard/wg0.conf"
echo "HOSTKEY" >"$O/etc/ssh/ssh_host_ed25519_key"; echo "Port 22" >"$O/etc/ssh/sshd_config"
echo "my notes" >"$O/home/admin/notes.txt"
echo "the vault db" >"$O/srv/appdata/apps/vaultwarden/db.sqlite3"
echo "a movie" >"$O/srv/media/movie.mkv"          # not registered: big media is not in this backup
echo "UUID=old / ext4" >"$O/etc/fstab"; echo "oldmachineid" >"$O/etc/machine-id"
printf 'backup-pw\n' >"$T/pw"
export RESTIC_REPOSITORY="$T/repo" RESTIC_PASSWORD_FILE="$T/pw"
restic init -q >/dev/null
(cd "$O" && restic backup -q --host oldbox etc home srv >/dev/null)
unset RESTIC_REPOSITORY

N="$T/new"; mkdir -p "$N"
rb() { SF_REBUILD_TARGET="$N" SF_REBUILD_CONFIG="$T/forge/config.env" SF_TEST_NOROOT=1 "$HERE/setup.sh" --rebuild "$@"; }
mkdir -p "$T/forge"
set +e; rb "$T/repo" >"$T/r.log" 2>&1; rc=$?; set -e
[[ $rc -eq 0 ]] && ok "rebuild ran" || { bad "rebuild failed"; tail -5 "$T/r.log"; }
[[ "$(cat "$N/etc/serverforge/vaultwarden-admin-token" 2>/dev/null)" == vault-admin-token && -f "$N/etc/restic/env" ]] && ok "settings and generated passwords back" || bad "settings"
[[ -f "$N/etc/wireguard/wg0.conf" && -f "$N/etc/ssh/ssh_host_ed25519_key" && ! -e "$N/etc/ssh/sshd_config" ]] && ok "VPN keys and SSH host keys back (not sshd_config)" || bad "keys"
[[ "$(cat "$N/srv/appdata/apps/vaultwarden/db.sqlite3" 2>/dev/null)" == "the vault db" && -f "$N/home/admin/notes.txt" ]] && ok "registered app data and /home back" || bad "data"
[[ ! -e "$N/etc/fstab" && ! -e "$N/etc/machine-id" && ! -e "$N/srv/media/movie.mkv" ]] && ok "fstab, machine-id and unregistered paths left alone" || bad "restored too much: $(cd "$N" && find . -type f | tr '\n' ' ')"
C="$T/forge/config.env"
grep -q '^RAID_I_UNDERSTAND_DATA_LOSS="no"' "$C" && grep -q '^POOL_FORMAT="no"' "$C" && grep -q '^APPS="vaultwarden"' "$C" && [[ "$(stat -c %a "$C")" == 600 ]] \
  && ok "config back next to setup.sh (0600), disk-erasing switches off" || bad "config: $(cat "$C" 2>/dev/null)"
grep -q "snapshot .* of oldbox" "$T/r.log" && grep -q -- "-n " "$T/r.log" && ok "says which snapshot, and that a dry run comes next" || bad "messages: $(cat "$T/r.log")"
printf 'MODULES="base"\n' >"$C"; rb "$T/repo" >/dev/null 2>&1 || true
[[ "$(cat "$C")" == 'MODULES="base"' && -f "$C.rebuilt" ]] && ok "an existing different config.env is never overwritten (.rebuilt next to it)" || bad "config overwritten"
printf 'wrong\n' >"$T/pw2"; set +e; RESTIC_PASSWORD_FILE="$T/pw2" rb "$T/repo" >"$T/w.log" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -q "cannot open the backups" "$T/w.log" && ok "wrong password: stops, says so" || bad "wrong password: rc=$rc"
RESTIC_PASSWORD_FILE="$T/pw" RESTIC_REPOSITORY="$T/empty" restic init -q >/dev/null
set +e; rb "$T/empty" >"$T/e.log" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -q "no snapshot" "$T/e.log" && ok "empty repository: stops" || bad "empty repo: rc=$rc"
set +e; RESTIC_PASSWORD_FILE="" "$HERE/setup.sh" --rebuild "$T/repo" </dev/null >"$T/n.log" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -qE "RESTIC_PASSWORD_FILE|root" "$T/n.log" && ok "no password and no terminal: refuses (never an argument)" || bad "no password: $(cat "$T/n.log")"
[[ $fail -eq 0 ]] && echo "REBUILD TESTS PASSED" || { echo "REBUILD TESTS FAILED"; exit 1; }
