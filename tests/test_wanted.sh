#!/usr/bin/env bash
# medialib's wanted list against the mock *arr apps: a title with its year goes to Radarr (the right
# one of two "Dune"s) with search on; without a year it is "not found" with the candidates (never a
# guess); by id works; a show goes to Sonarr, an album to Lidarr; nothing is added twice; the entry is
# ticked off when the file arrives (an *arr import event); the API takes JSON only.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'kill "${MOCK_PID:-0}" "${API_PID:-0}" 2>/dev/null || true; rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
python3 "$HERE/tests/mock_media.py" "$T/state.json" >"$T/mock.log" 2>&1 & MOCK_PID=$!
for _ in $(seq 1 50); do grep -q "mock ready" "$T/mock.log" 2>/dev/null && break; sleep 0.1; done
st() { jq -r "$1" "$T/state.json"; }
for a in radarr:17878:radarrkey:/api/v3:/data/movies sonarr:18989:sonarrkey:/api/v3:/data/tv lidarr:18686:lidarrkey:/api/v1:/data/music; do
  IFS=: read -r _app port key base root <<<"$a"
  curl -fs -o /dev/null -H "X-Api-Key: $key" -H 'Content-Type: application/json' -d "{\"path\":\"$root\"}" "http://127.0.0.1:$port$base/rootfolder"
done
export MEDIA_ROOT="$T/media" MEDIALIB_DB="$T/library.db" MEDIALIB_INBOX="$T/inbox" MEDIALIB_PROBE=no MEDIALIB_ENV="$T/none.env" MEDIA_CONFIG_ROOT="$T/appdata"
export MEDIALIB_RADARR_URL=http://127.0.0.1:17878 MEDIALIB_SONARR_URL=http://127.0.0.1:18989 MEDIALIB_LIDARR_URL=http://127.0.0.1:18686
export MEDIALIB_SONARR_KEY=sonarrkey MEDIALIB_LIDARR_KEY=lidarrkey
mkdir -p "$T/appdata/radarr" "$T/media/movies/Dune (2021)" "$T/inbox"
printf '<Config>\n  <ApiKey>radarrkey</ApiKey>\n</Config>\n' >"$T/appdata/radarr/config.xml"   # Radarr's key read from its own config.xml
ML="$HERE/medialib/medialib"

python3 "$ML" want Dune --year 2021 >"$T/w1" 2>&1 || bad "want failed: $(cat "$T/w1")"
[[ "$(st '.radarr.movie | length')" == 1 ]] && [[ "$(st '.radarr.movie[0] | "\(.tmdbId) \(.qualityProfileId) \(.rootFolderPath) \(.monitored) \(.addOptions.searchForMovie)"')" == "438631 4 /data/movies true true" ]] \
  && ok "Dune (2021) added to Radarr: the right film, a quality profile, the movies folder, searching" || bad "radarr: $(st '.radarr.movie')"
grep -q "radarr is searching for Dune (2021)" "$T/w1" && ok "says what happened" || bad "message: $(cat "$T/w1")"

python3 "$ML" want Dune >"$T/w2" 2>&1
grep -q "not found" "$T/w2" && grep -q "Dune (2021); Dune (1984)" "$T/w2" && [[ "$(st '.radarr.movie | length')" == 1 ]] \
  && ok "Dune without a year: not added (two films), the candidates listed" || bad "ambiguous: $(cat "$T/w2")"
python3 "$ML" want tmdb:841 >/dev/null 2>&1
[[ "$(st '[.radarr.movie[].tmdbId] | sort')" == "$(jq -c -n '[841, 438631]' | jq .)" ]] && ok "by id (tmdb:841): the 1984 one" || bad "by id: $(st '[.radarr.movie[].tmdbId]')"

python3 "$ML" want Severance --kind show >/dev/null 2>&1
[[ "$(st '.sonarr.series[0] | "\(.tvdbId) \(.seasonFolder) \(.addOptions.searchForMissingEpisodes) \(.rootFolderPath)"')" == "371980 true true /data/tv" ]] && ok "a show goes to Sonarr, all episodes searched" || bad "sonarr: $(st '.sonarr.series')"
python3 "$ML" want "OK Computer" --kind album --artist Radiohead >/dev/null 2>&1
[[ "$(st '.lidarr.album[0] | "\(.foreignAlbumId) \(.artist.metadataProfileId) \(.artist.qualityProfileId) \(.addOptions.searchForNewAlbum)"')" == "0b6b4ba0-d36f-47bd-b4ea-6a5b91842d29 2 1 true" ]] && ok "an album goes to Lidarr with its artist" || bad "lidarr: $(st '.lidarr.album')"
set +e; python3 "$ML" want "OK Computer" --kind album >/dev/null 2>&1; rc=$?; set -e
[[ $rc -eq 2 ]] && ok "an album without its artist: refused" || bad "album without artist accepted"

python3 "$ML" want Dune --year 2021 >/dev/null 2>&1
python3 "$ML" sync >/dev/null 2>&1
[[ "$(st '.radarr.movie | length')" == 2 ]] && ok "nothing added twice (same entry, or already in Radarr)" || bad "duplicate: $(st '.radarr.movie | length')"

# the file arrives: Radarr's import event (Custom Script) lands in the inbox
echo x >"$T/media/movies/Dune (2021)/Dune (2021).mkv"
printf 'radarr_eventtype=Download\nradarr_movie_tmdbid=438631\nradarr_moviefile_path=/data/movies/Dune (2021)/Dune (2021).mkv\n' >"$T/inbox/1-a.env"
printf '#!/bin/sh\nprintf "%%s|" "$@" >>"%s/notify.log"; echo >>"%s/notify.log"\n' "$T" "$T" >"$T/sf-notify"; chmod +x "$T/sf-notify"
MEDIALIB_NOTIFY_CMD="$T/sf-notify" python3 "$ML" ingest >"$T/ing" 2>&1
python3 "$ML" wanted --json >"$T/list.json"
grep -qx -- '-t|Arrived|-T|movie_camera|Dune (2021) is in the library.|' "$T/notify.log" && [[ "$(wc -l <"$T/notify.log")" == 1 ]] && ok "a message when a wanted title arrives (sf-notify)" || bad "arrival message: $(cat "$T/notify.log" 2>&1)"
MEDIALIB_NOTIFY_CMD="$T/sf-notify" python3 "$ML" sync >/dev/null 2>&1; [[ "$(wc -l <"$T/notify.log")" == 1 ]] && ok "and only once" || bad "arrival message repeated"
: >"$T/notify.log"
MEDIALIB_NOTIFY_CMD="$T/sf-notify" python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import catalog
catalog.notify_arrivals([{"title": "Iron Man", "year": 2008, "requested_by": "maria"}, {"query": "Sintel"}])' "$HERE/medialib"
[[ "$(cat "$T/notify.log")" == "-t|2 titles arrived|-T|movie_camera|- Iron Man (2008) (asked by maria)
- Sintel|" ]] && ok "several at once: one message, who asked" || bad "batched message: $(cat "$T/notify.log")"
: >"$T/notify.log"
MEDIALIB_NOTIFY=no MEDIALIB_NOTIFY_CMD="$T/sf-notify" python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import catalog; catalog.notify_arrivals([{"title": "X"}])' "$HERE/medialib"
[[ ! -s "$T/notify.log" ]] && ok "MEDIALIB_NOTIFY=no: quiet" || bad "MEDIALIB_NOTIFY=no ignored"
[[ "$(jq -r '.[] | select(.tmdb == "438631") | .status' "$T/list.json")" == have ]] && grep -q "Dune: have" "$T/ing" && ok "ticked off when the file arrives" || bad "not ticked: $(jq -c '.[] | {query, status, tmdb}' "$T/list.json") $(cat "$T/ing")"
python3 "$ML" wanted >"$T/list.txt"; grep -q "not found" "$T/list.txt" && grep -q " wanted " "$T/list.txt" && ok "wanted: the list with each status" || bad "list: $(cat "$T/list.txt")"
id="$(jq -r '.[] | select(.status == "not found") | .id' "$T/list.json" | head -1)"
python3 "$ML" unwant "$id" >/dev/null && [[ "$(python3 "$ML" wanted --json | jq --arg i "$id" '[.[] | select(.id == ($i | tonumber))] | length')" == 0 ]] && ok "unwant takes it off" || bad "unwant"

echo "== the API"
PORT="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')"
python3 "$ML" serve --port "$PORT" >"$T/api.log" 2>&1 & API_PID=$!
for _ in $(seq 1 50); do curl -fs "http://127.0.0.1:$PORT/api/stats" >/dev/null 2>&1 && break; sleep 0.1; done
r="$(curl -s -H 'Content-Type: application/json' -d '{"query":"Dune: Part Two","year":2024}' "http://127.0.0.1:$PORT/api/wanted")"
jq -e '.wanted.status == "added" and .wanted.tmdb == "693134"' <<<"$r" >/dev/null && ok "POST /api/wanted adds and hands it over" || bad "api: $r"
code="$(curl -s -o /dev/null -w '%{http_code}' -d 'query=Evil' "http://127.0.0.1:$PORT/api/wanted")"
[[ "$code" == 415 ]] && ok "a form post (what another web page could send) is refused" || bad "form post: $code"
[[ "$(curl -s "http://127.0.0.1:$PORT/api/wanted" | jq 'length')" -ge 4 ]] && ok "GET /api/wanted lists it" || bad "api list"

echo "== importing a watchlist"
parsed="$(python3 - "$HERE/medialib" <<'EOP'
import json, sys
sys.path.insert(0, sys.argv[1]); import catalog
imdb = "Const,Your Rating,Date Rated,Title,URL,Title Type,IMDb Rating,Runtime (mins),Year\ntt1160419,,,Dune,https://x,movie,8,155,2021\ntt11280740,,,Severance,https://x,tvSeries,8.7,55,2022\n"
lbx = "\ufeffDate,Name,Year,Letterboxd URI\n2024-01-02,Past Lives,2023,https://boxd.it/x\n"
trakt = json.dumps([{"type": "movie", "movie": {"title": "Arrival", "year": 2016, "ids": {"tmdb": 329865}}}, {"type": "show", "show": {"title": "Dark", "year": 2017, "ids": {"tmdb": 70523}}}])
plain = "# my list\nBlade Runner 2049 (2017)\n- Heat\n\n"
out = [[(r["query"], r["year"], r["kind"]) for r in catalog.parse_list(t)] for t in (imdb, lbx, trakt, plain)]
print(json.dumps(out))
EOP
)"
[[ "$parsed" == '[[["Dune", 2021, "movie"], ["Severance", 2022, "show"]], [["Past Lives", 2023, "movie"]], [["tmdb:329865", 2016, "movie"], ["tmdb:70523", 2017, "show"]], [["Blade Runner 2049", 2017, "movie"], ["Heat", null, "movie"]]]' ]] \
  && ok "lists read: IMDb CSV (shows by Title Type), Letterboxd CSV, Trakt JSON (by TMDB id), plain lines" || bad "parse_list: $parsed"
printf 'Blade Runner 2049 (2017)\nHeat (1995)\n' >"$T/list.txt"
o1="$(python3 "$ML" import "$T/list.txt")"; o2="$(python3 "$ML" import "$T/list.txt")"
[[ "$o1" == "2 read, 2 added, 0 already listed" && "$o2" == "2 read, 0 added, 2 already listed" ]] \
  && [[ "$(python3 "$ML" wanted --json | jq -r '[.[] | select(.query == "Heat") | .status] | join(",")')" == pending ]] && ok "medialib import: on the list (handed over at the next sync), never twice" || bad "import cli: $o1 / $o2"
r="$(curl -s -H 'Content-Type: application/json' -d '{"text":"Arrival (2016)","by":"maria"}' "http://127.0.0.1:$PORT/api/import")"
[[ "$(jq -r '"\(.read) \(.listed)"' <<<"$r")" == "1 1" && "$(python3 "$ML" wanted --json | jq -r '.[] | select(.query == "Arrival") | .requested_by')" == maria ]] && ok "POST /api/import: who asked recorded" || bad "api import: $r"
[[ "$(curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d '{"text":"   "}' "http://127.0.0.1:$PORT/api/import")" == 400 ]] && ok "an empty list: 400, says what it reads" || bad "empty import"

[[ $fail -eq 0 ]] && echo "WANTED TESTS PASSED" || { echo "WANTED TESTS FAILED"; exit 1; }
