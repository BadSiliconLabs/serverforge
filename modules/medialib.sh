#!/usr/bin/env bash
# medialib: a catalog of every movie, episode and track you have (SQLite), independent of Jellyfin/Navidrome, updated on every download.
# shellcheck shell=bash
#
#   - medialib (CLI): search, stats, missing-subs LANG, show, export --csv; a read-only JSON API on
#     127.0.0.1:$MEDIALIB_PORT (/api/stats, /api/items?q=, /api/missing-subs?lang=);
#   - what it knows: title, year, show/season/episode, artist/album/track, size, duration, resolution,
#     video codec, 10-bit/HDR, audio and subtitle languages (ffprobe), external subtitle files, and the
#     TMDB/TVDB/IMDb/MusicBrainz ids the *arr apps report;
#   - kept up to date three ways: Sonarr/Radarr/Lidarr call a tiny script on every import, upgrade,
#     rename and delete (medialink adds it as a "Custom Script" connection; the event lands in
#     $MEDIA_ROOT/.medialib/inbox and a systemd path unit applies it at once), an hourly rescan
#     catches files added by hand, and the first full scan runs in the background.
# Runs before `media` (which mounts the script into the *arr containers) and `medialink`.

module_medialib() {
  cfg MEDIA_ROOT "/srv/media"
  cfg MEDIA_CONFIG_ROOT "/srv/appdata"
  cfg MEDIALIB_DIR "$MEDIA_CONFIG_ROOT/medialib"
  cfg MEDIALIB_PROBE "yes"       # read codecs, resolution and languages with ffprobe (installs ffmpeg)
  cfg MEDIALIB_PORT "8787"
  cfg MEDIALIB_TMDB_KEY ""        # optional: your TMDB key (v3 key or v4 read token) for search, series, franchises
  cfg MEDIALIB_TMDB_LANG "en-US"
  cfg MEDIALIB_JELLYSEERR "yes"   # with Jellyseerr installed: its requests on the list, yours as its requests
  cfg MEDIALIB_QUALITY ""         # quality profile by name for titles added straight to Radarr/Sonarr (default: the first)
  cfg MEDIALIB_UNAVAILABLE_DAYS "30"
  cfg MEDIALIB_NOTIFY "yes"       # a message (notify module: ntfy, Telegram, e-mail) when a wanted title arrives
  [[ "$MEDIALIB_NOTIFY" =~ ^(yes|no)$ ]] || die "MEDIALIB_NOTIFY must be yes or no"
  [[ "$MEDIALIB_JELLYSEERR" =~ ^(yes|no)$ ]] || die "MEDIALIB_JELLYSEERR must be yes or no"
  [[ "$MEDIALIB_UNAVAILABLE_DAYS" =~ ^[0-9]+$ ]] || die "MEDIALIB_UNAVAILABLE_DAYS must be a number of days"
  [[ -z "$MEDIALIB_TMDB_KEY" || "$MEDIALIB_TMDB_KEY" =~ ^[A-Za-z0-9._-]+$ ]] || die "MEDIALIB_TMDB_KEY does not look like a TMDB key"
  local R="${MEDIALIB_ROOT:-}" etc="${MEDIALIB_ROOT:-}/etc/serverforge/medialib" sd="${MEDIALIB_ROOT:-}/etc/systemd/system"
  local inbox="$MEDIA_ROOT/.medialib/inbox"
  [[ "$MEDIALIB_PORT" =~ ^[0-9]+$ ]] || die "MEDIALIB_PORT must be a number"

  local pkgs=(python3)
  is_true "$MEDIALIB_PROBE" && pkgs+=(ffmpeg)
  pkg_install "${pkgs[@]}" || warn "could not install ${pkgs[*]}"

  local code_changed=0   # the API server keeps the old code in memory until it restarts
  write_file "$R/usr/local/bin/medialib" 0755 <"$FORGE_DIR/medialib/medialib"
  [[ "$FILE_CHANGED" -eq 1 ]] && code_changed=1
  run install -d -m 0755 "$R/usr/local/lib/medialib"
  write_file "$R/usr/local/lib/medialib/catalog.py" 0644 <"$FORGE_DIR/medialib/catalog.py"
  [[ "$FILE_CHANGED" -eq 1 ]] && code_changed=1
  # root-only: it can hold your TMDB key
  write_file "$etc/medialib.env" 0600 <<EOF
# managed by serverforge (medialib): rewritten on every run
MEDIA_ROOT=$(printf '%q' "$MEDIA_ROOT")
MEDIALIB_DB=$(printf '%q' "$MEDIALIB_DIR/library.db")
MEDIALIB_INBOX=$(printf '%q' "$inbox")
MEDIALIB_PROBE=$(is_true "$MEDIALIB_PROBE" && echo yes || echo no)
MEDIALIB_PORT=$MEDIALIB_PORT
MEDIA_CONFIG_ROOT=$(printf '%q' "${MEDIA_CONFIG_ROOT:-/srv/appdata}")
MEDIALIB_TMDB_KEY=$(printf '%q' "$MEDIALIB_TMDB_KEY")
MEDIALIB_TMDB_LANG=$(printf '%q' "$MEDIALIB_TMDB_LANG")
MEDIALIB_JELLYSEERR=$MEDIALIB_JELLYSEERR
MEDIALIB_NOTIFY=$MEDIALIB_NOTIFY
MEDIALIB_QUALITY=$(printf '%q' "$MEDIALIB_QUALITY")
MEDIALIB_UNAVAILABLE_DAYS=$MEDIALIB_UNAVAILABLE_DAYS
EOF
  [[ "$FILE_CHANGED" -eq 1 ]] && code_changed=1   # the API reads its settings at start

  # the inbox: written by the *arr apps (they run as the media user), read by root
  local uid gid
  uid="${MEDIA_PUID:-$(id -u "$ADMIN_USER" 2>/dev/null || echo 1000)}"
  gid="${MEDIA_PGID:-$(id -g "$ADMIN_USER" 2>/dev/null || echo 1000)}"
  run install -d -m 0755 "$MEDIALIB_DIR"
  run install -d -m 0770 -o "$uid" -g "$gid" "$MEDIA_ROOT/.medialib" "$inbox"

  # the Custom Script the *arr apps run (mounted as /medialib-hook.sh by the media module)
  write_file "$MEDIALIB_DIR/hook.sh" 0755 <<'EOF'
#!/bin/sh
# managed by serverforge (medialib): Sonarr/Radarr/Lidarr "Custom Script" connection.
# Drops the event (the app's environment variables) in the inbox; medialib applies it on the host.
d=/data/.medialib/inbox
[ -d "$d" ] || exit 0
t="$(mktemp "$d/.ev.XXXXXX")" || exit 0
env | grep -E '^(sonarr|radarr|lidarr)_' >"$t"
mv "$t" "$d/$(date +%s)-${t##*.ev.}.env"
exit 0
EOF

  # ---- systemd: apply events as they arrive, rescan hourly, serve the API
  local changed=$code_changed
  write_file "$sd/medialib-ingest.service" 0644 <<EOF
# managed by serverforge (medialib)
[Unit]
Description=medialib: apply the events the *arr apps dropped in the inbox

[Service]
Type=oneshot
ExecStart=/usr/local/bin/medialib ingest
Nice=10
EOF
  [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
  write_file "$sd/medialib-ingest.path" 0644 <<EOF
# managed by serverforge (medialib)
[Unit]
Description=medialib: watch the inbox

[Path]
DirectoryNotEmpty=$inbox
Unit=medialib-ingest.service

[Install]
WantedBy=paths.target
EOF
  [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
  write_file "$sd/medialib-scan.service" 0644 <<'EOF'
# managed by serverforge (medialib)
[Unit]
Description=medialib: scan the library (new, changed and removed files)

[Service]
Type=oneshot
ExecStart=/usr/local/bin/medialib scan
Nice=15
IOSchedulingClass=idle
EOF
  [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
  write_file "$sd/medialib-scan.timer" 0644 <<'EOF'
# managed by serverforge (medialib)
[Unit]
Description=medialib: hourly rescan (files added by hand)

[Timer]
OnCalendar=hourly
RandomizedDelaySec=5min
Persistent=true

[Install]
WantedBy=timers.target
EOF
  [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
  # the wanted list: hand new titles to Radarr/Sonarr/Lidarr, tick off what arrived
  write_file "$sd/medialib-sync.service" 0644 <<'EOF'
# managed by serverforge (medialib)
[Unit]
Description=medialib: hand the wanted list to Radarr/Sonarr/Lidarr

[Service]
Type=oneshot
ExecStart=/usr/local/bin/medialib sync
EOF
  [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
  write_file "$sd/medialib-sync.timer" 0644 <<'EOF'
# managed by serverforge (medialib)
[Unit]
Description=medialib: the wanted list every 15 minutes

[Timer]
OnBootSec=5min
OnUnitActiveSec=15min

[Install]
WantedBy=timers.target
EOF
  [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
  write_file "$sd/medialib-api.service" 0644 <<EOF
# managed by serverforge (medialib)
[Unit]
Description=medialib: JSON API on 127.0.0.1:$MEDIALIB_PORT (the catalog; the wanted list)
After=network.target

[Service]
ExecStart=/usr/local/bin/medialib serve --port $MEDIALIB_PORT
Restart=on-failure
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ReadWritePaths=$MEDIALIB_DIR

[Install]
WantedBy=multi-user.target
EOF
  [[ "$FILE_CHANGED" -eq 1 ]] && changed=1
  if have systemctl; then
    [[ $changed -eq 1 ]] && run systemctl daemon-reload
    run systemctl enable --now --quiet medialib-ingest.path medialib-scan.timer medialib-sync.timer medialib-api.service
    [[ $changed -eq 1 ]] && run systemctl restart medialib-api.service
    if [[ ! -f "$MEDIALIB_DIR/library.db" ]]; then
      log "first full scan of $MEDIA_ROOT started in the background (see: journalctl -u medialib-scan)"
      run systemctl start --no-block medialib-scan.service
    fi
  fi
  backup_paths medialib "$MEDIALIB_DIR"
  return 0
}
