#!/usr/bin/env bash
# medialib's catalog with Jellyseerr (mock): its requests come onto the list (not the declined ones);
# movies and shows you want become Jellyseerr requests (once); "known" titles are not requested until
# you say so; the rest of a film series you own is filled in as known; related shows the series with
# what you have; a franchise (MCU) lists films and shows in release order and requests the ones you
# pick; the API does the same; TMDB with a key works as the source too.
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
export MEDIA_ROOT="$T/media" MEDIALIB_DB="$T/library.db" MEDIALIB_INBOX="$T/inbox" MEDIALIB_PROBE=no MEDIALIB_ENV="$T/none.env" MEDIA_CONFIG_ROOT="$T/appdata"
export MEDIALIB_RADARR_URL=http://127.0.0.1:17878 MEDIALIB_SONARR_URL=http://127.0.0.1:18989 MEDIALIB_RADARR_KEY=radarrkey MEDIALIB_SONARR_KEY=sonarrkey
export MEDIALIB_JELLYSEERR_URL=http://127.0.0.1:15055 MEDIALIB_COLLECTIONS=no
mkdir -p "$T/appdata/jellyseerr" "$T/media/movies/Dune (2021)" "$T/inbox"
echo '{"main": {"apiKey": "seerrkey"}}' >"$T/appdata/jellyseerr/settings.json"   # Jellyseerr's key read from its own settings
ML="$HERE/medialib/medialib"
reqs() { st '[.seerr.requests[] | select(.requestedBy.displayName == "serverforge") | "\(.type):\(.media.tmdbId)"] | join(" ")'; }

echo "== Jellyseerr -> the catalog"
python3 "$ML" sync >"$T/s1" 2>&1
python3 "$ML" titles --json >"$T/t1.json"
jq -e '[.[] | select(.tmdb == "1726")][0] | .status == "added" and .source == "jellyseerr" and .requested_by == "maria" and .title == "Iron Man"' "$T/t1.json" >/dev/null \
  && ok "maria's request in Jellyseerr is on the list (who asked, the title from Jellyseerr)" || bad "pull: $(cat "$T/t1.json")"
! jq -e '.[] | select(.tmdb == "1724")' "$T/t1.json" >/dev/null && ok "a declined request is not" || bad "declined request listed"

echo "== the catalog -> Jellyseerr"
python3 "$ML" want Dune --year 2021 >"$T/w1" 2>&1
python3 "$ML" want Severance --kind show >/dev/null 2>&1
[[ "$(reqs)" == "movie:438631 tv:95396" ]] && grep -q "requested in Jellyseerr" "$T/w1" && ok "movie and show requested in Jellyseerr (not Radarr/Sonarr directly)" || bad "requests: $(reqs) / $(cat "$T/w1")"
[[ "$(st '[.seerr.requests[] | select(.type == "tv")][0].body.seasons | join(",")')" == "1,2" ]] && ok "the show with all its seasons (no specials)" || bad "seasons: $(st '.seerr.requests')"
[[ "$(st '.radarr.movie // [] | length')" == 0 ]] && ok "nothing sent to Radarr behind Jellyseerr's back" || bad "radarr got it too"
python3 "$ML" want tmdb:438631 >/dev/null 2>&1; [[ "$(reqs)" == "movie:438631 tv:95396" ]] && ok "wanted again: not requested twice" || bad "requested twice: $(reqs)"
[[ "$(python3 "$ML" titles --json | jq '[.[] | select(.tmdb == "438631" or .tmdb == "95396")] | length')" == 2 ]] && ok "one entry per title (the lookup fills in the entry, adds none)" || bad "duplicates: $(python3 "$ML" titles --json | jq -c '.[] | {id, query, tmdb}')"

echo "== known: recorded, not downloaded"
python3 "$ML" know "Dune: Part Three" >"$T/k1" 2>&1 || bad "know failed: $(cat "$T/k1")"
python3 "$ML" sync >/dev/null 2>&1
id3="$(python3 "$ML" titles --json | jq -r '.[] | select(.tmdb == "1170608") | .id')"
[[ -n "$id3" && "$(python3 "$ML" titles --status known --json | jq -r '.[0].title')" == "Dune: Part Three" && "$(reqs)" != *1170608* ]] && ok "know: on the catalog as known, nothing requested" || bad "know: $(python3 "$ML" titles --json | jq -c '.[] | {title, status}')"
set +e; python3 "$ML" know Dune >"$T/k2" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -q "which one" "$T/k2" && ok "know an ambiguous title: asks which one" || bad "ambiguous know: $(cat "$T/k2")"
python3 "$ML" want --entry "$id3" >/dev/null 2>&1
[[ "$(reqs)" == *movie:1170608* ]] && ok "want --entry: the known title is requested after all" || bad "promote: $(reqs)"
python3 "$ML" know --entry "$id3" >"$T/k3" 2>&1
grep -q "known" "$T/k3" && [[ "$(python3 "$ML" titles --json | jq -r --arg i "$id3" '.[] | select(.id == ($i | tonumber)) | .note')" == *"remove it in Jellyseerr"* ]] \
  && ok "back to known after it was requested: says where to stop the download" || bad "demote note"

echo "== film series"
echo x >"$T/media/movies/Dune (2021)/Dune (2021).mkv"
printf 'radarr_eventtype=Download\nradarr_movie_tmdbid=438631\nradarr_moviefile_path=/data/movies/Dune (2021)/Dune (2021).mkv\n' >"$T/inbox/1-a.env"
python3 "$ML" ingest >/dev/null 2>&1
python3 "$ML" collections >"$T/c1" 2>&1
python3 "$ML" titles --json >"$T/t2.json"
jq -e '([.[] | select(.tmdb == "693134")][0] | .status == "known" and .collection_name == "Dune Collection") and ([.[] | select(.tmdb == "438631")][0].status == "have")' "$T/t2.json" >/dev/null \
  && grep -q "Dune: Part Two (2024): known (Dune Collection)" "$T/c1" && ok "the rest of the series you own: known (and Dune itself: have it)" || bad "collections: $(jq -c '.[] | {title, status, collection_name}' "$T/t2.json")"
python3 "$ML" related Dune >"$T/r1" 2>&1
grep -q "Dune Collection" "$T/r1" && grep -q "\[have it .*\] Dune (2021)" "$T/r1" && grep -q "\[known .*\] Dune: Part Two (2024)" "$T/r1" && grep -q "\] Dune: Part Three (2026)" "$T/r1" \
  && [[ "$(grep -n 'Part Two' "$T/r1" | cut -d: -f1)" -lt "$(grep -n 'Part Three' "$T/r1" | cut -d: -f1)" ]] && ok "related: the series in order, with what you have" || bad "related: $(cat "$T/r1")"

echo "== a franchise"
python3 "$ML" franchise MCU >"$T/f1" 2>&1
grep -q "marvel cinematic universe (mcu)  (keyword:180547)" "$T/f1" && ok "MCU found as TMDB's keyword (the whole universe)" || bad "franchise source: $(head -3 "$T/f1")"
[[ "$(grep -E '^ +[0-9]+\.' "$T/f1" | sed 's/.*\] //' | tr '\n' '|')" == "Iron Man (2008)|The Incredible Hulk (2008)|Iron Man 2 (2010)|WandaVision (2021)  show|" ]] && ok "films and shows in release order" || bad "order: $(cat "$T/f1")"
grep -q "\[wanted *\] Iron Man (2008)" "$T/f1" && ok "Iron Man shown as wanted (maria asked for it)" || bad "status in franchise: $(cat "$T/f1")"
python3 "$ML" franchise MCU --source keyword:180547 --want missing >"$T/f2" 2>&1
[[ "$(reqs)" == *movie:1724* && "$(reqs)" == *movie:10138* && "$(reqs)" == *tv:85271* ]] && [[ "$(st '[.seerr.requests[] | select(.media.tmdbId == 1726)] | length')" == 1 ]] \
  && ok "--want missing: the ones you neither have nor wanted are requested (Iron Man not again)" || bad "franchise want: $(reqs)"

echo "== the API"
PORT="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')"
python3 "$ML" serve --port "$PORT" >"$T/api.log" 2>&1 & API_PID=$!
for _ in $(seq 1 50); do curl -fs "http://127.0.0.1:$PORT/api/stats" >/dev/null 2>&1 && break; sleep 0.1; done
A="http://127.0.0.1:$PORT/api"
jq -e '.source == "keyword:180547" and (.items | length == 4)' <<<"$(curl -s "$A/franchise?q=MCU")" >/dev/null && ok "GET /api/franchise" || bad "api franchise"
jq -e '.collection == "Dune Collection" and (.items[0].status == "have")' <<<"$(curl -s "$A/related?q=Dune")" >/dev/null && ok "GET /api/related" || bad "api related: $(curl -s "$A/related?q=Dune")"
r="$(curl -s -H 'Content-Type: application/json' -d '{"query":"Dune","year":1984,"status":"known"}' "$A/titles")"
jq -e '.wanted.status == "known" and .wanted.tmdb == "841"' <<<"$r" >/dev/null && ok "POST /api/titles status known" || bad "api know: $r"
id="$(jq -r '.wanted.id' <<<"$r")"
jq -e '.title.status == "pending" or .title.status == "added"' <<<"$(curl -s -H 'Content-Type: application/json' -d '{"status":"wanted"}' "$A/titles/$id")" >/dev/null && [[ "$(reqs)" == *movie:841* ]] && ok "POST /api/titles/<id> wanted: requested" || bad "api promote"
curl -s -H 'Content-Type: application/json' -d '{}' "$A/titles/$id/forget" >/dev/null; [[ "$(curl -s "$A/titles" | jq --arg i "$id" '[.[] | select(.id == ($i | tonumber))] | length')" == 0 ]] && ok "forget" || bad "forget"
jq -e '.wanted | length == 1' <<<"$(curl -s -H 'Content-Type: application/json' -d '{"items":[{"kind":"movie","tmdb":"693134","title":"Dune: Part Two","year":2024}]}' "$A/franchise")" >/dev/null && [[ "$(reqs)" == *movie:693134* ]] \
  && ok "POST /api/franchise: picked titles requested" || bad "api franchise want"
[[ "$(curl -s -o /dev/null -w '%{http_code}' -d 'items=x' "$A/franchise")" == 415 ]] && ok "form posts refused" || bad "form post"
kill "$API_PID" 2>/dev/null || true

echo "== TMDB with your key as the source"
r="$(MEDIALIB_TMDB_KEY=v3key MEDIALIB_TMDB_URL=http://127.0.0.1:13333/3 python3 "$ML" lookup Dune --json)"
jq -e '.[0].want == "tmdb:438631" and (.[0].poster | startswith("https://image.tmdb.org/t/p/w185/")) and .[0].status == "have"' <<<"$r" >/dev/null && ok "lookup through TMDB: ids, posters, have it" || bad "tmdb lookup: $r"
[[ $fail -eq 0 ]] && echo "CATALOG TESTS PASSED" || { echo "CATALOG TESTS FAILED"; exit 1; }
