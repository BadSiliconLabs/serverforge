#!/usr/bin/env bash
# Runs modules/medialink.sh against tests/mock_media.py, twice, and checks the result.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'kill "${MOCK_PID:-0}" 2>/dev/null || true; rm -rf "$T"' EXIT

mkdir -p "$T/appdata"/{sonarr,radarr,lidarr,prowlarr,sabnzbd} "$T/etc" "$T/bin"
for a in sonarr radarr lidarr prowlarr; do
  printf '<Config>\n  <ApiKey>%skey</ApiKey>\n</Config>\n' "$a" >"$T/appdata/$a/config.xml"
done
printf '[misc]\napi_key = sabkey123\n' >"$T/appdata/sabnzbd/sabnzbd.ini"
mkdir -p "$T/appdata/bazarr/config" && printf 'analytics:\n  enabled: true\nauth:\n  allow_iframe_embedding: false\n  apikey: bazarrkey\n  type: null\n' >"$T/appdata/bazarr/config/config.yaml"
mkdir -p "$T/appdata/medialib" && printf '#!/bin/sh\n' >"$T/appdata/medialib/hook.sh" && chmod +x "$T/appdata/medialib/hook.sh"   # medialib installed

cat >"$T/bin/docker" <<'EOS'
#!/usr/bin/env bash
# only the real call gets an answer: compose project "media", service "qbittorrent"
# (a bare "docker logs qbittorrent" finds no container on a real host)
echo "$*" >>"${0%/bin/docker}/docker.log"
case "$*" in
  "compose -p media logs --no-log-prefix qbittorrent")
    echo "The WebUI administrator password was not set. A temporary password is provided for this session: TEMP123" ;;
  "run --rm -u "*" recyclarr config create -t "*)      # Recyclarr writes its template into /config/configs
    for ((i = 1; i <= $#; i++)); do [[ "${!i}" == -v ]] && { j=$((i + 1)); vol="${!j%%:*}"; }; done
    printf 'sonarr:\n  %s:\n    base_url: Put your URL here\n    api_key: Put your API key here\n    quality_profiles:\n      - trash_id: abc\n' "${*: -1}" >"$vol/configs/${*: -1}.yml" ;;
  *"recyclarr/compose.yaml exec -T recyclarr recyclarr sync") echo "Quality profiles: 1 created" ;;
  "compose -p media exec -T jellystat node -e "*)   # crypto-js's SHA3 inside Jellystat: a fixed stand-in, the password from stdin
    pw="$(cat)"; [[ -n "$pw" ]] && printf '%0128d' 7 ;;
  logs*) echo "Error response from daemon: No such container: ${*: -1}" >&2; exit 1 ;;
  *) : ;;
esac
EOS
chmod +x "$T/bin/docker"

cat >"$T/etc/usenet.list" <<'EOS'
# name|host|port|ssl|connections|username|password
Eweka|news.eweka.example|563|1|30|usenetuser|p@ss|word"quote
EOS
cat >"$T/etc/indexers.list" <<'EOS'
# type|name|url|flags|apikey-or-fields
newznab|MyNZB|https://api.mynzb.example|flare|NZBKEY123
torznab|TorIdx|https://tor.example/api|-|TORKEY456
public|1337x|-|flare|
definition|privatesite|-||username=me;password=s3cret
EOS

# what the gpu module records for an Intel Iris Xe (Tiger Lake), HuC running
mkdir -p "$T/gpu"
cat >"$T/gpu/gpu.json" <<'EOS'
{"vendor":"intel","model":"Intel Corporation TigerLake-LP GT2 [Iris Xe Graphics]","kernel_driver":"i915",
 "device":"/dev/dri/renderD128","method":"qsv","huc":"running","reboot_pending":false,
 "decode":["mpeg2","h264","vp8","hevc","hevc10","vp9","vp9_10","av1"],
 "encode":["h264","hevc","hevc10","vp9","vp9_10"],"lowpower":["h264","hevc","hevc10","vp9","vp9_10"]}
EOS
python3 "$HERE/tests/mock_media.py" "$T/state.json" >"$T/mock.log" 2>&1 &
MOCK_PID=$!
for _ in $(seq 1 50); do grep -q "mock ready" "$T/mock.log" 2>/dev/null && break; sleep 0.1; done

run_module() {
  (
    set -Eeuo pipefail
    export DRY_RUN=0 ASSUME_YES=1 ML_NONINTERACTIVE=1 ML_SLEEP=0 ML_WAIT=5
    export ML_DIR="$T/etc" ML_DOCKER="$T/bin/docker" GPU_ETC="$T/gpu" FORGE_DIR="$HERE" ML_SYSROOT="$T/sys" BACKUP_DIR="$T/backups"
    export MEDIA_CONFIG_ROOT="$T/appdata" MEDIA_ROOT="$T/media"
    export MEDIA_SERVICES="jellyfin,sonarr,radarr,lidarr,prowlarr,qbittorrent,sabnzbd,flaresolverr,jellyseerr,navidrome,audiobookshelf,unpackerr,bazarr,jellystat"
    export BAZARR_LANGUAGES="en it" ML_PORT_BAZARR=16767 RECYCLARR=1080p
    export JELLYFIN_PLUGIN_REPOS="Extra Repo|https://repo.example/manifest.json"
    export QBIT_UP_LIMIT_KB=500 QBIT_SLOW_HOURS="08:30-23:00" QBIT_SLOW_DL_KB=2048 QBIT_SEED_RATIO=2 QBIT_SEED_DAYS=14
    export ML_PORT_SONARR=18989 ML_PORT_RADARR=17878 ML_PORT_LIDARR=18686 ML_PORT_PROWLARR=19696
    export ML_PORT_QBITTORRENT=18080 ML_PORT_SABNZBD=18085 ML_PORT_JELLYFIN=18096 ML_PORT_JELLYSEERR=15055 ML_PORT_NAVIDROME=14533 ML_PORT_AUDIOBOOKSHELF=23378 ML_PORT_JELLYSTAT=13003
    # shellcheck disable=SC1091
    . "$HERE/lib/common.sh"
    detect_os
    # shellcheck disable=SC1091
    . "$HERE/modules/medialink.sh"
    module_medialink
  )
}

fail=0
check() { # description jq-expression  (must print "true")
  if [[ "$(jq -r "$2" "$T/state.json")" == "true" ]]; then echo "  ok   $1"; else echo "  FAIL $1"; fail=1; fi
}

echo "== run 1"; run_module; echo "exit=$?"
. "$T/etc/credentials.env"
check "credentials file is 0600" "true"; [[ "$(stat -c %a "$T/etc/credentials.env")" == "600" ]] || { echo "  FAIL credentials perms"; fail=1; }

check "qbit password rotated to stored one" ".qbit.user == \"$QBIT_USER\" and .qbit.pass == \"$QBIT_PASS\" and .qbit.prefs.save_path == \"/data/downloads\""
check "sonarr has qbit + sab clients"       '[.sonarr.downloadclient[].name] | sort == ["SABnzbd","qBittorrent"]'
check "sonarr qbit client fields"            '.sonarr.downloadclient[] | select(.name=="qBittorrent") | ([.fields[]|select(.name=="host")|.value][0]=="qbittorrent" and [.fields[]|select(.name=="tvCategory")|.value][0]=="sonarr")'
check "radarr sab apiKey from ini"           '.radarr.downloadclient[] | select(.name=="SABnzbd") | [.fields[]|select(.name=="apiKey")|.value][0]=="sabkey123"'
check "sonarr/radarr root folders"           '(.sonarr.rootfolder[0].path=="/data/tv") and (.radarr.rootfolder[0].path=="/data/movies")'
check "prowlarr apps point at containers"    '[.prowlarr.applications[] | [.fields[]|select(.name=="baseUrl")|.value][0]] | sort == ["http://lidarr:8686","http://radarr:7878","http://sonarr:8989"]'
check "prowlarr app keys discovered"         '[.prowlarr.applications[] | [.fields[]|select(.name=="apiKey")|.value][0]] | sort == ["lidarrkey","radarrkey","sonarrkey"]'
check "flaresolverr proxy + tag"             '(.prowlarr.tag[0].label=="flaresolverr") and (.prowlarr.indexerProxy[0].name=="FlareSolverr")'
check "4 indexers added"                     '[.prowlarr.indexer[].name] | sort == ["1337x","MyNZB","TorIdx","privatesite"]'
check "newznab url+key"                      '.prowlarr.indexer[] | select(.name=="MyNZB") | ([.fields[]|select(.name=="baseUrl")|.value][0]=="https://api.mynzb.example" and [.fields[]|select(.name=="apiKey")|.value][0]=="NZBKEY123")'
check "flare tag on MyNZB + 1337x only"      '([.prowlarr.indexer[]|select((.tags|length)>0)|.name]|sort)==["1337x","MyNZB"]'
check "definition fields mapped"             '.prowlarr.indexer[] | select(.name=="privatesite") | ([.fields[]|select(.name=="username")|.value][0]=="me" and [.fields[]|select(.name=="password")|.value][0]=="s3cret")'
check "sab whitelist includes sabnzbd"       '.sab.whitelist | contains("sabnzbd")'
check "sab usenet server w/ odd password"    '.sab.set[] | select(.section=="servers") | (.host=="news.eweka.example" and .password=="p@ss|word\"quote" and .username=="usenetuser")'
check "sab categories sonarr+radarr+lidarr"  '[.sab.set[]|select(.section=="categories")|.keyword]|sort==["lidarr","radarr","sonarr"]'
check "jellyfin wizard done + admin made"    ".jf.wizard == true and .jf.user == \"$JF_USER\" and .jf.pass == \"$JF_PASS\""
check "jellyfin plugins (latest version)"    '([.jf.installs[]|.name+"@"+.version]|sort)==["Open Subtitles@2.0.0","Playback Reporting@3.0.0"]'
check "jellyfin restarted once"              '.jf.restarts == 1'
check "qBittorrent upload limit (bytes/s)"   '.qbit.prefs.up_limit == 512000 and (.qbit.prefs | has("dl_limit") | not)'
check "no forwarded port: localhost still needs the login" '.qbit.prefs | has("bypass_local_auth") | not'
check "qBittorrent slow hours 08:30-23:00"   '.qbit.prefs | .scheduler_enabled and .schedule_from_hour == 8 and .schedule_from_min == 30 and .schedule_to_hour == 23 and .alt_dl_limit == 2097152 and .alt_up_limit == 0'
check "qBittorrent seeding: ratio 2 or 14 days, then stop" '.qbit.prefs | .max_ratio_enabled and .max_ratio == 2 and .max_seeding_time == 20160 and .max_ratio_act == 0'
check "Navidrome admin created with the stored login" ".nd.creates == 1 and .nd.users[0][0] == \"admin\""
check "Audiobookshelf: root account from the stored login, before anyone else takes it" '.abs.inits == 1 and .abs.root[0] == "root" and (.abs.root[1] | length) >= 16'
check "Audiobookshelf: libraries for audiobooks and podcasts" '[.abs.libraries[] | "\(.name):\(.folders[0].fullPath):\(.mediaType)"] == ["Audiobooks:/audiobooks:book", "Podcasts:/podcasts:podcast"]'
check "Jellystat: connected to Jellyfin by its name, with a Jellyfin API key named Jellystat" '([.jf.keys[] | select(.AppName == "Jellystat")] | length) == 1 and .jst.jf_host == "http://jellyfin:8096" and (.jst.jf_key | startswith("jfkey"))'
check "Jellystat: its admin made, the password sent hashed (as its page does)" '.jst.state == 2 and .jst.user == "admin" and (.jst.password | test("^[0-9]{128}$"))'
check "Jellystat: signed in with that login and started its first sync" '.jst.syncs == 1'
grep -qE "^JS_PASS=" "$T/etc/credentials.env" && ! grep -q "$(sed -n 's/^JS_PASS=//p' "$T/etc/credentials.env")" "$T/docker.log" && echo "  ok   Jellystat: its login stored root-only, the password never on a command line" || { echo "  FAIL Jellystat login storage"; fail=1; }
check "Lidarr tells Navidrome about new music" '.lidarr.notification | map(select(.name == "Navidrome" and .implementation == "Subsonic")) | .[0] | (.fields | map({(.name): .value}) | add) as $f | $f.host == "navidrome" and $f.port == 4533 and $f.updateLibrary and .onReleaseImport and .onUpgrade and (.onGrab | not)'
check "Lidarr has the medialib hook too"     '.lidarr.notification | map(select(.name == "medialib")) | length == 1'
check "medialib hook in Sonarr and Radarr"    '[[.sonarr, .radarr][] | .notification | map(select(.name == "medialib" and .implementation == "CustomScript" and (.fields[] | select(.name == "path") | .value) == "/medialib-hook.sh")) | length == 1] | all'
check "hook gets imports, upgrades, renames, deletes" '.sonarr.notification[0] | .onDownload and .onUpgrade and .onRename and .onEpisodeFileDelete and .onSeriesDelete'
check "hook does not get grabs or health issues"      '.sonarr.notification[0] | (.onGrab | not) and (.onHealthIssue | not) and (.onApplicationUpdate | not)'
check "Jellyfin: Intel QuickSync on the GPU"   '.jf.encoding.HardwareAccelerationType == "qsv" and .jf.encoding.QsvDevice == "/dev/dri/renderD128"'
check "Jellyfin: decodes what the GPU decodes" '.jf.encoding.HardwareDecodingCodecs == ["av1","h264","hevc","mpeg2video","vp8","vp9"] and .jf.encoding.EnableDecodingColorDepth10Hevc'
check "Jellyfin: HEVC encoding, no AV1 (Iris Xe cannot)" '.jf.encoding.AllowHevcEncoding and (.jf.encoding.AllowAv1Encoding | not)'
check "Jellyfin: low-power encoders (HuC running)" '.jf.encoding.EnableIntelLowPowerH264HwEncoder and .jf.encoding.EnableIntelLowPowerHevcHwEncoder'
check "Jellyfin: other encoding settings untouched" '.jf.encoding.EncodingThreadCount == -1'
check "jellyfin extra repo registered"       '.jf.config.PluginRepositories[0].Url == "https://repo.example/manifest.json"'
check "jellyfin 3 libraries"                 '[.jf.libraries[].name]|sort==["Movies","Music","Shows"]'
check "jellyfin: films go into their collections (movie libraries only)" '[.jf.libraries[] | select(.type == "movies") | .options.AutomaticallyAddToCollection] == [true] and ([.jf.libraries[] | select(.type != "movies") | .options | has("AutomaticallyAddToCollection")] | all | not)'

check "arr login enabled (forms) for all 4"  '[.hostcfg[]|select(.authenticationMethod=="forms" and .authenticationRequired=="enabled")]|length==4'
. "$T/etc/credentials.env"
check "arr login uses stored credentials"    ".hostcfg.sonarr.username == \"$ARR_USER\" and .hostcfg.radarr.password == \"$ARR_PASS\" and .hostcfg.prowlarr.id == 1"
check "jellyseerr initialized"               '.js.initialized == true and .js.logged == true and .js.libs == "lib1,lib2"'
check "jellyseerr told the server is Jellyfin (Seerr would take it for Emby)" '.js.server_type == 2'
check "jellyseerr wired to radarr+sonarr, with the TRaSH profiles (RECYCLARR=1080p)" '(.js.radarr.hostname=="radarr" and .js.radarr.apiKey=="radarrkey" and .js.radarr.activeProfileName=="HD Bluray + WEB") and (.js.sonarr.hostname=="sonarr" and .js.sonarr.activeDirectory=="/data/x" and .js.sonarr.activeProfileName=="WEB-1080p")'
check "bazarr connected to sonarr + radarr (container names, their keys)" '.bz.settings.general.use_sonarr and .bz.settings.general.use_radarr and .bz.settings.sonarr.ip == "sonarr" and .bz.settings.sonarr.port == 8989 and .bz.settings.sonarr.apikey == "sonarrkey" and .bz.settings.radarr.apikey == "radarrkey"'
check "bazarr: the subtitle providers that need no account (none were chosen yet)" '.bz.settings.general.enabled_providers == ["embeddedsubtitles","yifysubtitles","tvsubtitles","subf2m"]'
check "bazarr languages profile (en, it) default for series and movies" '.bz.languages == ["en","it"] and (.bz.profiles | length == 1 and .[0].name == "serverforge" and ([.[0].items[].language] == ["en","it"])) and .bz.settings.general.serie_default_profile == 1 and .bz.settings.general.movie_default_enabled'

R="$T/appdata/recyclarr"
grep -qx "    base_url: http://sonarr:8989" "$R/configs/sonarr-web-1080p.yml" && grep -qx "    api_key: !env_var SONARR_API_KEY" "$R/configs/sonarr-web-1080p.yml" \
  && grep -qx "    api_key: !env_var RADARR_API_KEY" "$R/configs/hd-bluray-web.yml" && echo "  ok   recyclarr: the TRaSH templates for Sonarr (WEB-1080p) and Radarr (HD Bluray + WEB), the address in, the key as a variable" \
  || { echo "  FAIL recyclarr configs: $(cat "$R/configs/"*.yml 2>/dev/null)"; fail=1; }
[[ "$(stat -c %a "$T/etc/recyclarr.env")" == 600 ]] && grep -qx "SONARR_API_KEY=sonarrkey" "$T/etc/recyclarr.env" && grep -qE "^RECYCLARR_API_KEY=[0-9a-f]{64}$" "$T/etc/recyclarr.env" \
  && ! grep -q "sonarrkey" "$R/configs/"*.yml "$R/compose.yaml" && echo "  ok   recyclarr: the keys only in the 0600 env file (and a key for its own server)" || { echo "  FAIL recyclarr env"; fail=1; }
grep -q "name: media_default" "$R/compose.yaml" && grep -q "external: true" "$R/compose.yaml" && grep -q 'cron: "@daily"' "$R/settings.yml" && grep -q "recyclarr/compose.yaml exec -T recyclarr recyclarr sync" "$T/docker.log" \
  && echo "  ok   recyclarr: on the media network, synced now, every day after" || { echo "  FAIL recyclarr compose/sync"; fail=1; }
rk="$(grep '^RECYCLARR_API_KEY=' "$T/etc/recyclarr.env")"
cp "$T/state.json" "$T/state1.json"
echo "== run 2 (idempotency)"; run_module; echo "exit=$?"
[[ "$(grep -c 'recyclarr config create' "$T/docker.log")" == 2 && "$(grep '^RECYCLARR_API_KEY=' "$T/etc/recyclarr.env")" == "$rk" ]] \
  && echo "  ok   recyclarr: second run: the configs (yours now) and its key kept" || { echo "  FAIL recyclarr second run"; fail=1; }
check "no duplicate clients/apps/indexers"   '(.sonarr.downloadclient|length)==2 and (.radarr.downloadclient|length)==2 and (.lidarr.downloadclient|length)==2 and (.prowlarr.applications|length)==3 and (.prowlarr.indexer|length)==4 and (.prowlarr.indexerProxy|length)==1 and (.prowlarr.tag|length)==1'
check "no reinstall / extra restart"         '(.jf.installs|length)==2 and .jf.restarts==1 and (.jf.libraries|length)==3'
check "collections: nothing to change the second time" '(.jf.optposts // 0) == 0'
check "hardware transcoding not written again" '.jf.encoding_posts == 1'
check "Navidrome admin not created twice"    '.nd.creates == 1'
check "Audiobookshelf: not set up twice"     '.abs.inits == 1 and (.abs.libraries | length) == 2'
check "Jellystat: not set up twice, one API key, no second sync"  '.jst.state == 2 and ([.jf.keys[] | select(.AppName == "Jellystat")] | length) == 1 and .jst.syncs == 1'
check "bazarr: an existing languages profile is kept" '.bz.posts == 2 and (.bz.profiles | length == 1) and .bz.languages == ["en","it"]'
check "medialib connection updated, not duplicated" '[[.sonarr, .radarr][] | .notification | length == 1] | all'
check "second run used PUT (update in place)" '[.prowlarr.calls[]|select(startswith("PUT "))]|length > 0'

echo "== JELLYFIN_AUTO_COLLECTIONS=no, then back"
JELLYFIN_AUTO_COLLECTIONS=no run_module >/dev/null 2>&1
check "off: the movie library no longer puts films into collections, its other options kept" '[.jf.libraries[] | select(.type == "movies") | .options] == [{"EnableRealtimeMonitor": true, "AutomaticallyAddToCollection": false}] and .jf.optposts == 1'
run_module >/dev/null 2>&1
check "on again" '[.jf.libraries[] | select(.type == "movies") | .options.AutomaticallyAddToCollection] == [true] and .jf.optposts == 2'

echo "== a VPN that forwards a port (qBittorrent routed through it)"
mkdir -p "$T/tunnels"; printf 'VPN_SERVICE_PROVIDER=protonvpn\nVPN_PORT_FORWARDING=on\n' >"$T/tunnels/proton.env"
MEDIA_ROUTES="qbittorrent=proton" TUNNELS_DIR="$T/tunnels" run_module >/dev/null 2>&1
check "forwarded port: gluetun may set the port from inside the tunnel; no UPnP, no random port" '.qbit.prefs | .bypass_local_auth and (.upnp | not) and (.random_port | not)'

echo "== live next-steps"
export STEPS_T="$T/steps"
run_steps() { # module
  (
    set -Eeuo pipefail
    export DRY_RUN=0 ML_DIR="$T/etc" MEDIA_CONFIG_ROOT="$T/appdata" MEDIA_ROOT="$T/media" STEPS_DIR="$STEPS_T"
    export MEDIA_SERVICES="jellyfin,sonarr,radarr,prowlarr,qbittorrent,sabnzbd,jellyseerr,bazarr"
    export ADMIN_USER=root SSH_PORT=2222 MODULES="media,medialink"
    export ML_PORT_SONARR=18989 ML_PORT_RADARR=17878 ML_PORT_PROWLARR=19696 ML_PORT_JELLYSEERR="${ML_PORT_JELLYSEERR:-15055}"
    # shellcheck disable=SC1091
    . "$HERE/lib/common.sh"; . "$HERE/lib/steps.sh"
    CURRENT_MODULE="$1"; "steps_$1"
  )
}
run_steps media; run_steps medialink
grep -q "ssh -N -L 8096:127.0.0.1:8096" "$STEPS_T/media.txt" && echo "  ok   tunnel command lists enabled ports" || { echo "  FAIL tunnel"; fail=1; }
grep -q -- "-p 2222 root@" "$STEPS_T/media.txt" && echo "  ok   uses configured ssh port/user" || { echo "  FAIL ssh port"; fail=1; }
grep -q "Settings > Sonarr: enable" "$STEPS_T/medialink.txt" && echo "  ok   bazarr: full instructions while not connected" || { echo "  FAIL bazarr"; fail=1; }
printf 'general:\n  use_radarr: true\n  use_sonarr: true\n' >>"$T/appdata/bazarr/config/config.yaml"
run_steps medialink
grep -q "Bazarr (http://127.0.0.1:6767) is connected to Sonarr/Radarr" "$STEPS_T/medialink.txt" && ! grep -q "Settings > Sonarr: enable" "$STEPS_T/medialink.txt" \
  && grep -q "Providers that need no account are on" "$STEPS_T/medialink.txt" \
  && echo "  ok   bazarr connected: the free providers are on; an account provider suggested" || { echo "  FAIL bazarr linked steps"; fail=1; }
grep -q "Jellyseerr" "$STEPS_T/medialink.txt" && { echo "  FAIL jellyseerr wizard shown although it is set up"; fail=1; } || echo "  ok   jellyseerr wizard hidden (automated)"
grep -q "ARR_USER" "$STEPS_T/medialink.txt" && echo "  ok   arr login pointer present" || { echo "  FAIL arr login pointer"; fail=1; }
grep -q "Authentication = Forms" "$STEPS_T/medialink.txt" && { echo "  FAIL arr login step shown although enabled"; fail=1; } || echo "  ok   arr login step hidden (automated)"
ML_PORT_JELLYSEERR=1 run_steps medialink
grep -q "http://jellyfin:8096" "$STEPS_T/medialink.txt" && echo "  ok   jellyseerr wizard shown when it is NOT set up" || { echo "  FAIL jellyseerr fallback"; fail=1; }
grep -q "indexers.list" "$STEPS_T/medialink.txt" && echo "  fail: indexers already configured but step shown" && fail=1 || echo "  ok   indexer step hidden (already configured)"
grep -q "NZBKEY123\|sabkey123\|$QBIT_PASS\|$JF_PASS" "$STEPS_T"/*.txt && { echo "  FAIL secrets leaked into steps"; fail=1; } || echo "  ok   no secrets printed in steps"
echo "  --- other modules' steps run cleanly:"
for m in user ssh firewall updates docker caddy raid nas vpn backup; do
  (set -Eeuo pipefail; export DRY_RUN=0 STEPS_DIR="$STEPS_T" ADMIN_USER=root SSH_PORT=22 MODULES=x NAS_SAMBA_SHARES=public
   . "$HERE/lib/common.sh"; . "$HERE/lib/steps.sh"; CURRENT_MODULE=$m; "steps_$m") && printf '       %s ok\n' "$m" || { echo "  FAIL steps_$m"; fail=1; }
done
if [[ -n "${SHOW_STEPS:-}" ]]; then cat "$STEPS_T"/*.txt; fi

echo "== unpackerr"
U="$T/appdata/unpackerr/unpackerr.env"
[[ "$(stat -c %a "$U" 2>/dev/null)" == 600 ]] && grep -qx 'UN_SONARR_0_URL=http://sonarr:8989' "$U" && grep -qx 'UN_RADARR_0_API_KEY=radarrkey' "$U" && grep -qx 'UN_LIDARR_0_PATHS_0=/data/downloads' "$U" \
  && echo "  ok   unpackerr knows sonarr/radarr/lidarr (keys root-only)" || { echo "  FAIL unpackerr env: $(cat "$U" 2>/dev/null)"; fail=1; }

echo "== disk guard (pause downloads before the disk is full)"
DG="$T/sys/etc/serverforge/media/diskguard.env"
[[ "$(stat -c %a "$DG" 2>/dev/null)" == 600 ]] && grep -q 'OnUnitActiveSec=5min' "$T/sys/etc/systemd/system/sf-diskguard.timer" && echo "  ok   installed: settings (root-only), 5-minute timer" || { echo "  FAIL diskguard not installed"; fail=1; }
mkdir -p "$T/dgbin"
printf '#!/bin/sh\necho "Filesystem 1G-blocks Used Available Capacity Mounted on"\necho "/dev/sdb1 1000 990 $(cat "%s/free") 99%% /srv/media"\n' "$T" >"$T/dgbin/df"
printf '#!/bin/sh\n{ echo "$2"; cat; } >>"%s/dg-notes.log"\n' "$T" >"$T/dgbin/notify"
chmod +x "$T/dgbin/"*
dg() { echo "$1" >"$T/free"; PATH="$T/dgbin:$PATH" SF_DISKGUARD_ENV="$DG" SF_DISKGUARD_STATE="$T/dg.state" SF_NOTIFY_BIN="$T/dgbin/notify" bash -x "$HERE/media/sf-diskguard" >"$T/dg.out" 2>&1; }
dg 5
check "5 GB free: torrents stopped"           '.qbit.torrents == "stop"'
check "5 GB free: SABnzbd queue paused"       '.sab.queue == "pause"'
grep -q "downloads paused" "$T/dg-notes.log" && grep -q "Only 5 GB free" "$T/dg-notes.log" && echo "  ok   you are told why" || { echo "  FAIL no notification"; fail=1; }
dg 22
check "22 GB (just above 20): still paused"    '.qbit.torrents == "stop" and .sab.queue == "pause"'
dg 30
check "30 GB free: resumed (only what it paused)" '.qbit.torrents == "start" and .sab.queue == "resume"'
if [[ "$(jq -r '.qbit.torrents + " " + .sab.queue' "$T/state.json")" != "start resume" ]]; then
  echo "    state: $(jq -c '{t: .qbit.torrents, q: .sab.queue}' "$T/state.json")"; grep -vE '^\+\+* (local|\[\[|case|printf|jq)' "$T/dg.out" | tail -25 | sed 's/^/    /'
fi
grep -q "downloads resumed" "$T/dg-notes.log" && echo "  ok   and told when they resume" || { echo "  FAIL no resume notification"; fail=1; }

echo "== Jellyfin on an NVIDIA card"
cat >"$T/gpu/gpu.json" <<'EOS'
{"vendor":"nvidia","model":"NVIDIA GeForce RTX 4060","kernel_driver":"nvidia","device":"/dev/nvidia0","driver_version":"580.95.05",
 "compute_capability":"8.9","method":"nvenc","huc":"n/a","reboot_pending":false,
 "decode":["h264","hevc","hevc10","vp9","vp9_10","av1","mpeg2","vc1"],"encode":["h264","hevc","av1"],"lowpower":[]}
EOS
set +e; run_module >"$T/run-nv.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { echo "  FAIL medialink with an NVIDIA gpu.json"; tail -5 "$T/run-nv.log"; fail=1; }
check "NVENC, with AV1 encoding (Ada)"           '.jf.encoding.HardwareAccelerationType == "nvenc" and .jf.encoding.AllowAv1Encoding and .jf.encoding.AllowHevcEncoding'
check "no Intel low-power encoders on NVIDIA"    '(.jf.encoding.EnableIntelLowPowerH264HwEncoder | not) and (.jf.encoding.EnableIntelLowPowerHevcHwEncoder | not)'
check "decodes what the card decodes"            '.jf.encoding.HardwareDecodingCodecs == ["av1","h264","hevc","mpeg2video","vc1","vp9"]'

echo "== one login through the single sign-on (ARR_AUTH=sso)"
ARR_AUTH=sso MODULES="media,medialink,sso,dns" SSO_PROTECT="sonarr radarr" EXPOSE_radarr="lan" run_module >"$T/run-sso.log" 2>&1 || { echo "  FAIL medialink with ARR_AUTH=sso"; tail -5 "$T/run-sso.log"; fail=1; }
grep -q "<AuthenticationMethod>External</AuthenticationMethod>" "$T/appdata/sonarr/config.xml" && grep -q "sonarr: one login, through the single sign-on" "$T/run-sso.log" \
  && echo "  ok   Sonarr (guarded, on 127.0.0.1 only): its own login off, the single sign-on's instead" || { echo "  FAIL sonarr external: $(grep -i auth "$T/appdata/sonarr/config.xml")"; fail=1; }
! grep -q "External" "$T/appdata/radarr/config.xml" && grep -q "radarr: ARR_AUTH=sso, but EXPOSE_radarr" "$T/run-sso.log" \
  && echo "  ok   Radarr reachable without it (EXPOSE_radarr): keeps its own login" || { echo "  FAIL radarr kept"; fail=1; }
! grep -q "External" "$T/appdata/lidarr/config.xml" && grep -q "lidarr: ARR_AUTH=sso, but the single sign-on does not guard it" "$T/run-sso.log" \
  && echo "  ok   Lidarr not guarded: keeps its own login" || { echo "  FAIL lidarr kept"; fail=1; }

echo "== Intro Skipper (JELLYFIN_INTRO_SKIPPER)"
plan="$( set +e; DRY_RUN=1 ML_DIR="$T/etc" FORGE_DIR="$HERE" MEDIA_CONFIG_ROOT="$T/appdata" MEDIA_SERVICES="jellyfin" JELLYFIN_INTRO_SKIPPER=yes JELLYFIN_PLUGIN_REPOS="" \
  bash -c '. "$1/lib/common.sh"; detect_os; . "$1/modules/medialink.sh"; module_medialink; printf "\nREPOS=%s\n" "$JELLYFIN_PLUGIN_REPOS"' _ "$HERE" 2>&1 )"
grep -q "plugins (Open Subtitles,Playback Reporting,Intro Skipper)" <<<"$plan" && grep -qx "REPOS=Intro Skipper|https://intro-skipper.org/manifest.json" <<<"$plan" \
  && echo "  ok   JELLYFIN_INTRO_SKIPPER=yes: its catalog and the plugin, next to the others" || { echo "  FAIL intro skipper: $(tail -4 <<<"$plan")"; fail=1; }

if [[ $fail -eq 0 ]]; then echo "ALL PASSED"; else echo "SOME CHECKS FAILED"; exit 1; fi
