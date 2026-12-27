#!/usr/bin/env python3
"""Mock of the media apps' HTTP APIs, just enough to exercise modules/medialink.sh.
Usage: mock_media.py STATE_FILE   (listens on 127.0.0.1:18xxx; state is dumped to STATE_FILE)"""
import json
import re, sys, threading, urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

STATE_FILE = sys.argv[1]
LOCK = threading.Lock()
PORTS = {"sonarr": 18989, "radarr": 17878, "lidarr": 18686, "prowlarr": 19696,
         "qbittorrent": 18080, "sabnzbd": 18085, "jellyfin": 18096, "portainer": 19000, "jellyseerr": 15055, "immich": 12283, "navidrome": 14533, "audiobookshelf": 23378, "bazarr": 16767, "tmdb": 13333, "jellystat": 13003}
KEYS = {"sonarr": "sonarrkey", "radarr": "radarrkey", "lidarr": "lidarrkey", "prowlarr": "prowlarrkey"}
SABKEY = "sabkey123"
# what the *arr lookups find (the wanted list): two films with the same title, a series, an album
LOOKUP = {
    "radarr": [{"title": "Dune", "year": 2021, "tmdbId": 438631, "overview": "Paul Atreides...",
                "images": [{"coverType": "poster", "remoteUrl": "https://image.tmdb.org/t/p/original/dune.jpg"}]},
               {"title": "Dune", "year": 1984, "tmdbId": 841},
               {"title": "Dune: Part Two", "year": 2024, "tmdbId": 693134}],
    "sonarr": [{"title": "Severance", "year": 2022, "tvdbId": 371980}],
    "lidarr": [{"title": "OK Computer", "foreignAlbumId": "0b6b4ba0-d36f-47bd-b4ea-6a5b91842d29",
                "artist": {"artistName": "Radiohead", "foreignArtistId": "a74b1b7f-71a5-4011-9441-d0b5e4122711"}}],
}
# Jellyseerr's TMDB data (the catalog without a TMDB key) and its requests
SEERR_MOVIES = {
    438631: {"id": 438631, "title": "Dune", "releaseDate": "2021-09-15", "posterPath": "/dune.jpg", "collection": {"id": 726871, "name": "Dune Collection"}},
    693134: {"id": 693134, "title": "Dune: Part Two", "releaseDate": "2024-02-27", "posterPath": "/dune2.jpg", "collection": {"id": 726871, "name": "Dune Collection"}},
    1170608: {"id": 1170608, "title": "Dune: Part Three", "releaseDate": "2026-12-16", "posterPath": None, "collection": {"id": 726871, "name": "Dune Collection"}},
    841: {"id": 841, "title": "Dune", "releaseDate": "1984-12-14", "posterPath": None},
    1726: {"id": 1726, "title": "Iron Man", "releaseDate": "2008-04-30", "posterPath": "/im.jpg"},
    1724: {"id": 1724, "title": "The Incredible Hulk", "releaseDate": "2008-06-12", "posterPath": None},
    10138: {"id": 10138, "title": "Iron Man 2", "releaseDate": "2010-04-28", "posterPath": None},
}
SEERR_TV = {95396: {"id": 95396, "name": "Severance", "firstAirDate": "2022-02-17", "externalIds": {"tvdbId": 371980},
                    "seasons": [{"seasonNumber": 0}, {"seasonNumber": 1}, {"seasonNumber": 2}]},
            85271: {"id": 85271, "name": "WandaVision", "firstAirDate": "2021-01-15", "externalIds": {"tvdbId": 362392}, "seasons": [{"seasonNumber": 1}]}}
COLL = {"radarr": ("movie", "tmdbId"), "sonarr": ("series", "tvdbId"), "lidarr": ("album", "foreignAlbumId")}


def F(*names):
    return [{"name": n, "value": ""} for n in names]


SCHEMAS = {
    "downloadclient": [
        {"implementation": "QBittorrent", "name": "", "fields": F("host", "port", "useSsl", "username", "password", "tvCategory", "movieCategory")},
        {"implementation": "Sabnzbd", "name": "", "fields": F("host", "port", "useSsl", "apiKey", "tvCategory", "movieCategory")},
    ],
    "applications": [
        {"implementation": "Sonarr", "name": "", "fields": F("prowlarrUrl", "baseUrl", "apiKey")},
        {"implementation": "Radarr", "name": "", "fields": F("prowlarrUrl", "baseUrl", "apiKey")},
        {"implementation": "Lidarr", "name": "", "fields": F("prowlarrUrl", "baseUrl", "apiKey")},
    ],
    "indexer": [
        {"implementation": "Newznab", "definitionName": "Newznab", "name": "", "fields": F("baseUrl", "apiPath", "apiKey")},
        {"implementation": "Torznab", "definitionName": "Torznab", "name": "", "fields": F("baseUrl", "apiPath", "apiKey")},
        {"implementation": "Cardigann", "definitionName": "1337x", "name": "", "fields": F("baseUrl")},
        {"implementation": "Cardigann", "definitionName": "privatesite", "name": "", "fields": F("username", "password")},
    ],
    "notification": [
        {"implementation": "CustomScript", "name": "", "fields": F("path", "arguments"),
         "onGrab": False, "onDownload": False, "onUpgrade": False, "onRename": False, "onSeriesDelete": False,
         "onEpisodeFileDelete": False, "onEpisodeFileDeleteForUpgrade": False, "onMovieDelete": False,
         "onMovieFileDelete": False, "onHealthIssue": False, "onApplicationUpdate": False},
        {"implementation": "Webhook", "name": "", "fields": F("url", "method")},
        {"implementation": "Subsonic", "name": "", "fields": F("host", "port", "useSsl", "urlBase", "username", "password", "notify", "updateLibrary"),
         "onGrab": False, "onReleaseImport": False, "onUpgrade": False, "onRename": False, "onAlbumDelete": False,
         "onArtistDelete": False, "onTrackRetag": False, "onHealthIssue": False},
    ],
    "indexerProxy": [
        {"implementation": "FlareSolverr", "name": "", "fields": F("host", "requestTimeout")},
    ],
}

S = {
    "sonarr": {"downloadclient": [], "rootfolder": [], "calls": [], "qualityprofile": [{"id": 4, "name": "HD-1080p"}, {"id": 6, "name": "Ultra-HD"}]},
    "radarr": {"downloadclient": [], "rootfolder": [], "calls": [], "qualityprofile": [{"id": 4, "name": "HD-1080p"}, {"id": 6, "name": "Ultra-HD"}]},
    "lidarr": {"downloadclient": [], "rootfolder": [], "calls": [], "qualityprofile": [{"id": 1, "name": "Lossless"}], "metadataprofile": [{"id": 2, "name": "Standard"}]},
    "prowlarr": {"applications": [], "indexer": [], "indexerProxy": [], "tag": [], "appprofile": [{"id": 1}], "calls": []},
    "qbit": {"user": "admin", "pass": "TEMP123", "prefs": None},
    "sab": {"whitelist": "myhost", "set": []},
    "js": {"initialized": False, "logged": False, "libs": None, "radarr": None, "sonarr": None},
    "hostcfg": {a: {"id": 1, "authenticationMethod": "none", "authenticationRequired": "disabledForLocalAddresses", "username": "", "password": ""} for a in ("sonarr", "radarr", "lidarr", "prowlarr")},
    "portainer": {"admin": None, "init_calls": 0, "fail_first": True, "setup_token": "5e7up70k3n"},
    "nd": {"users": [], "creates": 0},
    "abs": {"root": None, "inits": 0, "libraries": []},
    "jst": {"row": None, "state": 0, "jf_host": None, "jf_key": None, "user": None, "password": None},
    "seerr": {"requests": [{"id": 1, "status": 2, "type": "movie", "media": {"tmdbId": 1726}, "requestedBy": {"displayName": "maria"}},
                           {"id": 2, "status": 3, "type": "movie", "media": {"tmdbId": 1724}, "requestedBy": {"displayName": "luca"}}]},
    "bz": {"settings": {"general": {"use_sonarr": False, "use_radarr": False}, "sonarr": {"ip": "127.0.0.1", "port": 8989, "apikey": ""},
                        "radarr": {"ip": "127.0.0.1", "port": 7878, "apikey": ""}}, "profiles": [], "languages": [], "posts": 0},
    "immich": {"users": [], "sessions": 0, "logouts": 0, "config": {
        "server": {"externalDomain": "", "loginPageMessage": "", "publicUsers": True},
        "machineLearning": {"enabled": True, "urls": ["http://immich-machine-learning:3003"]},
        "backup": {"database": {"enabled": True, "cronExpression": "0 02 * * *", "keepLastAmount": 14}}}, "config_puts": 0},
    "jf": {"keys": [], "wizard": False, "user": None, "pass": None, "plugins": [], "installs": [], "libraries": [],
           "repos": [], "restarts": 0, "config": {"PluginRepositories": []},
           # Jellyfin's defaults (no hardware acceleration), plus a field serverforge must leave alone
           "encoding": {"HardwareAccelerationType": "none", "VaapiDevice": "/dev/dri/renderD128", "QsvDevice": "",
                        "EnableHardwareEncoding": True, "HardwareDecodingCodecs": ["h264", "vc1"],
                        "EnableDecodingColorDepth10Hevc": True, "EnableDecodingColorDepth10Vp9": True,
                        "AllowHevcEncoding": False, "AllowAv1Encoding": False,
                        "EnableIntelLowPowerH264HwEncoder": False, "EnableIntelLowPowerHevcHwEncoder": False,
                        "EnableTonemapping": False, "EncodingThreadCount": -1},
           "encoding_posts": 0},
}
NEXT_ID = [100]


def dump():
    with open(STATE_FILE, "w") as f:
        json.dump(S, f, indent=1)


class H(BaseHTTPRequestHandler):
    app = ""

    def log_message(self, *a):
        pass

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n).decode() if n else ""

    def send(self, code, obj=None, raw=None, headers=None):
        # save the state BEFORE answering: a client that exits on the answer and is followed at once by a
        # check of the state file must see the change (it raced before, in CI)
        dump()
        data = raw if raw is not None else (json.dumps(obj).encode() if obj is not None else b"")
        self.send_response(code)
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        if obj is not None:
            self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def handle_any(self, method):
        with LOCK:
            try:
                getattr(self, "h_" + self.app)(method)
            finally:
                dump()

    do_GET = lambda self: self.handle_any("GET")
    do_POST = lambda self: self.handle_any("POST")
    do_PUT = lambda self: self.handle_any("PUT")

    # ---------------- sonarr / radarr / prowlarr
    def arr(self, method, app):
        if self.headers.get("X-Api-Key") != KEYS[app]:
            return self.send(401, {"error": "bad key"})
        parts = urllib.parse.urlparse(self.path).path.strip("/").split("/")
        coll, rest = parts[2], parts[3:]
        st = S[app]
        st["calls"].append(method + " " + self.path)
        if coll == "config" and rest == ["host"]:
            if method == "PUT":
                S["hostcfg"][app] = json.loads(self.body() or "{}")
                return self.send(202, S["hostcfg"][app])
            return self.send(200, S["hostcfg"][app])
        if rest == ["schema"]:
            return self.send(200, SCHEMAS.get(coll, []))
        if rest == ["lookup"] and app in LOOKUP:
            term = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query).get("term", [""])[0].lower()
            ckey, idk = COLL[app]
            found = []
            for item in LOOKUP[app]:
                m = re.fullmatch(r"(tmdb|tvdb|lidarr):(.+)", term)
                hit = str(item[idk]) == m.group(2) if m else all(w in (item["title"] + " " + item.get("artist", {}).get("artistName", "")).lower() for w in term.split())
                if hit:
                    added = next((x for x in st.get(ckey, []) if x.get(idk) == item[idk]), None)
                    found.append(dict(item, id=added["id"]) if added else dict(item))
            return self.send(200, found)
        if method == "GET":
            return self.send(200, st.get(coll, []))
        payload = json.loads(self.body() or "{}")
        lst = st.setdefault(coll, [])
        if method == "POST":
            if "name" in payload and any(x.get("name") == payload["name"] for x in lst):
                return self.send(400, [{"errorMessage": "duplicate name"}])
            payload["id"] = NEXT_ID[0]; NEXT_ID[0] += 1
            lst.append(payload)
            return self.send(201, payload)
        if method == "PUT":
            i = int(rest[0])
            for k, x in enumerate(lst):
                if x["id"] == i:
                    lst[k] = payload
                    return self.send(202, payload)
            return self.send(404, {})

    def h_sonarr(self, m): self.arr(m, "sonarr")
    def h_radarr(self, m): self.arr(m, "radarr")
    def h_lidarr(self, m): self.arr(m, "lidarr")
    def h_prowlarr(self, m): self.arr(m, "prowlarr")

    # ---------------- qbittorrent
    def h_qbittorrent(self, m):
        q = S["qbit"]
        path = urllib.parse.urlparse(self.path).path
        form = urllib.parse.parse_qs(self.body())
        if path == "/api/v2/auth/login":
            ok = form.get("username", [""])[0] == q["user"] and form.get("password", [""])[0] == q["pass"]
            # qBittorrent 5: success is an empty 204 plus the session cookie (4.x said "Ok.")
            if ok:
                return self.send(204, raw=b"", headers={"Set-Cookie": "QBT_SID_8080=ok; HttpOnly; path=/"})
            return self.send(200, raw=b"Fails.")
        if not re.search(r"(^|[ ;])(QBT_)?SID(_\d+)?=ok", self.headers.get("Cookie") or ""):
            return self.send(403, raw=b"Forbidden")
        if path in ("/api/v2/torrents/stop", "/api/v2/torrents/start"):   # qBittorrent 5 names
            q["torrents"] = path.rsplit("/", 1)[1]
            return self.send(200, raw=b"")
        if path == "/api/v2/app/setPreferences":
            prefs = json.loads(form["json"][0])
            # like qBittorrent: only the keys sent change
            q["prefs"] = {**(q["prefs"] or {}), **{k: v for k, v in prefs.items() if k != "web_ui_password"}}
            if "web_ui_username" in prefs:
                q["user"], q["pass"] = prefs["web_ui_username"], prefs["web_ui_password"]
            return self.send(200, raw=b"")
        return self.send(404, raw=b"")

    # ---------------- sabnzbd
    def h_sabnzbd(self, m):
        qs = {k: v[0] for k, v in urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query).items()}
        if qs.get("apikey") != SABKEY:
            return self.send(200, {"error": "API Key Incorrect"})
        mode = qs.get("mode")
        if mode == "get_config":
            return self.send(200, {"config": {"misc": {"host_whitelist": S["sab"]["whitelist"]}}})
        if mode in ("pause", "resume"):
            S["sab"]["queue"] = mode
            return self.send(200, {"status": True})
        if mode == "set_config":
            S["sab"]["set"].append({k: v for k, v in qs.items() if k != "apikey"})
            if qs.get("keyword") == "host_whitelist":
                S["sab"]["whitelist"] = qs.get("value", "")
            return self.send(200, {"status": True})
        return self.send(200, {"error": "unknown mode"})

    # ---------------- jellyseerr
    def h_jellyseerr(self, m):
        js = S["js"]
        u = urllib.parse.urlparse(self.path); path = u.path
        raw = self.body(); data = json.loads(raw) if raw else {}
        if path == "/api/v1/status":
            return self.send(200, {"version": "x"})
        if path == "/api/v1/settings/public":
            return self.send(200, {"initialized": js["initialized"], "mediaServerType": 2 if js.get("server_type") else 4})   # 4: NOT_CONFIGURED (Seerr 3.x)
        if path == "/api/v1/auth/jellyfin":
            if js.get("server_type") and data.get("hostname"):
                return self.send(500, {"error": "Jellyfin hostname already configured"})
            if not js.get("server_type") and not data.get("hostname"):
                return self.send(500, {"error": "No hostname provided."})
            js["server_type"] = js.get("server_type") or data.get("serverType")
            if data.get("username") == S["jf"]["user"] and data.get("password") == S["jf"]["pass"] and data.get("hostname") == "jellyfin":
                js["logged"] = True
                return self.send(200, {"id": 1}, headers={"Set-Cookie": "connect.sid=abc; Path=/"})
            return self.send(401, {})
        if self.headers.get("X-Api-Key"):   # the catalog (medialib) talks to it with the API key
            if self.headers.get("X-Api-Key") != "seerrkey":
                return self.send(401, {"message": "bad key"})
            q = {k: v[0] for k, v in urllib.parse.parse_qs(u.query).items()}
            sr = S["seerr"]
            mm = re.fullmatch(r"/api/v1/(movie|tv|collection)/(\d+)", path)
            if mm:
                i = int(mm.group(2))
                if mm.group(1) == "movie" and i in SEERR_MOVIES:
                    return self.send(200, SEERR_MOVIES[i])
                if mm.group(1) == "tv" and i in SEERR_TV:
                    return self.send(200, SEERR_TV[i])
                if mm.group(1) == "collection" and i == 726871:
                    return self.send(200, {"id": i, "name": "Dune Collection", "parts": [dict(SEERR_MOVIES[x], mediaType="movie") for x in (438631, 693134, 1170608)]})
                return self.send(404, {})
            if path == "/api/v1/search":
                t = q.get("query", "").lower()
                res = [dict(v, mediaType="movie") for v in SEERR_MOVIES.values() if t in v["title"].lower()]
                res += [dict(v, mediaType="tv") for v in SEERR_TV.values() if t in v["name"].lower()]
                return self.send(200, {"results": res})
            if path == "/api/v1/search/keyword":
                return self.send(200, {"results": [{"id": 180547, "name": "marvel cinematic universe (mcu)"}] if "mcu" in q.get("query", "").lower() else []})
            if path == "/api/v1/search/company":
                return self.send(200, {"results": [{"id": 420, "name": "Marvel Studios"}] if "m" in q.get("query", "").lower() else []})
            if path == "/api/v1/discover/movies" and q.get("keywords") == "180547":
                return self.send(200, {"totalPages": 1, "results": [dict(SEERR_MOVIES[x], mediaType="movie") for x in (10138, 1726, 1724)]})
            if path == "/api/v1/discover/tv" and q.get("keywords") == "180547":
                return self.send(200, {"totalPages": 1, "results": [dict(SEERR_TV[85271], mediaType="tv")]})
            if path == "/api/v1/request" and m == "GET":
                return self.send(200, {"pageInfo": {"pages": 1}, "results": sr["requests"]})
            if path == "/api/v1/request" and m == "POST":
                if any(r["media"]["tmdbId"] == data.get("mediaId") and r["status"] != 3 for r in sr["requests"]):
                    return self.send(409, {"message": "Request for this media already exists."})
                r = {"id": len(sr["requests"]) + 1, "status": 2, "type": data["mediaType"], "media": {"tmdbId": data["mediaId"]},
                     "requestedBy": {"displayName": "serverforge"}, "body": data}
                sr["requests"].append(r)
                return self.send(201, r)
            return self.send(404, {})
        if self.headers.get("Cookie", "").find("connect.sid=abc") < 0:
            return self.send(403, {})
        # Seerr's library API: sync, then each library enabled with a PUT
        if path == "/api/v1/settings/jellyfin/library/sync" and m == "POST":
            return self.send(200, [{"id": "lib1", "name": "Movies"}, {"id": "lib2", "name": "Shows"}])
        lm = re.fullmatch(r"/api/v1/settings/jellyfin/library/(lib\d)", path)
        if lm and m == "PUT":
            on = [x for x in (js.get("libs") or "").split(",") if x]
            if data.get("enabled") and lm.group(1) not in on:
                on.append(lm.group(1))
            js["libs"] = ",".join(sorted(on))
            return self.send(200, {"id": lm.group(1), "enabled": True})
        if path == "/api/v1/settings/jellyfin/library":
            q = urllib.parse.parse_qs(u.query)
            if "enable" in q:
                js["libs"] = q["enable"][0]
            return self.send(200, [{"id": "lib1", "name": "Movies"}, {"id": "lib2", "name": "Shows"}])
        for app, key in (("radarr", "radarrkey"), ("sonarr", "sonarrkey")):
            if path == "/api/v1/settings/%s/test" % app:
                if data.get("apiKey") != key:
                    return self.send(500, {"message": "bad key"})
                return self.send(200, {"profiles": [{"id": 4, "name": "HD-1080p"}, {"id": 9, "name": "HD Bluray + WEB"}, {"id": 10, "name": "WEB-1080p"}],
                                       "rootFolders": [{"id": 1, "path": "/data/x"}]})
            if path == "/api/v1/settings/" + app and m == "POST":
                js[app] = data
                return self.send(201, data)
        if path == "/api/v1/settings/initialize" and m == "POST":
            js["initialized"] = True
            return self.send(200, {"initialized": True})
        return self.send(404, {})

    # ---------------- immich
    def h_immich(self, m):
        im = S["immich"]
        path = urllib.parse.urlparse(self.path).path
        raw = self.body(); data = json.loads(raw) if raw else {}
        auth = self.headers.get("Authorization") or ""
        me = next((u for u in im["users"] if auth == "Bearer tok-" + u["email"]), None)
        if path == "/api/server/ping":
            return self.send(200, {"res": "pong"})
        if path == "/api/server/config":
            return self.send(200, {"isInitialized": any(u["isAdmin"] for u in im["users"]), "isOnboarded": False,
                                   "externalDomain": im["config"]["server"]["externalDomain"]})
        if path == "/api/auth/admin-sign-up" and m == "POST":
            if any(u["isAdmin"] for u in im["users"]):
                return self.send(400, {"message": "The server already has an admin"})
            if not all(data.get(k) for k in ("email", "password", "name")):
                return self.send(400, {"message": "missing field"})
            im["users"].append({"email": data["email"], "password": data["password"], "name": data["name"], "isAdmin": True})
            return self.send(201, {"id": "admin-id", "email": data["email"]})
        if path == "/api/auth/login" and m == "POST":
            u = next((u for u in im["users"] if u["email"] == data.get("email") and u["password"] == data.get("password")), None)
            if not u:
                return self.send(401, {"message": "Incorrect email or password"})
            im["sessions"] += 1
            return self.send(201, {"accessToken": "tok-" + u["email"], "isAdmin": u["isAdmin"], "userEmail": u["email"]})
        if not me:
            return self.send(401, {"message": "Authentication required"})
        if path == "/api/auth/logout" and m == "POST":
            im["logouts"] += 1
            return self.send(200, {"successful": True})
        if not me["isAdmin"]:
            return self.send(403, {"message": "Forbidden"})
        if path == "/api/system-config":
            if m == "PUT":
                im["config"] = data; im["config_puts"] += 1
            return self.send(200, im["config"])
        if path == "/api/admin/users":
            if m == "POST":
                if any(u["email"] == data.get("email") for u in im["users"]):
                    return self.send(400, {"message": "User exists"})
                im["users"].append({"email": data["email"], "password": data["password"], "name": data.get("name", ""),
                                    "isAdmin": False, "shouldChangePassword": data.get("shouldChangePassword")})
                return self.send(201, {"id": "u-" + data["email"], "email": data["email"]})
            return self.send(200, [{"email": u["email"], "name": u["name"], "isAdmin": u["isAdmin"]} for u in im["users"]])
        return self.send(404, {})

    # ---------------- portainer
    def h_portainer(self, m):
        pt = S["portainer"]
        path = urllib.parse.urlparse(self.path).path
        if path == "/api/system/status":
            return self.send(200, {"Version": "2.x"})
        if path == "/api/users/admin/check":
            return self.send(204) if pt["admin"] else self.send(404, {"message": "no admin"})
        if path == "/api/users/admin/init" and m == "POST":
            data = json.loads(self.body() or "{}")
            pt["init_calls"] += 1
            # Portainer 2.3x+: the first admin needs the one-time token printed in its log
            if pt.get("setup_token") and self.headers.get("X-Setup-Token") != pt["setup_token"]:
                pt["bad_token"] = pt.get("bad_token", 0) + 1
                return self.send(403, {"message": "invalid setup token"})
            if pt["fail_first"] and pt["init_calls"] == 1:
                return self.send(303, {"message": "Administrator initialization timeout"})
            if len(data.get("Password", "")) < 12:
                return self.send(400, {"message": "password too short"})
            pt["admin"] = {"user": data["Username"], "pass": data["Password"]}
            return self.send(200, {"Id": 1, "Username": data["Username"]})
        return self.send(404, {})

    # ---------------- TMDB (the wanted list's search with MEDIALIB_TMDB_KEY)
    def h_tmdb(self, m):
        u = urllib.parse.urlparse(self.path)
        q = {k: v[0] for k, v in urllib.parse.parse_qs(u.query).items()}
        if self.headers.get("Authorization") != "Bearer " + "t" * 50 and q.get("api_key") != "v3key":
            return self.send(401, {"status_message": "Invalid API key"})
        if u.path == "/3/search/movie":
            res = [{"id": 438631, "title": "Dune", "release_date": "2021-09-15", "overview": "Paul...", "poster_path": "/d5NXSklXo0qyIYkgV94XAgMIckC.jpg"},
                   {"id": 841, "title": "Dune", "release_date": "1984-12-14", "overview": "", "poster_path": None}]
            return self.send(200, {"results": [r for r in res if q.get("query", "").lower() in r["title"].lower()]})
        if u.path == "/3/search/tv":
            return self.send(200, {"results": [{"id": 95396, "name": "Severance", "first_air_date": "2022-02-17", "overview": "", "poster_path": "/sev.jpg"}]})
        if u.path == "/3/tv/95396/external_ids":
            return self.send(200, {"tvdb_id": 371980})
        return self.send(404, {})

    # ---------------- bazarr (form-encoded settings, like its web UI: settings-<section>-<key>)
    def h_bazarr(self, m):
        bz = S["bz"]
        path = urllib.parse.urlparse(self.path).path
        if path == "/":
            return self.send(200, raw=b"<html>bazarr</html>")
        if self.headers.get("X-API-KEY") != "bazarrkey":
            return self.send(401, {"message": "unauthorized"})
        if path == "/api/system/settings" and m == "GET":
            return self.send(200, bz["settings"])
        if path == "/api/system/settings" and m == "POST":
            if not (self.headers.get("Content-Type") or "").startswith("application/x-www-form-urlencoded"):
                return self.send(400, {"message": "form expected"})
            form = urllib.parse.parse_qs(self.body(), keep_blank_values=True)
            bz["posts"] += 1
            for k, vals in form.items():
                if k == "languages-enabled":
                    bz["languages"] = vals
                elif k == "languages-profiles":
                    bz["profiles"] = json.loads(vals[0])
                elif k == "settings-general-enabled_providers":     # a list: the field repeated
                    bz["settings"].setdefault("general", {})["enabled_providers"] = vals
                elif k.startswith("settings-"):
                    _, sec, key = k.split("-", 2)
                    v = vals[0]
                    bz["settings"].setdefault(sec, {})[key] = {"true": True, "false": False}.get(v, int(v) if v.isdigit() else v)
            return self.send(204)
        if path == "/api/system/languages/profiles":
            return self.send(200, bz["profiles"])
        return self.send(404, {})

    # ---------------- navidrome
    def h_navidrome(self, m):
        nd = S["nd"]
        path = urllib.parse.urlparse(self.path).path
        raw = self.body()
        data = json.loads(raw) if raw else {}
        if path == "/app/":
            return self.send(200, raw=b"<html>navidrome</html>")
        if path == "/auth/login" and m == "POST":
            if any(u == [data.get("username"), data.get("password")] for u in nd["users"]):
                return self.send(200, {"token": "ndtok", "username": data["username"], "isAdmin": True})
            return self.send(401, {"error": "Invalid username or password"})
        if path == "/auth/createAdmin" and m == "POST":
            if nd["users"]:
                return self.send(403, {"error": "Cannot create another first admin"})
            nd["users"].append([data["username"], data["password"]]); nd["creates"] += 1
            return self.send(200, {"token": "ndtok", "username": data["username"], "isAdmin": True})
        return self.send(404, {})

    # ---------------- audiobookshelf
    def h_audiobookshelf(self, m):
        a = S["abs"]
        path = urllib.parse.urlparse(self.path).path
        raw = self.body()
        data = json.loads(raw) if raw else {}
        if path == "/status":
            return self.send(200, {"app": "audiobookshelf", "isInit": a["root"] is not None})
        if path == "/init" and m == "POST":
            if a["root"]:
                return self.send(500, {"error": "already initialized"})
            a["root"] = [data["newRoot"]["username"], data["newRoot"]["password"]]; a["inits"] += 1
            return self.send(200, raw=b"OK")
        if path == "/login" and m == "POST":
            if a["root"] == [data.get("username"), data.get("password")]:
                return self.send(200, {"user": {"username": data["username"], "type": "root", "accessToken": "abstok"}})
            return self.send(401, raw=b"Invalid username or password")
        if path == "/api/libraries":
            if self.headers.get("Authorization") != "Bearer abstok":
                return self.send(401, {})
            if m == "POST":
                a["libraries"].append(data)
                return self.send(200, data)
            return self.send(200, {"libraries": a["libraries"]})
        return self.send(404, {})

    # ---------------- jellystat (its app_config row: state 0 no admin, 1 an admin but no Jellyfin key, 2 both)
    def h_jellystat(self, m):
        a = S["jst"]
        path = urllib.parse.urlparse(self.path).path
        raw = self.body()
        data = json.loads(raw) if raw else {}

        def state():
            r = a["row"]
            return 0 if not r or r["user"] is None else (2 if r["key"] else 1)

        def sync():
            r = a["row"] or {}
            a.update(state=state(), user=r.get("user"), password=r.get("pw"), jf_host=r.get("host"), jf_key=r.get("key"))
        if path == "/auth/isConfigured":
            return self.send(200, {"state": state(), "version": "1.1.12"})
        if path == "/auth/createuser" and m == "POST":
            if state() >= 2:
                return self.send(403)
            if state() == 0 and a["row"] is not None:
                # what Jellystat does: an INSERT that fails on the existing row, the error only logged, a token anyway
                return self.send(200, {"token": "jsttok"})
            a["row"] = dict(a["row"] or {"host": None, "key": None}, user=data["username"], pw=data["password"]); sync()
            return self.send(200, {"token": "jsttok"})
        if path == "/auth/login" and m == "POST":
            r = a["row"] or {}
            if r.get("user") == data.get("username") and r.get("pw") == data.get("password"):
                return self.send(200, {"token": "jsttok"})
            return self.send(401, {})
        if path == "/sync/beginSync":
            if self.headers.get("Authorization") != "Bearer jsttok":
                return self.send(401, {})
            a["syncs"] = a.get("syncs", 0) + 1
            return self.send(200, raw=b"")
        if path == "/auth/configSetup" and m == "POST":
            if data.get("JF_API_KEY") not in [k["AccessToken"] for k in S["jf"]["keys"]]:
                return self.send(401, {"isValid": False, "errorMessage": "bad key"})
            if state() >= 2:
                return self.send(500)
            a["row"] = dict(a["row"] or {"user": None, "pw": None}, host=data["JF_HOST"], key=data["JF_API_KEY"]); sync()
            return self.send(200, [])
        return self.send(404, {})

    # ---------------- jellyfin
    def h_jellyfin(self, m):
        j = S["jf"]
        path = urllib.parse.urlparse(self.path).path
        qs = {k: v[0] for k, v in urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query).items()}
        auth = self.headers.get("Authorization") or ""
        raw = self.body()
        data = json.loads(raw) if raw else {}
        if path == "/System/Info/Public":
            return self.send(200, {"ServerName": "mock", "Id": "0123abcd", "StartupWizardCompleted": j["wizard"]})
        if path.startswith("/Startup/"):
            if j["wizard"]:
                return self.send(403, {})
            if path == "/Startup/User" and m == "POST":
                j["user"], j["pass"] = data["Name"], data["Password"]
            if path == "/Startup/Complete":
                j["wizard"] = True
            return self.send(204) if m == "POST" else self.send(200, {"Name": "", "Password": ""})
        if path == "/Users/AuthenticateByName":
            if data.get("Username") == j["user"] and data.get("Pw") == j["pass"]:
                return self.send(200, {"AccessToken": "jftoken"})
            return self.send(401, {})
        if 'Token="jftoken"' not in auth:
            return self.send(401, {})
        if path == "/Auth/Keys":
            if m == "POST":
                j["keys"].append({"AccessToken": "jfkey%d" % (len(j["keys"]) + 1), "AppName": qs.get("app", "")})
                return self.send(204)
            return self.send(200, {"Items": j["keys"], "TotalRecordCount": len(j["keys"])})
        if path == "/Plugins":
            return self.send(200, [{"Name": n, "Version": v} for n, v in j["plugins"]])
        if path == "/Packages":
            return self.send(200, [
                {"name": "Open Subtitles", "guid": "g-os", "versions": [{"version": "1.0.0", "timestamp": "2020-01-01"}, {"version": "2.0.0", "timestamp": "2021-01-01"}]},
                {"name": "Playback Reporting", "guid": "g-pr", "versions": [{"version": "3.0.0", "timestamp": "2022-01-01"}]},
                {"name": "Third Party Thing", "guid": "g-tp", "versions": [{"version": "0.1", "timestamp": "2023-01-01"}]},
            ])
        if path.startswith("/Packages/Installed/"):
            name = urllib.parse.unquote(path.split("/Packages/Installed/")[1])
            j["installs"].append({"name": name, "guid": qs.get("assemblyGuid"), "version": qs.get("version")})
            j["plugins"].append([name, qs.get("version")])
            return self.send(204)
        if path == "/System/Configuration/encoding":
            if m == "GET":
                return self.send(200, j["encoding"])
            j["encoding"] = data
            j["encoding_posts"] += 1
            return self.send(204)
        if path == "/System/Configuration":
            if m == "GET":
                return self.send(200, j["config"])
            j["config"] = data
            return self.send(204)
        if path == "/System/Restart":
            j["restarts"] += 1
            return self.send(204)
        if path == "/Library/VirtualFolders":
            if m == "GET":
                return self.send(200, [{"Name": x["name"], "CollectionType": x["type"], "ItemId": "lib%d" % i,
                                        "LibraryOptions": x.get("options", {"EnableRealtimeMonitor": True})} for i, x in enumerate(j["libraries"])])
            j["libraries"].append({"name": qs["name"], "type": qs["collectionType"], "path": qs["paths"],
                                   "options": dict({"EnableRealtimeMonitor": True}, **(data.get("LibraryOptions") or {}))})
            return self.send(204)
        if path == "/Library/VirtualFolders/LibraryOptions" and m == "POST":
            i = int(data["Id"][3:])
            j["libraries"][i]["options"] = data["LibraryOptions"]; j["optposts"] = j.get("optposts", 0) + 1
            return self.send(204)
        if path == "/Library/Refresh":
            return self.send(204)
        return self.send(404, {})


if __name__ == "__main__":
    dump()
    # bind every port first: a port already taken (another program, an earlier mock) must stop the
    # tests with a clear message, not let them talk to whatever is listening there
    servers = []
    for a, p in PORTS.items():
        try:
            servers.append(ThreadingHTTPServer(("127.0.0.1", p), type("H_" + a, (H,), {"app": a})))
        except OSError as e:
            print(f"mock: cannot listen on 127.0.0.1:{p} for {a}: {e}", file=sys.stderr, flush=True)
            sys.exit(1)
    for srv in servers:
        threading.Thread(target=srv.serve_forever, daemon=True).start()
    print("mock ready", flush=True)
    threading.Event().wait()
