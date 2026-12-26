#!/usr/bin/env bash
# backup: restic with a systemd timer, retention policy and root-only credentials.
# shellcheck shell=bash
#
#   /etc/restic/env        repository location (managed)
#   /etc/restic/password   repository password (0600, never rotated: it unlocks the existing backups)
#   /etc/restic/env.local  your own extras, e.g. AWS_ACCESS_KEY_ID=... for S3/B2 (never touched)

# _backup_saved ETC VAR : a value an earlier run saved (so re-runs never rotate the password out
# from under the repository). The env file is read exactly the way the backup script reads it:
# by sourcing it, which is also what older versions (password inside env, unquoted) did.
_backup_saved() {
  if [[ "$2" == "RESTIC_PASSWORD" && -s "$1/password" ]]; then cat "$1/password"; return 0; fi
  [[ -r "$1/env" ]] || return 0
  # shellcheck disable=SC1090,SC1091
  ( trap - ERR; set +eu; . "$1/env" >/dev/null 2>&1; printf '%s' "${!2-}" ) || true
}

# lines of an old-format env file that are neither the repository nor the password (cloud credentials...)
_backup_legacy_extras() {
  [[ -r "$1/env" ]] && ! grep -q '^RESTIC_PASSWORD_FILE=' "$1/env" || return 0
  grep -vE '^[[:space:]]*(#|$)|^[[:space:]]*(export[[:space:]]+)?RESTIC_(REPOSITORY|PASSWORD)=' "$1/env" || true
}

# _backup_unmounted_parent PATH : a parent directory that /etc/fstab mounts but that is not mounted now
# (a repository "inside" it would really be on the system disk)
_backup_unmounted_parent() {
  local d="$1" mp
  while [[ "$d" == /?* ]]; do
    d="${d%/*}"; [[ -n "$d" ]] || d="/"
    [[ "$d" == "/" ]] && return 1
    mp="$(awk -v d="$d" '$1 !~ /^#/ && $2 == d { print $2; exit }' "${FSTAB:-/etc/fstab}" 2>/dev/null)" || mp=""
    if [[ -n "$mp" ]] && ! mountpoint -q "$d"; then printf '%s' "$d"; return 0; fi
  done
  return 1
}

module_backup() {
  cfg RESTIC_REPOSITORY ""
  cfg RESTIC_PASSWORD ""
  cfg BACKUP_PATHS "/etc /home"
  cfg BACKUP_SCHEDULE "*-*-* 03:00:00"
  cfg BACKUP_KEEP_DAILY "7"
  cfg BACKUP_KEEP_WEEKLY "4"
  cfg BACKUP_KEEP_MONTHLY "6"

  local n
  for n in "$BACKUP_KEEP_DAILY" "$BACKUP_KEEP_WEEKLY" "$BACKUP_KEEP_MONTHLY"; do
    [[ "$n" =~ ^[0-9]+$ ]] || die "BACKUP_KEEP_* must be whole numbers (got '$n')"
  done
  local p paths=()
  for p in $BACKUP_PATHS; do
    [[ "$p" == /* ]] || die "BACKUP_PATHS entries must be absolute paths (got '$p')"
    paths+=("$p")
  done
  [[ ${#paths[@]} -gt 0 ]] || die "BACKUP_PATHS is empty"

  local etc="${RESTIC_ETC:-/etc/restic}" sbin="${SF_SBIN_DIR:-/usr/local/sbin}" units="${SYSTEMD_UNIT_DIR:-/etc/systemd/system}"
  local saved_repo saved_pw legacy_extras first_setup=0
  saved_repo="$(_backup_saved "$etc" RESTIC_REPOSITORY)"; saved_pw="$(_backup_saved "$etc" RESTIC_PASSWORD)"
  legacy_extras="$(_backup_legacy_extras "$etc")"
  [[ -n "$RESTIC_REPOSITORY" ]] || RESTIC_REPOSITORY="$saved_repo"
  if [[ "$RESTIC_REPOSITORY" == "$saved_repo" && -n "$saved_pw" ]]; then
    # same repository: its password cannot change here (that needs `restic key passwd`)
    if [[ -n "$RESTIC_PASSWORD" && "$RESTIC_PASSWORD" != "$saved_pw" ]]; then
      warn "RESTIC_PASSWORD differs from the one this repository uses; keeping the old one (to change it: restic key passwd)"
    fi
    RESTIC_PASSWORD="$saved_pw"
  fi
  if [[ -z "$RESTIC_REPOSITORY" ]]; then
    RESTIC_REPOSITORY="/var/backups/restic-repo"
    warn "RESTIC_REPOSITORY not set: using the LOCAL repository $RESTIC_REPOSITORY (does not survive a dead disk; point it at another host or cloud storage)"
  fi
  # May the repository be created? Only if it has never been seen working: "ok:<repo>" once it
  # opened, "pending:<repo>" while the first creation has not succeeded yet. A repository set up by
  # an older version (password already saved, no state) is assumed to exist.
  local state_file="$etc/.repository-state" state
  state="$(cat "$state_file" 2>/dev/null)" || state=""
  if [[ "$state" == "ok:$RESTIC_REPOSITORY" ]]; then first_setup=0
  elif [[ "$state" == "pending:$RESTIC_REPOSITORY" ]]; then first_setup=1
  elif [[ -n "$saved_pw" && "$RESTIC_REPOSITORY" == "$saved_repo" ]]; then first_setup=0
  else first_setup=1; fi
  if [[ -z "$RESTIC_PASSWORD" ]]; then
    RESTIC_PASSWORD="$(gen_secret 24)"
    if [[ "$DRY_RUN" == "1" ]]; then log "[dry-run] would generate a restic password"
    else ok "generated a restic password (root-only in $etc/password). Copy it somewhere off this server."; fi
  fi

  pkg_install restic

  run install -d -m 700 "$etc"
  write_file "$etc/password" 0600 < <(printf '%s\n' "$RESTIC_PASSWORD")
  write_file "$etc/env" 0600 < <(printf '# managed by serverforge\nRESTIC_REPOSITORY=%q\nRESTIC_PASSWORD_FILE=%q\n' "$RESTIC_REPOSITORY" "$etc/password")
  if [[ ! -e "$etc/env.local" && "$DRY_RUN" != "1" ]]; then
    ( umask 077; cat >"$etc/env.local" <<'EOF'
# Extra settings for restic, kept across serverforge runs. Examples:
#   AWS_ACCESS_KEY_ID=...            (S3 / MinIO / Wasabi)
#   AWS_SECRET_ACCESS_KEY=...
#   B2_ACCOUNT_ID=...                (Backblaze B2)
#   B2_ACCOUNT_KEY=...
EOF
    )
  fi
  # older versions kept everything in env: move extra settings (cloud credentials) to env.local
  if [[ -n "$legacy_extras" && "$DRY_RUN" != "1" ]] && ! grep -qF "$(head -n1 <<<"$legacy_extras")" "$etc/env.local" 2>/dev/null; then
    { printf '\n# moved here from %s by serverforge\n' "$etc/env"; printf '%s\n' "$legacy_extras"; } >>"$etc/env.local"
    chmod 600 "$etc/env.local"
    log "moved $(wc -l <<<"$legacy_extras") extra setting(s) from $etc/env to $etc/env.local"
  fi

  local reg="${SF_BACKUP_D:-/etc/serverforge/backup.d}" state="${SF_BACKUP_STATE:-/var/lib/serverforge/backup}"
  run install -d -m 0700 "$reg"
  run install -d -m 0700 "$state"
  write_file "$sbin/serverforge-backup" 0750 <<EOF
#!/usr/bin/env bash
# managed by serverforge (module: backup)
set -euo pipefail
set -a; . "$etc/env"; if [[ -r "$etc/env.local" ]]; then . "$etc/env.local"; fi; set +a
# the repository is created by setup.sh, never here: a missing repository (say, an unmounted
# backup disk) must be an error, not a reason to start a new one somewhere else
restic cat config >/dev/null || { echo "restic repository \$RESTIC_REPOSITORY is not reachable" >&2; exit 1; }
restic unlock >/dev/null 2>&1 || true   # removes only stale locks left by a crashed run

# Other modules register what they need in $reg (see the README):
#   NAME.sh       runs first, e.g. a consistent database dump
#   NAME.paths    extra paths to back up, one per line
#   NAME.exclude  restic exclude patterns (live database files, caches that can be rebuilt)
rc=0
for h in "$reg"/*.sh; do
  [[ -x "\$h" ]] || continue
  "\$h" || { echo "pre-backup step failed: \$h" >&2; rc=1; }
done
paths=() excludes=()
for p in $(printf '%q ' "${paths[@]}"); do
  if [[ -e "\$p" ]]; then paths+=("\$p"); else echo "skipping missing path: \$p" >&2; fi
done
for f in "$reg"/*.paths; do
  [[ -r "\$f" ]] || continue
  while IFS= read -r p; do
    [[ "\$p" == /* ]] || continue
    if [[ -e "\$p" ]]; then paths+=("\$p"); else echo "skipping missing path: \$p (from \$f)" >&2; fi
  done <"\$f"
done
for f in "$reg"/*.exclude; do [[ -r "\$f" ]] && excludes+=(--exclude-file "\$f"); done
[[ \${#paths[@]} -gt 0 ]] || { echo "nothing to back up" >&2; exit 1; }
restic backup --one-file-system --exclude-caches "\${excludes[@]}" "\${paths[@]}"
restic forget --prune --keep-daily $BACKUP_KEEP_DAILY --keep-weekly $BACKUP_KEEP_WEEKLY --keep-monthly $BACKUP_KEEP_MONTHLY
# structure check daily; once a week also read back 5% of the data (costs download traffic on cloud storage)
if [[ "\$(date +%u)" == "7" ]]; then restic check --read-data-subset=5%; else restic check; fi
# how it went, for the app and the dashboard (what is in the repository, no secrets)
snaps="\$(restic snapshots --json 2>/dev/null || echo '[]')"; stats="\$(restic stats --mode raw-data --json 2>/dev/null || echo '{}')"
jq -n --argjson s "\$snaps" --argjson t "\$stats" --argjson rc "\$rc" \
  '{at: (now | floor), ok: (\$rc == 0), snapshots: (\$s | length), last: ((\$s | map(.time) | max) // null),
    size: (\$t.total_size // null), size_uncompressed: (\$t.total_uncompressed_size // null)}' >"$state/status.json.tmp" \
  && mv "$state/status.json.tmp" "$state/status.json" || true
exit "\$rc"
EOF

  write_file "$units/serverforge-backup.service" 0644 <<EOF
[Unit]
Description=serverforge restic backup
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$sbin/serverforge-backup
Nice=10
IOSchedulingClass=idle
EOF

  write_file "$units/serverforge-backup.timer" 0644 <<EOF
[Unit]
Description=Run serverforge restic backup

[Timer]
OnCalendar=$BACKUP_SCHEDULE
RandomizedDelaySec=15m
Persistent=true

[Install]
WantedBy=timers.target
EOF

  run systemctl daemon-reload
  run systemctl enable --now serverforge-backup.timer
  # once a month: restore a random sample from the latest snapshot and compare it with the originals
  write_file "$sbin/serverforge-restore-test" 0750 <"$FORGE_DIR/backup/serverforge-restore-test"
  write_file "$units/serverforge-restore-test.service" 0644 <<EOF
# managed by serverforge (backup)
[Unit]
Description=serverforge: restore a sample of the backup and compare it with the originals
After=network-online.target

[Service]
Type=oneshot
ExecStart=$sbin/serverforge-restore-test
Nice=15
IOSchedulingClass=idle
EOF
  write_file "$units/serverforge-restore-test.timer" 0644 <<'EOF'
# managed by serverforge (backup)
[Unit]
Description=serverforge: monthly restore test of the backup

[Timer]
OnCalendar=*-*-01 05:20
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
EOF
  run systemctl daemon-reload
  run systemctl enable --now serverforge-restore-test.timer

  # create the repository once, here, where a human can see it fail; never on a re-run (a
  # repository that went missing, say on an unplugged disk, must not be silently replaced)
  if [[ "$DRY_RUN" != "1" ]]; then
    local where
    [[ $first_setup -eq 1 ]] && printf 'pending:%s\n' "$RESTIC_REPOSITORY" >"$state_file"
    if ( set -a; . "$etc/env"; [[ -r "$etc/env.local" ]] && . "$etc/env.local"; set +a
         timeout 120 restic cat config >/dev/null 2>&1 ); then
      log "restic repository $RESTIC_REPOSITORY is ready"
    elif [[ $first_setup -eq 0 ]]; then
      warn "the restic repository $RESTIC_REPOSITORY cannot be opened (disk not mounted? network? credentials in $etc/env.local?). Not creating a new one: it holds your existing backups."
      return 1
    elif [[ "$RESTIC_REPOSITORY" == /* ]] && where="$(_backup_unmounted_parent "$RESTIC_REPOSITORY")"; then
      warn "$where is in /etc/fstab but not mounted: a repository created now would land on the system disk. Mount it, then re-run: sudo ./setup.sh -m backup"
      return 1
    elif ( set -a; . "$etc/env"; [[ -r "$etc/env.local" ]] && . "$etc/env.local"; set +a
           timeout 300 restic init ); then
      ok "created restic repository $RESTIC_REPOSITORY"
    else
      warn "could not create the repository $RESTIC_REPOSITORY (credentials in $etc/env.local? network?). Fix it, then re-run: sudo ./setup.sh -m backup"
      return 1
    fi
  fi
  [[ "$DRY_RUN" == "1" ]] || printf 'ok:%s\n' "$RESTIC_REPOSITORY" >"$state_file"
  ok "backup timer installed. Test now with: sudo systemctl start serverforge-backup.service"
  return 0
}
