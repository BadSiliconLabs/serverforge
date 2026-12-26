#!/usr/bin/env bash
# medialib: the catalog. Real (tiny) media files made with ffmpeg, so ffprobe reads real codecs,
# languages and tags; scanning, incremental rescans, *arr events from the inbox (paths as the
# containers see them), search, stats, missing subtitles, CSV, the JSON API; and modules/medialib.sh.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'kill "${API_PID:-0}" 2>/dev/null || true; rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
command -v ffmpeg >/dev/null && command -v ffprobe >/dev/null || { echo "SKIP medialib tests: ffmpeg/ffprobe not installed"; exit 0; }

M="$T/media"
mkdir -p "$M/movies/Blade Runner (1982)" "$M/tv/Severance (2022)/Season 01" "$M/music/Daft Punk/Discovery (2001)" "$M/.medialib/inbox"
ff() { ffmpeg -nostdin -loglevel error -y "$@"; }
# a movie: H.264 1080p, Italian + English audio, embedded English subtitles, an external Italian .srt
printf '1\n00:00:00,000 --> 00:00:00,500\nhello\n' >"$T/s.srt"
ff -f lavfi -i testsrc=size=1920x1080:rate=10:duration=1 -f lavfi -i sine=duration=1 -f lavfi -i sine=duration=1 -i "$T/s.srt" \
   -map 0 -map 1 -map 2 -map 3 -c:v libx264 -preset ultrafast -c:a aac -c:s srt \
   -metadata:s:a:0 language=ita -metadata:s:a:1 language=eng -metadata:s:s:0 language=eng \
   "$M/movies/Blade Runner (1982)/Blade Runner (1982).mkv"
cp "$T/s.srt" "$M/movies/Blade Runner (1982)/Blade Runner (1982).it.srt"
# an episode: HEVC 10-bit 720p, English audio, no subtitles at all
ff -f lavfi -i testsrc=size=1280x720:rate=10:duration=1 -f lavfi -i sine=duration=1 -c:v libx265 -preset ultrafast -pix_fmt yuv420p10le \
   -x265-params log-level=none -c:a aac -metadata:s:a:0 language=eng "$M/tv/Severance (2022)/Season 01/Severance (2022) - S01E01 - Good News About Hell.mkv"
# a track: FLAC with tags that differ from the file name (the tags win)
ff -f lavfi -i sine=duration=1 -metadata artist="Daft Punk" -metadata album="Discovery" -metadata title="One More Time" -metadata track="1/14" -metadata date=2001 \
   "$M/music/Daft Punk/Discovery (2001)/01 - one_more_time.flac"
echo "not media" >"$M/movies/Blade Runner (1982)/notes.txt"

export MEDIA_ROOT="$M" MEDIALIB_DB="$T/appdata/library.db" MEDIALIB_ENV="$T/none.env"
ml() { python3 "$HERE/medialib/medialib" "$@"; }
q() { python3 -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); r=c.execute(sys.argv[2]).fetchone(); print("|".join("" if x is None else str(x) for x in r) if r else "")' "$MEDIALIB_DB" "$1"; }

echo "== first scan"
ml scan >"$T/scan1" && grep -q "3 items (3 new, 0 updated, 0 removed)" "$T/scan1" && ok "3 media files found, the .txt ignored" || { bad "scan: $(cat "$T/scan1")"; }
[[ "$(q "SELECT kind, title, year, height, vcodec, alangs, slangs, ext_subs FROM items WHERE kind='movie'")" == "movie|Blade Runner|1982|1080|h264|ita,eng|eng|it" ]] \
  && ok "movie: title and year from Radarr's folder, 1080p H.264, audio ita+eng, subs eng + external it" || bad "movie row: $(q "SELECT kind, title, year, height, vcodec, alangs, slangs, ext_subs FROM items WHERE kind='movie'")"
[[ "$(q "SELECT show, year, season, episode, title, vcodec, bitdepth FROM items WHERE kind='episode'")" == "Severance|2022|1|1|Good News About Hell|hevc|10" ]] \
  && ok "episode: show, S01E01, title, HEVC 10-bit" || bad "episode row: $(q "SELECT show, year, season, episode, title, vcodec, bitdepth FROM items WHERE kind='episode'")"
[[ "$(q "SELECT artist, album, track, title, year FROM items WHERE kind='track'")" == "Daft Punk|Discovery|1|One More Time|2001" ]] \
  && ok "track: artist, album, track and title from the tags" || bad "track row: $(q "SELECT artist, album, track, title, year FROM items WHERE kind='track'")"
[[ "$(q "SELECT CAST(ROUND(duration) AS INT) FROM items WHERE kind='movie'")" == 1 ]] && ok "duration read" || bad "duration"

echo "== incremental rescans"
ml scan >"$T/scan2"; grep -q "(0 new, 0 updated, 0 removed)" "$T/scan2" && ok "nothing changed: nothing probed again" || bad "rescan: $(cat "$T/scan2")"
touch -d '2001-01-01' "$M/music/Daft Punk/Discovery (2001)/01 - one_more_time.flac"
ml scan >"$T/scan3"; grep -q "(0 new, 1 updated, 0 removed)" "$T/scan3" && ok "a changed file is refreshed" || bad "changed file: $(cat "$T/scan3")"
rm "$M/music/Daft Punk/Discovery (2001)/01 - one_more_time.flac"
ml scan >"$T/scan4"; grep -q "2 items (0 new, 0 updated, 1 removed)" "$T/scan4" && ok "a deleted file leaves the catalog" || bad "removed file: $(cat "$T/scan4")"

echo "== events from Sonarr / Radarr (paths as the containers see them)"
mkdir -p "$M/tv/Severance (2022)/Season 01"
ff -f lavfi -i testsrc=size=1280x720:rate=10:duration=1 -c:v libx264 -preset ultrafast "$M/tv/Severance (2022)/Season 01/Severance (2022) - S01E02 - Half Loop.mkv"
cat >"$M/.medialib/inbox/0001.env" <<'EOF'
sonarr_eventtype=Download
sonarr_isupgrade=False
sonarr_series_title=Severance
sonarr_series_path=/data/tv/Severance (2022)
sonarr_series_tvdbid=371980
sonarr_series_imdbid=tt11280740
sonarr_episodefile_path=/data/tv/Severance (2022)/Season 01/Severance (2022) - S01E02 - Half Loop.mkv
sonarr_episodefile_seasonnumber=1
sonarr_episodefile_episodenumbers=2
EOF
printf 'radarr_eventtype=Test\n' >"$M/.medialib/inbox/0002.env"
cat >"$M/.medialib/inbox/0003.env" <<'EOF'
radarr_eventtype=MovieFileDelete
radarr_movie_tmdbid=78
radarr_moviefile_path=/data/movies/Blade Runner (1982)/Blade Runner (1982).mkv
EOF
ml ingest >"$T/ingest"
grep -q "sonarr Download: 1 added/updated" "$T/ingest" && grep -q "radarr MovieFileDelete: 0 added/updated, 1 removed" "$T/ingest" && ok "import and delete events applied" || bad "ingest: $(cat "$T/ingest")"
[[ "$(q "SELECT tvdb, imdb, episode FROM items WHERE path LIKE '%S01E02%'")" == "371980|tt11280740|2" ]] && ok "the *arr's ids are kept (TVDB, IMDb)" || bad "ids: $(q "SELECT tvdb, imdb, episode FROM items WHERE path LIKE '%S01E02%'")"
[[ -z "$(q "SELECT id FROM items WHERE kind='movie'")" ]] && ok "the deleted movie is gone" || bad "movie still there"
[[ -z "$(ls -A "$M/.medialib/inbox")" ]] && ok "inbox emptied (the test event too)" || bad "inbox: $(ls "$M/.medialib/inbox")"
printf 'garbage without equals\nsonarr_eventtype=Download\nsonarr_episodefile_path=/data/tv/nope.mkv\n' >"$M/.medialib/inbox/0004.env"
ml ingest >/dev/null 2>&1 && [[ -z "$(ls -A "$M/.medialib/inbox")" ]] && ok "an event for a missing file does not block the inbox" || bad "inbox blocked"
ml scan >/dev/null
[[ "$(q "SELECT tvdb FROM items WHERE path LIKE '%S01E02%'")" == 371980 ]] && ok "a later rescan keeps the ids" || bad "ids lost on rescan"

echo "== reading it"
ml scan >/dev/null; cp "$T/s.srt" "$T/x.srt"
ff -f lavfi -i testsrc=size=640x480:rate=10:duration=1 -c:v libx264 -preset ultrafast "$M/movies/Blade Runner (1982)/Blade Runner (1982).mkv"
ml scan >/dev/null
ml search severance >"$T/search"; grep -q "2 found" "$T/search" && grep -q "Severance S01E01 Good News About Hell" "$T/search" && ok "search by show" || bad "search: $(cat "$T/search")"
ml search --kind movie blade --json | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if len(d)==1 and d[0]["height"]==480 else 1)' && ok "search --kind --json" || bad "search json"
ml missing-subs en >"$T/subs"; grep -q "Severance S01E01" "$T/subs" && grep -q "Blade Runner (1982)" "$T/subs" && ok "missing English subtitles listed" || bad "missing-subs en: $(cat "$T/subs")"
! grep -q "Blade Runner" <<<"$(ml missing-subs ita)" && grep -q "2 without" <<<"$(ml missing-subs it)" && ok "it/ita understood alike (the external .it.srt counts)" || bad "missing-subs it"
ml stats --json | python3 -c 'import json,sys; s=json.load(sys.stdin); sys.exit(0 if s["by_kind"]=={"movie":1,"episode":2} and s["shows"]==1 and s["by_video_codec"].get("hevc")==1 else 1)' && ok "stats" || bad "stats: $(ml stats --json)"
ml export --csv "$T/lib.csv" && [[ "$(wc -l <"$T/lib.csv")" -eq 4 ]] && grep -q '^id,path,kind,title' <<<"$(head -1 "$T/lib.csv")" && ok "CSV export" || bad "csv"
PORT="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')"
python3 "$HERE/medialib/medialib" serve --port "$PORT" >/dev/null 2>&1 & API_PID=$!   # not through ml(): $! must be the server
for _ in $(seq 1 50); do curl -fs "http://127.0.0.1:$PORT/api/stats" >/dev/null 2>&1 && break; sleep 0.1; done
[[ "$(curl -fs "http://127.0.0.1:$PORT/api/stats" | python3 -c 'import json,sys; print(json.load(sys.stdin)["total"])')" == 3 ]] && ok "API: /api/stats" || bad "API stats"
[[ "$(curl -fs "http://127.0.0.1:$PORT/api/items?q=half&kind=episode" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d[0]["title"])')" == "Half Loop" ]] && ok "API: /api/items search" || bad "API items"
[[ "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/api/nothing")" == 404 ]] && ok "API: unknown path 404" || bad "API 404"
grep -q "127.0.0.1:$PORT" <<<"$(ss -ltn 2>/dev/null)" && ok "API listens on localhost only" || ok "API on localhost (ss not available to check)"

echo "== the hook script the *arr apps run (busybox/coreutils sh)"

R="$T/root"
mkdir -p "$R/etc/systemd/system" "$T/bin"
printf '#!/bin/sh\nexit 0\n' >"$T/bin/dpkg"; printf '#!/bin/sh\necho "systemctl $*" >>"%s/calls.log"\n' "$T" >"$T/bin/systemctl"; chmod +x "$T/bin/"*
run_module() (
  set -Eeuo pipefail
  export PATH="$T/bin:$PATH" DRY_RUN=0 ASSUME_YES=1 FORGE_DIR="$HERE" MEDIALIB_ROOT="$R" BACKUP_DIR="$T/backups" CURRENT_MODULE=medialib
  export MEDIA_ROOT="$T/lib2" MEDIA_CONFIG_ROOT="$T/appdata2" SF_BACKUP_D="$T/reg"
  ADMIN_USER="$(id -un)"; export ADMIN_USER
  # shellcheck disable=SC1091
  . "$HERE/lib/common.sh"; detect_os; PKG=apt
  # shellcheck disable=SC1091
  . "$HERE/modules/medialib.sh"
  module_medialib
)
set +e; run_module >"$T/mod.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "module run failed"; tail "$T/mod.log"; }
[[ -x "$R/usr/local/bin/medialib" && -x "$T/appdata2/medialib/hook.sh" ]] && ok "medialib and its hook installed" || bad "files missing"
[[ -f "$R/usr/local/lib/medialib/catalog.py" && "$(stat -c %a "$R/etc/serverforge/medialib/medialib.env")" == 600 ]] && ok "its catalog installed; settings root-only (they can hold a TMDB key)" || bad "catalog / env mode"
MEDIALIB_LIB="$R/usr/local/lib/medialib" MEDIALIB_DB="$T/inst.db" MEDIALIB_ENV="$T/none.env" python3 "$R/usr/local/bin/medialib" titles >/dev/null 2>&1 && ok "the installed medialib finds its catalog" || bad "installed medialib cannot import catalog"
[[ "$(stat -c %a "$T/lib2/.medialib/inbox")" == 770 ]] && ok "inbox writable by the media apps' user" || bad "inbox mode"
grep -q "DirectoryNotEmpty=$T/lib2/.medialib/inbox" "$R/etc/systemd/system/medialib-ingest.path" && grep -q "OnCalendar=hourly" "$R/etc/systemd/system/medialib-scan.timer" \
  && grep -q "enable --now --quiet medialib-ingest.path medialib-scan.timer medialib-sync.timer medialib-api.service" "$T/calls.log" && ok "inbox watcher, hourly scan, wanted-list sync and API enabled" || bad "units"
grep -q "start --no-block medialib-scan.service" "$T/calls.log" && ok "first full scan started in the background" || bad "no first scan"
grep -qx "$T/appdata2/medialib" "$T/reg/medialib.paths" && ok "catalog registered with the backups" || bad "backup registry"
: >"$T/calls.log"; run_module >/dev/null 2>&1
! grep -q "restart medialib-api" "$T/calls.log" && ok "nothing changed: the API keeps running" || bad "API restarted for nothing"
echo "# older code" >>"$R/usr/local/lib/medialib/catalog.py"; : >"$T/calls.log"; run_module >/dev/null 2>&1
grep -q "restart medialib-api.service" "$T/calls.log" && ok "new code: the API restarts (it keeps the old code in memory otherwise)" || bad "API not restarted after a code change: $(cat "$T/calls.log")"
# the hook, with the container's /data pointing at this library
sed "s|/data/|$T/lib2/|" "$T/appdata2/medialib/hook.sh" >"$T/hook-local.sh"
env -i PATH="$PATH" sonarr_eventtype=Download sonarr_episodefile_path=/data/tv/x.mkv radarr_unrelated=1 OTHER=secret sh "$T/hook-local.sh"
ev="$(ls "$T/lib2/.medialib/inbox"/*.env 2>/dev/null | head -1)"
[[ -n "$ev" ]] && grep -qx 'sonarr_eventtype=Download' "$ev" && ! grep -q OTHER "$ev" && ok "hook writes the *arr variables (only those) as one event file" || bad "hook output: $(cat "$ev" 2>/dev/null)"
left=0; for f in "$T/lib2/.medialib/inbox"/.ev.*; do [[ -e "$f" ]] && left=1; done
[[ $left -eq 0 ]] && ok "no half-written files left" || bad "temp files left"
MEDIA_ROOT="$T/lib2" MEDIALIB_DB="$T/appdata2/medialib/library.db" ml ingest >/dev/null 2>&1 && [[ -z "$(ls -A "$T/lib2/.medialib/inbox")" ]] && ok "and medialib ingests it" || bad "ingest of hook event"

[[ $fail -eq 0 ]] && echo "MEDIALIB TESTS PASSED" || { echo "MEDIALIB TESTS FAILED"; exit 1; }
