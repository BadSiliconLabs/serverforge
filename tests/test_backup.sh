#!/usr/bin/env bash
# modules/backup.sh with real restic against temp repositories (paths redirected to a temp dir):
# quoting of awkward passwords, missing paths, password never rotated, no silent re-init,
# migration from the old env-file format.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
command -v restic >/dev/null || { echo "SKIP: restic is not installed"; exit 0; }
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
export XDG_CACHE_HOME="$T/cache"

mkdir -p "$T/bin" "$T/data/sub" "$T/units" "$T/sbin"
printf '#!/usr/bin/env bash\nexit 0\n' >"$T/bin/systemctl"; chmod +x "$T/bin/systemctl"
echo "hello" >"$T/data/sub/file.txt"
NASTY='pa ss$(touch '"$T"'/pwned)'"'"'"`x`'

run_backup() { # ETC_DIR [VAR=value...] -> RC
  local etc="$1"; shift
  set +e
  (
    set -Eeuo pipefail
    export PATH="$T/bin:$PATH" DRY_RUN=0 ASSUME_YES=1 CURRENT_MODULE=backup
    export FORGE_DIR="$HERE" RESTIC_ETC="$etc" SF_SBIN_DIR="$T/sbin" SYSTEMD_UNIT_DIR="$T/units" BACKUP_DIR="$T/backups" SF_BACKUP_D="$T/no-registry"
    export RESTIC_REPOSITORY="" RESTIC_PASSWORD="" BACKUP_PATHS="$T/data $T/missing" FSTAB="$T/no-fstab" SF_BACKUP_STATE="$T/state"
    for kv in "$@"; do export "${kv?}"; done
    # shellcheck disable=SC1091
    . "$HERE/lib/common.sh"; detect_os; PKG="none"
    # shellcheck disable=SC1091
    . "$HERE/modules/backup.sh"
    module_backup
  ) >"$T/out" 2>&1
  RC=$?
  set -e
}
snapshots() { ( set -a; . "$1/env"; set +a; restic snapshots --json 2>/dev/null | jq length ); }

echo "== first run: awkward password, one missing path"
run_backup "$T/etc" RESTIC_REPOSITORY="$T/repo" RESTIC_PASSWORD="$NASTY"
[[ $RC -eq 0 ]] && ok "module succeeded" || { bad "module failed"; cat "$T/out"; }
[[ -f "$T/repo/config" ]] && ok "repository created by the module" || bad "repository missing"
[[ "$(cat "$T/etc/password")" == "$NASTY" ]] && ok "password stored verbatim in the password file" || bad "password mangled"
[[ "$(stat -c %a "$T/etc/password")" == 600 && "$(stat -c %a "$T/etc/env")" == 600 ]] && ok "credentials are 0600" || bad "perms"
grep -q 'RESTIC_PASSWORD=' "$T/etc/env" && bad "password still in the env file" || ok "env file holds no password"
[[ ! -e "$T/pwned" ]] && ok "password never executed as shell code" || bad "password was executed"

echo "== the generated backup script"
if "$T/sbin/serverforge-backup" >"$T/run.log" 2>&1; then ok "backup ran"; else bad "backup failed"; cat "$T/run.log"; fi
jq -e '.ok == true and .snapshots == 1 and (.last | test("^20")) and .size > 0 and (.at | type) == "number"' "$T/state/status.json" >/dev/null \
  && ok "how it went, for the app: ok, snapshots, the latest, the size (no secrets)" || bad "status.json: $(cat "$T/state/status.json" 2>/dev/null)"
[[ "$(snapshots "$T/etc")" == 1 ]] && ok "one snapshot" || bad "snapshot count $(snapshots "$T/etc")"
grep -q "skipping missing path: $T/missing" "$T/run.log" && ok "missing path skipped, not fatal" || bad "missing path handling"
[[ ! -e "$T/pwned" ]] && ok "still nothing executed" || bad "password executed by the script"

echo "== the monthly restore test"
[[ -x "$T/sbin/serverforge-restore-test" ]] && grep -q "OnCalendar=\*-\*-01" "$T/units/serverforge-restore-test.timer" && grep -q "ExecStart=$T/sbin/serverforge-restore-test" "$T/units/serverforge-restore-test.service" \
  && ok "restore test installed, monthly" || bad "restore test not installed"
touch -d '-1 hour' "$T"/data/* 2>/dev/null || true
if RESTIC_ETC="$T/etc" "$T/sbin/serverforge-restore-test" >"$T/rt.log" 2>&1; then grep -q "0 problem(s)" "$T/rt.log" && ok "restore test: sampled files come back identical" || bad "restore test output: $(cat "$T/rt.log")"; else bad "restore test failed: $(cat "$T/rt.log")"; fi
f="$(find "$T/data" -type f | head -1)"; printf 'silently corrupted' >"$f"; touch -d '-1 hour' "$f"
if RESTIC_ETC="$T/etc" SF_RESTORE_SAMPLE=1000 "$T/sbin/serverforge-restore-test" >"$T/rt.log" 2>&1; then bad "a file that differs from its backup went unnoticed"; else grep -q "DIFFERENT CONTENT: $f" "$T/rt.log" && ok "a file that no longer matches its backup is reported (exit 1)" || bad "restore test: $(cat "$T/rt.log")"; fi

echo "== modules register extra paths, excludes and a pre-backup step (backup.d)"
mkdir -p "$T/reg" "$T/app/data" "$T/app/db"; echo "file" >"$T/app/data/doc.txt"; echo "raw db" >"$T/app/db/raw.bin"
printf '%s\n' "$T/app" >"$T/reg/app.paths"; printf '%s\n' "$T/app/db" >"$T/reg/app.exclude"
printf '#!/usr/bin/env bash\necho dumped >"%s/app/dump.sql"\n' "$T" >"$T/reg/app.sh"; chmod +x "$T/reg/app.sh"
run_backup "$T/etc" RESTIC_REPOSITORY="$T/repo" SF_BACKUP_D="$T/reg"
"$T/sbin/serverforge-backup" >"$T/run.log" 2>&1 || { bad "backup with registry failed"; cat "$T/run.log"; }
LS="$( set -a; . "$T/etc/env"; set +a; restic ls latest 2>/dev/null )"
grep -q "/app/data/doc.txt" <<<"$LS" && grep -q "/app/dump.sql" <<<"$LS" && ok "registered path and the pre-backup dump are in the snapshot" || bad "registered path missing"
grep -q "/app/db/raw.bin" <<<"$LS" && bad "excluded live database files were backed up" || ok "registered excludes honoured"
printf '#!/usr/bin/env bash\nexit 3\n' >"$T/reg/app.sh"
if "$T/sbin/serverforge-backup" >"$T/run.log" 2>&1; then bad "a failed pre-backup step went unnoticed"; else grep -q "pre-backup step failed" "$T/run.log" && ok "a failed pre-backup step fails the run (files still backed up)" || bad "no message"; fi
rm -rf "$T/reg"

echo "== re-run with a different password in the config: the repository's password is kept"
run_backup "$T/etc" RESTIC_REPOSITORY="$T/repo" RESTIC_PASSWORD="something-else"
[[ "$(cat "$T/etc/password")" == "$NASTY" ]] && grep -q "keeping the old one" "$T/out" && ok "old password kept, with a warning" || bad "password rotated"
"$T/sbin/serverforge-backup" >"$T/run.log" 2>&1 && [[ "$(snapshots "$T/etc")" -ge 2 ]] && ok "backups keep working" || bad "second backup"

echo "== the repository disappears (e.g. backup disk not mounted): no silent new repository"
mv "$T/repo" "$T/repo.away"
if "$T/sbin/serverforge-backup" >"$T/run.log" 2>&1; then bad "backup claimed success"; else ok "backup fails"; fi
[[ ! -e "$T/repo" ]] && ok "no new repository was created in its place" || bad "a new repository was initialised"
mv "$T/repo.away" "$T/repo"

echo "== re-run while the repository is unreachable: the module refuses to create a new one"
mv "$T/repo" "$T/repo.away"
run_backup "$T/etc" RESTIC_REPOSITORY="$T/repo"
[[ $RC -ne 0 ]] && grep -q "Not creating a new one" "$T/out" && ok "module fails instead of re-creating" || { bad "re-created or silent"; cat "$T/out"; }
[[ ! -e "$T/repo" ]] && ok "nothing created in its place" || bad "a new repository was created by the module"
mv "$T/repo.away" "$T/repo"

echo "== first setup that cannot finish (path blocked), then works once fixed"
touch "$T/blocked"
run_backup "$T/etc2" RESTIC_REPOSITORY="$T/blocked/repo" RESTIC_PASSWORD="first-try-pw"
[[ $RC -ne 0 ]] && ok "first attempt fails loudly" || bad "first attempt did not fail"
rm -f "$T/blocked"
run_backup "$T/etc2" RESTIC_REPOSITORY="$T/blocked/repo"
[[ $RC -eq 0 && -f "$T/blocked/repo/config" ]] && ok "re-run creates it (it was never created before)" || { bad "pending repository never created"; cat "$T/out"; }

echo "== a backup disk listed in fstab but not mounted: no repository on the system disk"
mkdir -p "$T/mnt/usb"; printf 'UUID=1234 %s ext4 defaults,nofail 0 2\n' "$T/mnt/usb" >"$T/fstab"
run_backup "$T/etc3" RESTIC_REPOSITORY="$T/mnt/usb/restic" FSTAB="$T/fstab"
[[ $RC -ne 0 ]] && grep -q "is in /etc/fstab but not mounted" "$T/out" && [[ ! -e "$T/mnt/usb/restic" ]] && ok "refused, nothing created" || { bad "repository created on the unmounted mount point"; cat "$T/out"; }

echo "== migration from the old format (password inside env, read the way the old script read it)"
mkdir -p "$T/legacy"; RESTIC_PASSWORD=pass restic init -r "$T/legacyrepo" >/dev/null 2>&1
printf 'RESTIC_REPOSITORY=%s\nRESTIC_PASSWORD=pa\\ss\nAWS_ACCESS_KEY_ID=AKIAEXAMPLE\n' "$T/legacyrepo" >"$T/legacy/env"
run_backup "$T/legacy"
[[ $RC -eq 0 ]] && [[ "$(cat "$T/legacy/password")" == "pass" ]] && ok "old password moved (pa\\ss sourced = pass, as the old script used it)" || { bad "migration"; cat "$T/out"; cat "$T/legacy/password"; }
grep -q "RESTIC_REPOSITORY=$T/legacyrepo" "$T/legacy/env" && ok "repository kept" || bad "repository lost"
grep -qx "AWS_ACCESS_KEY_ID=AKIAEXAMPLE" "$T/legacy/env.local" && ok "extra settings moved to env.local" || bad "extra settings dropped"
"$T/sbin/serverforge-backup" >"$T/run.log" 2>&1 && ok "backup works after migration" || { bad "backup after migration"; cat "$T/run.log"; }

[[ $fail -eq 0 ]] && echo "BACKUP TESTS PASSED" || { echo "BACKUP TESTS FAILED"; exit 1; }
