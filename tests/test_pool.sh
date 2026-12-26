#!/usr/bin/env bash
# pool: modules/pool.sh against fake disks (stub blkid/lsblk/findmnt/mkfs): disks with data used as they
# are, blank ones formatted only when allowed, the system disk and mounted disks refused, the fstab
# block (UUIDs, nofail, mergerfs) and the SnapRAID config; sf-snapraid holding back a sync after mass
# deletions.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap '[[ -n "${KEEP:-}" ]] && echo "kept $T" || rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
mkdir -p "$T/bin" "$T/dev" "$T/etc/systemd" "$T/units" "$T/sbin"
for d in sda sdb sdc sdd; do : >"$T/dev/$d"; done
# fake disks: sda = system disk; sdb = has ext4 with data; sdc = blank; sdd = blank (parity)
cat >"$T/bin/blkid" <<EOS
#!/usr/bin/env bash
dev="\${@: -1}"; what="\$4"
[[ -f "\$dev.fs" ]] || exit 2
case "\$what" in TYPE) cat "\$dev.fs" ;; UUID) echo "uuid-\$(basename "\$dev")" ;; esac
EOS
printf 'ext4\n' >"$T/dev/sdb.fs"
cat >"$T/bin/mkfs.ext4" <<EOS
#!/usr/bin/env bash
echo "mkfs.ext4 \$*" >>"$T/calls.log"; echo ext4 >"\${@: -1}.fs"
EOS
cat >"$T/bin/lsblk" <<EOS
#!/usr/bin/env bash
case "\$*" in *PKNAME*) echo sda ;; *NAME*) echo "\$(basename "\${@: -1}")" ;; esac
EOS
cat >"$T/bin/findmnt" <<EOS
#!/usr/bin/env bash
case "\$*" in *"-nvo SOURCE /"*) echo "$T/dev/sda1" ;; *"-S $T/dev/sdb"*) [[ -f "$T/sdb-mounted" ]] && echo /media/usb ;; esac
exit 0
EOS
printf '#!/bin/sh\nexit 0\n' >"$T/bin/dpkg"; printf '#!/bin/sh\necho "systemctl $*" >>"%s/calls.log"\n' "$T" >"$T/bin/systemctl"
chmod +x "$T/bin/"*
printf '# your own line\nUUID=abc / ext4 defaults 0 1\n' >"$T/fstab"
run_pool() (
  set -Eeuo pipefail
  export PATH="$T/bin:$PATH" DRY_RUN=0 ASSUME_YES=1 FORGE_DIR="$HERE" BACKUP_DIR="$T/backups" CURRENT_MODULE=pool
  export POOL_FSTAB="$T/fstab" POOL_ETC="$T/etc" POOL_UNITS="$T/units" POOL_SBIN="$T/sbin" POOL_MOUNT="$T/storage" POOL_STATE="$T/state"
  for kv in "$@"; do export "${kv?}"; done
  # shellcheck disable=SC1091
  . "$HERE/lib/common.sh"; detect_os; PKG=apt
  # shellcheck disable=SC1091
  . "$HERE/modules/pool.sh"
  _pool_isblock() { [[ -e "$1" ]]; }
  mkdir() { command mkdir -p "$T$(printf '%s' "${@: -1}" | sed "s|^$T||")"; }   # /mnt/sf-* into the scratch dir
  module_pool
)

echo "== safety"
set +e; run_pool POOL_DISKS="$T/dev/sdb $T/dev/sdc" >"$T/r1.log" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -q "is blank (no filesystem). POOL_FORMAT=yes" "$T/r1.log" && ok "a blank disk is not formatted without POOL_FORMAT=yes" || bad "blank disk handling (rc=$rc)"
! grep -q mkfs "$T/calls.log" 2>/dev/null && ok "nothing formatted" || bad "formatted anyway"
set +e; run_pool POOL_DISKS="$T/dev/sda" >"$T/r2.log" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -q "is the system disk: refusing" "$T/r2.log" && ok "the system disk is refused" || bad "system disk accepted"
touch "$T/sdb-mounted"
set +e; run_pool POOL_DISKS="$T/dev/sdb" >"$T/r3.log" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -q "is mounted at /media/usb: refusing" "$T/r3.log" && ok "a disk mounted elsewhere is refused" || bad "mounted disk accepted"
rm -f "$T/sdb-mounted"

echo "== a pool of a disk with data, a blank disk, and parity"
set +e; run_pool POOL_DISKS="$T/dev/sdb $T/dev/sdc" POOL_PARITY="$T/dev/sdd" POOL_FORMAT=yes >"$T/r4.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "pool run failed"; tail "$T/r4.log"; }
grep -q "sdb already has a ext4 filesystem: used as it is" "$T/r4.log" && ! grep -q "mkfs.ext4.*sdb" "$T/calls.log" && ok "the disk with data is kept as it is" || bad "data disk formatted?"
grep -q "mkfs.ext4 -q -m 0 -L sf-data2 $T/dev/sdc" "$T/calls.log" && grep -q "mkfs.ext4 -q -m 0 -L sf-parity1 $T/dev/sdd" "$T/calls.log" && ok "blank disks formatted (POOL_FORMAT=yes), labelled" || bad "mkfs calls: $(cat "$T/calls.log")"
grep -qx 'UUID=uuid-sdb /mnt/sf-data1 ext4 defaults,nofail,noatime 0 2' "$T/fstab" && grep -qx 'UUID=uuid-sdd /mnt/sf-parity1 ext4 defaults,nofail,noatime 0 2' "$T/fstab" \
  && ok "fstab: disks by UUID, nofail (a dead disk does not stop the boot)" || bad "fstab: $(cat "$T/fstab")"
grep -q "^/mnt/sf-data1:/mnt/sf-data2 $T/storage fuse.mergerfs .*category.create=mfs,moveonenospc=true.*fsname=sfpool 0 0$" "$T/fstab" && ok "mergerfs pools the data disks (most free space first)" || bad "mergerfs line"
grep -qx '# your own line' "$T/fstab" && grep -qx 'UUID=abc / ext4 defaults 0 1' "$T/fstab" && ok "the rest of fstab is untouched" || bad "fstab clobbered"
C="$T/etc/snapraid.conf"
grep -qx "parity /mnt/sf-parity1/snapraid.parity" "$C" && grep -qx "data d1 /mnt/sf-data1/" "$C" && grep -qx "data d2 /mnt/sf-data2/" "$C" \
  && grep -qx "content /var/lib/snapraid/snapraid.content" "$C" && grep -qx "content /mnt/sf-data2/.snapraid.content" "$C" && ok "snapraid.conf: parity, data disks, content files on several disks" || bad "snapraid.conf: $(cat "$C")"
grep -q 'OnCalendar=\*-\*-\* 03:30' "$T/units/sf-snapraid.timer" && [[ -x "$T/sbin/sf-snapraid" ]] && ok "nightly sync timer + sf-snapraid" || bad "timer/script"
cp "$T/fstab" "$T/fstab.1"; run_pool POOL_DISKS="$T/dev/sdb $T/dev/sdc" POOL_PARITY="$T/dev/sdd" POOL_FORMAT=yes >/dev/null 2>&1
cmp -s "$T/fstab" "$T/fstab.1" && [[ "$(grep -c '>>> serverforge pool' "$T/fstab")" == 1 ]] && ok "second run: fstab block unchanged, not repeated" || bad "fstab changed on rerun"
[[ "$(grep -c mkfs "$T/calls.log")" == 2 ]] && ok "second run: nothing formatted again" || bad "formatted again"

echo "== spindown (POOL_SPINDOWN)"
for d in sdb sdc sdd; do mkdir -p "$T/sys/block/$d/queue"; done
echo 1 >"$T/sys/block/sdb/queue/rotational"; echo 0 >"$T/sys/block/sdc/queue/rotational"; echo 1 >"$T/sys/block/sdd/queue/rotational"
set +e; run_pool POOL_DISKS="$T/dev/sdb $T/dev/sdc" POOL_PARITY="$T/dev/sdd" POOL_FORMAT=yes POOL_SPINDOWN=20 POOL_SYS="$T/sys" >"$T/r5.log" 2>&1; rc=$?; set -e
H="$T/etc/default/hd-idle"
[[ $rc -eq 0 ]] && grep -qx "HD_IDLE_OPTS=\"-i 0 -a $T/dev/sdb -i 1200 -a $T/dev/sdd -i 1200\"" "$H" && grep -qx "START_HD_IDLE=true" "$H" \
  && ok "hd-idle: the spinning data and parity disks after 20 minutes; nothing else (-i 0)" || bad "hd-idle: rc=$rc $(cat "$H" 2>/dev/null) $(tail -3 "$T/r5.log")"
grep -q "sdc is an SSD: left alone" "$T/r5.log" && grep -q "is an sdX name, which can change at boot" "$T/r5.log" && ok "an SSD left alone; sdX names warned about (use /dev/disk/by-id)" || bad "spindown notes: $(grep spindown "$T/r5.log")"
set +e; run_pool POOL_DISKS="$T/dev/sdb $T/dev/sdc" POOL_PARITY="$T/dev/sdd" POOL_FORMAT=yes POOL_SPINDOWN=no POOL_SYS="$T/sys" >/dev/null 2>&1; set -e
grep -qx "START_HD_IDLE=false" "$H" && ! grep -q HD_IDLE_OPTS "$H" && ok "POOL_SPINDOWN=no again: hd-idle off" || bad "spindown off: $(cat "$H")"
set +e; run_pool POOL_DISKS="$T/dev/sdb" POOL_SPINDOWN=soon >/dev/null 2>&1; rc=$?; set -e; [[ $rc -ne 0 ]] && ok "POOL_SPINDOWN: minutes or no" || bad "bad POOL_SPINDOWN accepted"

echo "== sf-snapraid"
cat >"$T/bin/snapraid" <<EOS
#!/usr/bin/env bash
echo "snapraid \$*" >>"$T/sr.log"
case "\$1" in
  diff) printf '%8s equal\n%8s added\n%8s removed\n' 100 3 "\$(cat "$T/removed")"; [[ "\$(cat "$T/removed")" == 0 ]] && exit 0 || exit 2 ;;
  sync|scrub) exit 0 ;;
esac
EOS
printf '#!/bin/sh\n{ echo "$2"; cat; } >>"%s/notes.log"\n' "$T" >"$T/bin/notify"; chmod +x "$T/bin/snapraid" "$T/bin/notify"
printf 'DELETE_LIMIT=50\n' >"$T/pool.env"
sr() { echo "$1" >"$T/removed"; SF_SNAPRAID_ENV="$T/pool.env" SNAPRAID="$T/bin/snapraid" SF_NOTIFY_BIN="$T/bin/notify" "$HERE/pool/sf-snapraid" "${@:2}" >/dev/null 2>&1; }
sr 4 && grep -q "^snapraid sync" "$T/sr.log" && ok "a few changes: synced" || bad "no sync"
: >"$T/sr.log"
set +e; sr 500; rc=$?; set -e
[[ $rc -ne 0 ]] && ! grep -q "^snapraid sync" "$T/sr.log" && grep -q "sync held back" "$T/notes.log" && grep -q "500 files were deleted" "$T/notes.log" && ok "500 deletions: sync held back, you are told" || bad "mass deletion synced (rc=$rc)"
: >"$T/sr.log"; sr 500 --force && grep -q "^snapraid sync" "$T/sr.log" && ok "--force syncs after you checked" || bad "--force"
: >"$T/sr.log"; SF_SNAPRAID_SCRUB=1 sr 0 && grep -q "^snapraid scrub -p 8 -o 10" "$T/sr.log" && ! grep -q "^snapraid sync" "$T/sr.log" && ok "nothing changed: no sync; weekly scrub of 8%" || bad "scrub/no-op: $(cat "$T/sr.log")"

[[ $fail -eq 0 ]] && echo "POOL TESTS PASSED" || { echo "POOL TESTS FAILED"; exit 1; }
