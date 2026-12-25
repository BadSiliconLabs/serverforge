"""medialib's catalog: the titles you care about, not only the files you have.

Statuses
  have         the file is in the library
  wanted       asked for: "pending" until handed over, then "added" (being searched / downloaded)
  known        it exists and is recorded; you chose not to download it
  unavailable  wanted, but nothing arrived for MEDIALIB_UNAVAILABLE_DAYS (still monitored)
  not found / error   could not be handed over (ambiguous title, app down...): the note says why

Where titles come from: you (CLI, dashboard, MCP), Jellyseerr's requests, film collections (the rest of
a series you own) and franchises. Movies and shows go through Jellyseerr when it is installed (one
request list for everyone), else straight to Radarr/Sonarr; albums to Lidarr.

Metadata (search, collections, franchises) from TMDB with MEDIALIB_TMDB_KEY, else from Jellyseerr
(which serves TMDB's data, no key needed), else from the *arr apps' lookups.
Part of serverforge (AGPL-3.0-or-later). Standard library only.
"""
import json
import os
import shutil
import subprocess
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

APPS = {"movie": ("radarr", 7878, "/api/v3", "movie"), "show": ("sonarr", 8989, "/api/v3", "series"),
        "album": ("lidarr", 8686, "/api/v1", "album")}
# a status only moves "up" by itself (have beats wanted beats known); you can always set it
RANK = {"have": 6, "added": 5, "pending": 5, "unavailable": 4, "not found": 3, "error": 3, "known": 1}
SHOWN = {"pending": "wanted", "added": "wanted"}
POSTER = "https://image.tmdb.org/t/p/w185"
ID_RE = r"(tmdb|tvdb):\d+|lidarr:[0-9a-f-]{36}|[0-9a-f-]{36}"


def db():  # replaced by medialib with its own (one database, one schema)
    raise RuntimeError("catalog.db is set by medialib")


def migrate(c):
    cols = {r[1] for r in c.execute("PRAGMA table_info(wanted)")}
    for col, typ in (("source", "TEXT"), ("requested_by", "TEXT"), ("released", "TEXT"), ("poster", "TEXT"),
                     ("collection", "TEXT"), ("collection_name", "TEXT"), ("wanted_at", "REAL"), ("seerr_id", "INTEGER")):
        if col not in cols:
            c.execute(f"ALTER TABLE wanted ADD COLUMN {col} {typ}")
    c.execute("CREATE TABLE IF NOT EXISTS checked (what TEXT PRIMARY KEY, at REAL)")
    c.execute("CREATE INDEX IF NOT EXISTS wanted_ids ON wanted(kind, tmdb, tvdb, mbid)")


def norm(s):
    return re.sub(r"[^a-z0-9]+", " ", (s or "").lower().replace("&", "and")).strip()


def year_of(date):
    return int(date[:4]) if date and str(date)[:4].isdigit() else None


# ---------------------------------------------------------------- the apps

def _key_from_xml(app):
    cfg = os.path.join(os.environ.get("MEDIA_CONFIG_ROOT", "/srv/appdata"), app, "config.xml")
    try:
        m = re.search(r"<ApiKey>([^<]+)</ApiKey>", open(cfg, encoding="utf-8").read())
        return m.group(1) if m else ""
    except OSError:
        return ""


def arr_conn(app, port, base):
    """URL and API key of an *arr app: MEDIALIB_<APP>_URL/_KEY, else 127.0.0.1 and its own config.xml"""
    url = os.environ.get(f"MEDIALIB_{app.upper()}_URL", f"http://127.0.0.1:{port}").rstrip("/") + base
    return url, os.environ.get(f"MEDIALIB_{app.upper()}_KEY", "") or _key_from_xml(app)


def http(url, key, method="GET", body=None, header="X-Api-Key"):
    req = urllib.request.Request(url, method=method, data=json.dumps(body).encode() if body is not None else None,
                                 headers={header: key, "Content-Type": "application/json", "Accept": "application/json"})
    with urllib.request.urlopen(req, timeout=60) as r:
        raw = r.read()
    return json.loads(raw) if raw else None


def arr_call(url, key, method, path, body=None):
    return http(url + path, key, method, body)


def seerr():
    """Jellyseerr's API (url, key), or None: MEDIALIB_JELLYSEERR=no turns the connection off"""
    if os.environ.get("MEDIALIB_JELLYSEERR", "yes").lower() in ("no", "0", "off", "false"):
        return None
    url = os.environ.get("MEDIALIB_JELLYSEERR_URL", "http://127.0.0.1:5055").rstrip("/") + "/api/v1"
    key = os.environ.get("MEDIALIB_JELLYSEERR_KEY", "")
    if not key:
        f = os.path.join(os.environ.get("MEDIA_CONFIG_ROOT", "/srv/appdata"), "jellyseerr", "settings.json")
        try:
            key = (json.load(open(f, encoding="utf-8")).get("main") or {}).get("apiKey", "")
        except (OSError, ValueError):
            key = ""
    return (url, key) if key else None


def seerr_call(method, path, body=None):
    s = seerr()
    return http(s[0] + path, s[1], method, body)


def tmdb_get(path, params=None):
    """TMDB's API with the user's key: a v4 read token (long, eyJ...) as a header, or a v3 key"""
    key = os.environ.get("MEDIALIB_TMDB_KEY", "")
    base = os.environ.get("MEDIALIB_TMDB_URL", "https://api.themoviedb.org/3")
    params = dict(params or {}, language=os.environ.get("MEDIALIB_TMDB_LANG", "en-US"))
    headers = {"Accept": "application/json"}
    if len(key) > 40:
        headers["Authorization"] = "Bearer " + key
    else:
        params["api_key"] = key
    req = urllib.request.Request(base + path + "?" + urllib.parse.urlencode(params), headers=headers)
    with urllib.request.urlopen(req, timeout=20) as r:
        return json.loads(r.read())


def meta_source():
    if os.environ.get("MEDIALIB_TMDB_KEY"):
        return "tmdb"
    return "seerr" if seerr() else "arr"


# ---------------------------------------------------------------- metadata (one shape, three sources)

def meta(kind, title, date=None, tmdb=None, tvdb=None, poster=None, overview="", **more):
    d = {"kind": kind, "title": title, "year": year_of(date), "released": (date or "")[:10] or None,
         "tmdb": str(tmdb) if tmdb else None, "tvdb": str(tvdb) if tvdb else None, "poster": poster,
         "overview": (overview or "")[:400]}
    d.update(more)
    return d


def m_tmdb(r, kind=None):
    kind = kind or ("show" if r.get("media_type") == "tv" or "first_air_date" in r else "movie")
    return meta(kind, r.get("title") or r.get("name"), r.get("release_date") or r.get("first_air_date"), tmdb=r.get("id"),
                poster=POSTER + r["poster_path"] if r.get("poster_path") else None, overview=r.get("overview"))


def m_seerr(r):
    kind = "show" if r.get("mediaType") == "tv" or "firstAirDate" in r else "movie"
    return meta(kind, r.get("title") or r.get("name"), r.get("releaseDate") or r.get("firstAirDate"), tmdb=r.get("id"),
                tvdb=(r.get("externalIds") or {}).get("tvdbId"), poster=POSTER + r["posterPath"] if r.get("posterPath") else None,
                overview=r.get("overview"))


def _img(images, *kinds):
    for k in kinds:
        for i in images or []:
            if i.get("coverType") == k and (i.get("remoteUrl") or i.get("url", "").startswith("http")):
                return i.get("remoteUrl") or i.get("url")
    return None


def search_meta(kind, text):
    """titles matching TEXT, from the best source here"""
    src = meta_source()
    if kind in ("movie", "show") and src == "tmdb":
        data = tmdb_get("/search/movie" if kind == "movie" else "/search/tv", {"query": text, "include_adult": "false"})
        return [m_tmdb(r, kind) for r in (data.get("results") or [])[:20]]
    if kind in ("movie", "show") and src == "seerr":
        data = seerr_call("GET", "/search?page=1&query=" + urllib.parse.quote(text))
        want_t = "movie" if kind == "movie" else "tv"
        return [m_seerr(r) for r in (data.get("results") or []) if r.get("mediaType") == want_t][:20]
    app, port, base, coll = APPS[kind]
    url, key = arr_conn(app, port, base)
    if not key:
        raise ValueError(f"{app} is not set up here (and neither Jellyseerr nor MEDIALIB_TMDB_KEY)")
    out = []
    for r in (arr_call(url, key, "GET", f"/{coll}/lookup?term=" + urllib.parse.quote(text)) or [])[:20]:
        if kind == "album":
            a = r.get("artist") or {}
            out.append(meta("album", r.get("title"), r.get("releaseDate"), poster=_img(r.get("images"), "cover", "disc") or _img(a.get("images"), "poster"),
                            overview=r.get("overview"), artist=a.get("artistName"), mbid=r.get("foreignAlbumId")))
        else:
            out.append(meta(kind, r.get("title"), f"{r['year']}-01-01" if r.get("year") else None, tmdb=r.get("tmdbId"), tvdb=r.get("tvdbId"),
                            poster=_img(r.get("images"), "poster"), overview=r.get("overview")))
    return out


def movie_details(tmdb):
    """(metadata, {"id", "name"} of its collection or None)"""
    src = meta_source()
    if src == "tmdb":
        r = tmdb_get(f"/movie/{tmdb}")
        col = r.get("belongs_to_collection")
        return m_tmdb(r, "movie"), ({"id": str(col["id"]), "name": col.get("name")} if col else None)
    if src == "seerr":
        r = seerr_call("GET", f"/movie/{tmdb}")
        col = r.get("collection")
        return m_seerr(dict(r, mediaType="movie")), ({"id": str(col["id"]), "name": col.get("name")} if col else None)
    return None, None


def show_details(tmdb):
    if meta_source() == "tmdb":
        r = tmdb_get(f"/tv/{tmdb}", {"append_to_response": "external_ids"})
        m = m_tmdb(r, "show")
        m["tvdb"] = str((r.get("external_ids") or {}).get("tvdb_id") or "") or None
    else:
        r = seerr_call("GET", f"/tv/{tmdb}")
        m = m_seerr(dict(r, mediaType="tv"))
    m["seasons"] = [s.get("season_number", s.get("seasonNumber")) for s in r.get("seasons") or []
                    if (s.get("season_number", s.get("seasonNumber")) or 0) > 0]
    return m


def collection_parts(cid):
    if meta_source() == "tmdb":
        r = tmdb_get(f"/collection/{cid}")
        return r.get("name"), [m_tmdb(p, "movie") for p in r.get("parts") or []]
    r = seerr_call("GET", f"/collection/{cid}")
    return r.get("name"), [m_seerr(dict(p, mediaType="movie")) for p in r.get("parts") or []]


# ---------------------------------------------------------------- what you have, what is on the list

class Owned:
    """what the library holds, looked up once per request"""
    def __init__(self, c):
        self.tmdb = {r[0] for r in c.execute("SELECT DISTINCT tmdb FROM items WHERE tmdb IS NOT NULL AND tmdb != ''")}
        self.tvdb = {r[0] for r in c.execute("SELECT DISTINCT tvdb FROM items WHERE tvdb IS NOT NULL AND tvdb != ''")}
        self.mbid = {r[0] for r in c.execute("SELECT DISTINCT mbid FROM items WHERE mbid IS NOT NULL AND mbid != ''")}
        self.shows = {norm(r[0]) for r in c.execute("SELECT DISTINCT show FROM items WHERE kind = 'episode' AND show IS NOT NULL")}
        self.movies = {(norm(r[0]), r[1]) for r in c.execute("SELECT DISTINCT title, year FROM items WHERE kind = 'movie'")}

    def has(self, m):
        k = m.get("kind")
        if k == "movie":
            return (m.get("tmdb") in self.tmdb) or (norm(m.get("title")), m.get("year")) in self.movies
        if k == "show":
            return (m.get("tvdb") in self.tvdb) or norm(m.get("title")) in self.shows
        return m.get("mbid") in self.mbid


def find_title(c, kind, m):
    for col in ("tmdb", "tvdb", "mbid"):
        if m.get(col):
            r = c.execute(f"SELECT * FROM wanted WHERE kind = ? AND {col} = ?", (kind, str(m[col]))).fetchone()
            if r:
                return dict(r)
    return None


def annotate(c, items, owned=None):
    owned = owned or Owned(c)
    for m in items:
        row = find_title(c, m["kind"], m)
        m["status"] = "have" if owned.has(m) else (SHOWN.get(row["status"], row["status"]) if row else None)
        m["entry"] = row["id"] if row else None
        m["want"] = (f"tmdb:{m['tmdb']}" if m.get("tmdb") else f"tvdb:{m['tvdb']}" if m.get("tvdb") else m.get("mbid"))
    return items


def upsert(c, m, status, source=None, requested_by=None, force=False, note=None):
    """the title in the catalog, created or brought up to date; returns its id"""
    row = find_title(c, m["kind"], m)
    now = time.time()
    if row:
        new = status if force or RANK.get(status, 0) > RANK.get(row["status"], 0) else row["status"]
        c.execute("""UPDATE wanted SET status = ?, title = COALESCE(?, title), year = COALESCE(year, ?), released = COALESCE(?, released),
                     poster = COALESCE(?, poster), tmdb = COALESCE(tmdb, ?), tvdb = COALESCE(tvdb, ?), mbid = COALESCE(mbid, ?),
                     collection = COALESCE(?, collection), collection_name = COALESCE(?, collection_name),
                     source = COALESCE(source, ?), requested_by = COALESCE(?, requested_by), note = COALESCE(?, note),
                     wanted_at = CASE WHEN ? IN ('pending', 'added') AND wanted_at IS NULL THEN ? ELSE wanted_at END, updated = ?
                     WHERE id = ?""",
                  (new, m.get("title"), m.get("year"), m.get("released"), m.get("poster"), m.get("tmdb"), m.get("tvdb"), m.get("mbid"),
                   m.get("collection"), m.get("collection_name"), source, requested_by, note if new == status else None, new, now, now, row["id"]))
        return row["id"]
    q = f"tmdb:{m['tmdb']}" if m.get("tmdb") else f"tvdb:{m['tvdb']}" if m.get("tvdb") else (m.get("mbid") or m.get("title"))
    cur = c.execute("""INSERT INTO wanted (kind, query, year, artist, status, title, tmdb, tvdb, mbid, released, poster, collection,
                       collection_name, source, requested_by, note, added, updated, wanted_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)""",
                    (m["kind"], q, m.get("year"), m.get("artist"), status, m.get("title"), m.get("tmdb"), m.get("tvdb"), m.get("mbid"),
                     m.get("released"), m.get("poster"), m.get("collection"), m.get("collection_name"), source, requested_by, note,
                     now, now, now if status in ("pending", "added") else None))
    return cur.lastrowid


# ---------------------------------------------------------------- choosing the right title

def pick(kind, w, results):
    """the result that IS the wanted title, or None (with a guess nobody asked for, we would download
    the wrong thing): an id query, or the only result with the same title (and year, when given)"""
    q = w["query"].strip()
    if re.fullmatch(ID_RE, q) and results:
        return results[0]
    want_t, want_y, want_a = norm(q), w.get("year"), norm(w.get("artist"))
    hits = []
    for r in results:
        t = norm(r.get("title"))
        if kind == "album":
            a = norm((r.get("artist") or {}).get("artistName") if isinstance(r.get("artist"), dict) else r.get("artist") or r.get("artistName"))
            if t == want_t and (not want_a or a == want_a):
                hits.append(r)
        elif t == want_t and (not want_y or r.get("year") == want_y):
            hits.append(r)
    return hits[0] if len(hits) == 1 else None


def describe(r):
    if isinstance(r.get("artist"), dict):
        return f"{r['artist'].get('artistName', '?')} - {r.get('title')}"
    if r.get("artist"):
        return f"{r['artist']} - {r.get('title')}"
    return f"{r.get('title')} ({r.get('year') or '?'})"


def resolve(kind, query, year=None, artist=None):
    """(metadata, None) for an unambiguous title or id, else (None, candidates)"""
    q = query.strip()
    m = re.fullmatch(r"tmdb:(\d+)", q)
    if m and kind == "movie" and meta_source() in ("tmdb", "seerr"):
        return movie_details(m.group(1))[0], None
    if m and kind == "show" and meta_source() in ("tmdb", "seerr"):
        return show_details(m.group(1)), None
    results = search_meta(kind, f"{artist} {q}" if kind == "album" and artist and not re.fullmatch(ID_RE, q) else q)
    r = pick(kind, {"query": q, "year": year, "artist": artist}, results)
    return (r, None) if r else (None, results[:3])


# ---------------------------------------------------------------- handing titles over

def fill(c, w, m):
    """what a lookup found, into THIS entry (a second entry for the same title would be a duplicate)"""
    c.execute("""UPDATE wanted SET title = COALESCE(?, title), year = COALESCE(year, ?), released = COALESCE(?, released),
                 poster = COALESCE(?, poster), tmdb = COALESCE(tmdb, ?), tvdb = COALESCE(tvdb, ?) WHERE id = ?""",
              (m.get("title"), m.get("year"), m.get("released"), m.get("poster"), m.get("tmdb"), m.get("tvdb"), w["id"]))


def via_seerr(c, w):
    """request a movie or show in Jellyseerr; (status, note) or None when it cannot be done there"""
    tmdb = w.get("tmdb") or (re.fullmatch(r"tmdb:(\d+)", w["query"]) or [None, None])[1]
    if not tmdb:
        if re.fullmatch(ID_RE, w["query"]):
            return None   # a tvdb id: Sonarr takes those directly
        r, cands = resolve(w["kind"], w["query"], w.get("year"))
        if not r:
            return "not found", ("did you mean: " + "; ".join(describe(x) for x in cands) + " (add it again with the year, or by id)") if cands else "nothing found for it"
        tmdb = r["tmdb"]
        fill(c, w, r)
    body = {"mediaType": "movie", "mediaId": int(tmdb)}
    if w["kind"] == "show":
        d = show_details(tmdb)
        fill(c, w, d)
        body = {"mediaType": "tv", "mediaId": int(tmdb), "seasons": d.get("seasons") or [1]}
    try:
        res = seerr_call("POST", "/request", body) or {}
        c.execute("UPDATE wanted SET seerr_id = ?, tmdb = COALESCE(tmdb, ?) WHERE id = ?", (res.get("id"), str(tmdb), w["id"]))
        return "added", "requested in Jellyseerr" + (" (waiting for approval)" if res.get("status") == 1 else "")
    except urllib.error.HTTPError as e:
        if e.code == 409:
            c.execute("UPDATE wanted SET tmdb = COALESCE(tmdb, ?) WHERE id = ?", (str(tmdb), w["id"]))
            return "added", "already requested in Jellyseerr"
        raise


def via_arr(c, w):
    kind = w["kind"]
    app, port, base, coll = APPS[kind]
    url, key = arr_conn(app, port, base)
    if not key:
        return "error", f"{app} is not set up here (no API key)"
    q = w["query"]
    if kind == "show" and re.fullmatch(r"tmdb:\d+", q) and w.get("tvdb"):
        q = f"tvdb:{w['tvdb']}"
    elif kind == "show" and re.fullmatch(r"tmdb:\d+", q):
        try:
            tv = show_details(q[5:]).get("tvdb")
        except Exception:
            tv = None
        if not tv:
            return "error", "Sonarr adds shows by their TVDB id, and none is known for this one"
        q = f"tvdb:{tv}"
    term = q if kind != "album" or not w.get("artist") else f"{w['artist']} {q}"
    if kind == "album" and re.fullmatch(r"[0-9a-f-]{36}", term):
        term = "lidarr:" + term
    results = arr_call(url, key, "GET", f"/{coll}/lookup?term=" + urllib.parse.quote(term)) or []
    r = pick(kind, dict(w, query=q), results)
    if not r:
        cands = "; ".join(describe(x) for x in results[:3])
        return "not found", ("did you mean: " + cands + " (add it again with --year, or by id)") if cands else f"{app} found nothing for it"
    c.execute("UPDATE wanted SET title = ?, tmdb = COALESCE(tmdb, ?), tvdb = COALESCE(tvdb, ?), mbid = COALESCE(mbid, ?) WHERE id = ?",
              (r.get("title"), str(r.get("tmdbId") or "") or None, str(r.get("tvdbId") or "") or None, r.get("foreignAlbumId"), w["id"]))
    if r.get("id"):   # already in the *arr app (it monitors it, or you chose not to)
        c.execute("UPDATE wanted SET arr_id = ? WHERE id = ?", (r["id"], w["id"]))
        return "added", f"already in {app}"
    profiles = arr_call(url, key, "GET", "/qualityprofile") or []
    roots = arr_call(url, key, "GET", "/rootfolder") or []
    if not profiles or not roots:
        return "error", f"{app} has no quality profile or root folder yet"
    prof = next((p for p in profiles if p.get("name") == os.environ.get("MEDIALIB_QUALITY", "")), profiles[0])
    body = dict(r, qualityProfileId=prof["id"], rootFolderPath=roots[0]["path"], monitored=True)
    if kind == "movie":
        body.update(minimumAvailability="released", addOptions={"searchForMovie": True})
    elif kind == "show":
        body.update(seasonFolder=True, addOptions={"monitor": "all", "searchForMissingEpisodes": True})
    else:
        meta_p = arr_call(url, key, "GET", "/metadataprofile") or [{"id": 1}]
        artist = dict(r.get("artist") or {}, qualityProfileId=prof["id"], metadataProfileId=meta_p[0]["id"],
                      rootFolderPath=roots[0]["path"], monitored=True, addOptions={"monitor": "none"})
        body.update(artist=artist, addOptions={"searchForNewAlbum": True})
    added = arr_call(url, key, "POST", f"/{coll}", body) or {}
    c.execute("UPDATE wanted SET arr_id = ? WHERE id = ?", (added.get("id"), w["id"]))
    return "added", f"{app} is searching for {describe(r)}"


def hand_over(c, w):
    if w["kind"] in ("movie", "show") and seerr():
        r = via_seerr(c, w)
        if r:
            return r
    return via_arr(c, w)


def pull_seerr(c):
    """Jellyseerr's requests, onto the list (it hands them to Radarr/Sonarr itself)"""
    if not seerr():
        return []
    out = []
    data = seerr_call("GET", "/request?take=100&skip=0&filter=all&sort=added") or {}
    for r in data.get("results") or []:
        if r.get("status") == 3:   # declined
            continue
        media = r.get("media") or {}
        tmdb, kind = media.get("tmdbId"), ("show" if r.get("type") == "tv" else "movie")
        if not tmdb:
            continue
        who = (r.get("requestedBy") or {}).get("displayName") or (r.get("requestedBy") or {}).get("username")
        row = find_title(c, kind, {"tmdb": str(tmdb)})
        if row and row.get("source") == "jellyseerr" and row["status"] in ("added", "have"):
            continue
        try:
            m = movie_details(tmdb)[0] if kind == "movie" else show_details(tmdb)
        except Exception:
            m = None
        m = m or meta(kind, f"tmdb:{tmdb}", tmdb=tmdb)
        if media.get("tvdbId"):
            m["tvdb"] = str(media["tvdbId"])
        note = f"requested in Jellyseerr{' by ' + who if who else ''}" + (" (waiting for approval)" if r.get("status") == 1 else "")
        upsert(c, m, "added", source="jellyseerr", requested_by=who, note=note)
        c.execute("UPDATE wanted SET seerr_id = COALESCE(seerr_id, ?) WHERE kind = ? AND tmdb = ?", (r.get("id"), kind, str(tmdb)))
        if not row:
            out.append(f"{m['title']}: from Jellyseerr{' (' + who + ')' if who else ''}")
    return out


def collections(c, limit=None, force=False):
    """the rest of each film series you own, as "known" (and the owned ones as "have"), at most `limit`
    movies looked up per run, each again after 30 days"""
    out, limit = [], limit or int(os.environ.get("MEDIALIB_COLLECTIONS_PER_RUN", "40"))
    src = meta_source()
    owned = Owned(c)
    if src == "arr":   # no TMDB, no Jellyseerr: Radarr knows the collections of the movies it has
        url, key = arr_conn("radarr", 7878, "/api/v3")
        if not key:
            return out
        try:
            cols = arr_call(url, key, "GET", "/collection") or []
        except Exception:
            return out
        for col in cols:
            movies = [meta("movie", x.get("title"), f"{x['year']}-01-01" if x.get("year") else None, tmdb=x.get("tmdbId"),
                           poster=_img(x.get("images"), "poster"), collection=str(col.get("tmdbId")), collection_name=col.get("title"))
                      for x in col.get("movies") or []]
            if any(owned.has(m) for m in movies):
                for m in movies:
                    if not find_title(c, "movie", m) or owned.has(m):
                        upsert(c, m, "have" if owned.has(m) else "known", source="collection")
        c.commit()
        return out
    now, cache = time.time(), {}
    todo = [t for t in sorted(owned.tmdb)
            if force or not c.execute("SELECT 1 FROM checked WHERE what = ? AND at > ?", (f"movie:{t}", now - 30 * 86400)).fetchone()][:limit]
    for t in todo:
        try:
            m, col = movie_details(t)
        except Exception:
            continue
        c.execute("INSERT OR REPLACE INTO checked (what, at) VALUES (?, ?)", (f"movie:{t}", now))
        if not col:
            continue
        if col["id"] not in cache:
            try:
                cache[col["id"]] = collection_parts(col["id"])
            except Exception:
                continue
        name, parts = cache[col["id"]]
        for p in parts + ([m] if m else []):
            p.update(collection=col["id"], collection_name=name or col.get("name"))
            had = find_title(c, "movie", p)
            upsert(c, p, "have" if owned.has(p) else "known", source="collection")
            if not had and not owned.has(p):
                out.append(f"{p['title']} ({p.get('year') or '?'}): known ({name})")
    c.commit()
    return out


def check_arrivals(c, arrived=None):
    """titles now in the library become "have"; the ones somebody asked for go into ARRIVED (a list)"""
    out, owned, now = [], Owned(c), time.time()
    days = float(os.environ.get("MEDIALIB_UNAVAILABLE_DAYS", "30"))
    for w in [dict(r) for r in c.execute("SELECT * FROM wanted WHERE status IN ('added', 'known', 'unavailable', 'not found')")]:
        if owned.has(w):
            c.execute("UPDATE wanted SET status = 'have', note = 'in the library', updated = ? WHERE id = ?", (now, w["id"]))
            out.append(f"{w['title'] or w['query']}: have")
            if arrived is not None and w["status"] in ("added", "unavailable"):   # asked for, not just known
                arrived.append(w)
        elif w["status"] == "added" and w.get("wanted_at") and now - w["wanted_at"] > days * 86400:
            c.execute("UPDATE wanted SET status = 'unavailable', note = ?, updated = ? WHERE id = ?",
                      (f"nothing arrived in {int(days)} days (still monitored)", now, w["id"]))
            out.append(f"{w['title'] or w['query']}: unavailable")
    return out


def sync(c):
    out = []
    try:
        out += pull_seerr(c)
    except Exception as e:
        out.append(f"Jellyseerr: could not read its requests ({type(e).__name__}: {e})")
    for w in [dict(r) for r in c.execute("SELECT * FROM wanted WHERE status IN ('pending', 'error')")]:
        try:
            status, note = hand_over(c, w)
        except Exception as e:  # one title must not stop the others
            status, note = "error", f"{type(e).__name__}: {e}"
        c.execute("UPDATE wanted SET status = ?, note = ?, updated = ?, wanted_at = COALESCE(wanted_at, ?) WHERE id = ?",
                  (status, note, time.time(), time.time(), w["id"]))
        out.append(f"{w['title'] or w['query']}: {status} ({note})")
    arrived = []
    out += check_arrivals(c, arrived)
    # film series: once a day, a few at a time
    last = c.execute("SELECT at FROM checked WHERE what = 'collections-run'").fetchone()
    if os.environ.get("MEDIALIB_COLLECTIONS", "yes").lower() not in ("no", "0", "off") and (not last or time.time() - last[0] > 86400):
        c.execute("INSERT OR REPLACE INTO checked (what, at) VALUES ('collections-run', ?)", (time.time(),))
        try:
            out += collections(c)
        except Exception as e:
            out.append(f"collections: {type(e).__name__}: {e}")
    c.commit()
    if arrived:
        note = notify_arrivals(arrived)
        if note:
            out.append(note)
    return out


def notify_arrivals(rows):
    """one message (ntfy, Telegram, e-mail: the notify module's sf-notify) for the titles that just arrived"""
    if os.environ.get("MEDIALIB_NOTIFY", "yes").lower() in ("no", "0", "off"):
        return None
    cmd = os.environ.get("MEDIALIB_NOTIFY_CMD") or shutil.which("sf-notify") or ("/usr/local/bin/sf-notify" if os.path.exists("/usr/local/bin/sf-notify") else None)
    if not cmd:
        return None

    def name(w):
        t = w.get("title") or w.get("query")
        return f"{t} ({w['year']})" if w.get("year") else t

    def who(w):
        by = w.get("requested_by")
        return f" (asked by {by})" if by else ""
    if len(rows) == 1:
        title, msg = "Arrived", f"{name(rows[0])} is in the library{who(rows[0])}."
    else:
        title = f"{len(rows)} titles arrived"
        msg = "\n".join(f"- {name(w)}{who(w)}" for w in rows[:30]) + (f"\n... and {len(rows) - 30} more" if len(rows) > 30 else "")
    try:
        subprocess.run([cmd, "-t", title, "-T", "movie_camera", msg], capture_output=True, timeout=60, stdin=subprocess.DEVNULL)
    except (OSError, subprocess.TimeoutExpired) as e:
        return f"notify: could not send the arrival message ({e})"
    return f"notify: {title.lower()}"


# ---------------------------------------------------------------- what you do with it

def want(c, query, kind="movie", year=None, artist=None):
    if kind not in APPS:
        raise ValueError("kind: movie, show or album")
    query = (query or "").strip()
    if not query or len(query) > 200:
        raise ValueError("a title (or tmdb:ID, tvdb:ID, an album's MusicBrainz id)")
    if kind == "album" and not artist and not re.fullmatch(r"(lidarr:)?[0-9a-f-]{36}", query):
        raise ValueError("an album needs --artist (or its MusicBrainz id)")
    m = re.fullmatch(r"(tmdb|tvdb):(\d+)", query)
    if m:   # by id: the same title, whatever status it has now, becomes wanted
        row = find_title(c, kind, {m.group(1): m.group(2)})
        if row:
            if row["status"] in ("known", "not found", "error", "unavailable"):
                c.execute("UPDATE wanted SET status = 'pending', note = NULL, wanted_at = NULL, updated = ? WHERE id = ?", (time.time(), row["id"]))
                c.commit()
            return row["id"]
    dup = c.execute("SELECT id FROM wanted WHERE kind = ? AND lower(query) = lower(?) AND COALESCE(year, 0) = COALESCE(?, 0) AND status != 'have'",
                    (kind, query, year)).fetchone()
    if dup:
        return dup[0]
    cur = c.execute("INSERT INTO wanted (kind, query, year, artist, status, source, added, updated) VALUES (?, ?, ?, ?, 'pending', 'you', ?, ?)",
                    (kind, query, year, artist, time.time(), time.time()))
    c.commit()
    return cur.lastrowid


def know(c, query, kind="movie", year=None, artist=None):
    """record a title without downloading it; (id, None) or (None, candidates)"""
    if kind not in APPS:
        raise ValueError("kind: movie, show or album")
    r, cands = resolve(kind, (query or "").strip(), year, artist)
    if not r:
        return None, cands
    rid = upsert(c, r, "known", source="you")
    c.commit()
    return rid, None


def set_status(c, entry, status):
    """you decide: an entry becomes wanted (handed over at the next sync) or known (not downloaded)"""
    row = c.execute("SELECT * FROM wanted WHERE id = ?", (int(entry),)).fetchone()
    if not row:
        raise ValueError("no such entry")
    if status == "wanted":
        if row["status"] in ("pending", "added", "have"):
            return dict(row)
        c.execute("UPDATE wanted SET status = 'pending', note = NULL, wanted_at = NULL, updated = ? WHERE id = ?", (time.time(), row["id"]))
    elif status == "known":
        note = None
        if row["status"] == "added":
            note = "already handed over: remove it in " + ("Jellyseerr" if row["seerr_id"] else APPS[row["kind"]][0]) + " to stop the download"
        c.execute("UPDATE wanted SET status = 'known', note = ?, updated = ? WHERE id = ?", (note, time.time(), row["id"]))
    else:
        raise ValueError("status: wanted or known")
    c.commit()
    return dict(c.execute("SELECT * FROM wanted WHERE id = ?", (row["id"],)).fetchone())


def titles(c, status=None):
    where, params = "1", ()
    if status == "wanted":
        where = "status IN ('pending', 'added')"
    elif status in ("have", "known", "unavailable", "not found", "error"):
        where, params = "status = ?", (status,)
    rs = [dict(r) for r in c.execute(f"SELECT * FROM wanted WHERE {where} ORDER BY status = 'have', COALESCE(released, ''), added DESC", params)]
    for r in rs:
        r["shown"] = SHOWN.get(r["status"], r["status"])
    return rs


def wanted_rows(c):
    return titles(c)


def related(c, query, kind="movie"):
    """the series a movie belongs to (with what you have), or a show's seasons"""
    q = (query or "").strip()
    if kind == "show":
        url, key = arr_conn("sonarr", 8989, "/api/v3")
        series = arr_call(url, key, "GET", "/series") if key else []
        s = next((x for x in series or [] if norm(x.get("title")) == norm(q) or f"tvdb:{x.get('tvdbId')}" == q), None)
        if not s:
            raise ValueError("not a show Sonarr has")
        seasons = [{"season": x["seasonNumber"], "have": (x.get("statistics") or {}).get("episodeFileCount", 0),
                    "of": (x.get("statistics") or {}).get("totalEpisodeCount", 0)} for x in s.get("seasons") or [] if x.get("seasonNumber")]
        return {"title": s.get("title"), "seasons": seasons}
    tmdb = (re.fullmatch(r"tmdb:(\d+)", q) or [None, None])[1]
    if not tmdb:
        row = c.execute("SELECT tmdb FROM items WHERE kind = 'movie' AND tmdb IS NOT NULL AND lower(title) = lower(?) ORDER BY year DESC", (q,)).fetchone() \
            or c.execute("SELECT tmdb FROM wanted WHERE kind = 'movie' AND tmdb IS NOT NULL AND (lower(title) = lower(?) OR lower(query) = lower(?))", (q, q)).fetchone()
        if row:
            tmdb = row[0]
        else:
            r, cands = resolve("movie", q)
            if not r:
                raise ValueError("which one? " + "; ".join(describe(x) for x in cands) if cands else "no such movie")
            tmdb = r["tmdb"]
    known = c.execute("SELECT collection, collection_name FROM wanted WHERE kind = 'movie' AND tmdb = ? AND collection IS NOT NULL", (str(tmdb),)).fetchone()
    if known:
        cid, name = known
    elif meta_source() in ("tmdb", "seerr"):
        _, col = movie_details(tmdb)
        if not col:
            return {"collection": None, "items": []}
        cid, name = col["id"], col["name"]
    else:
        return {"collection": None, "items": [], "note": "set MEDIALIB_TMDB_KEY (or install Jellyseerr) to look series up"}
    if meta_source() in ("tmdb", "seerr"):
        name, parts = collection_parts(cid)
    else:
        parts = [meta("movie", r["title"], r["released"] or (f"{r['year']}-01-01" if r["year"] else None), tmdb=r["tmdb"])
                 for r in c.execute("SELECT * FROM wanted WHERE collection = ?", (cid,))]
    parts.sort(key=lambda p: p.get("released") or "9999")
    return {"collection": name, "items": annotate(c, parts)}


def franchise_sources(name):
    """collections, keywords and companies called like NAME (TMDB, or Jellyseerr; Radarr's collections)"""
    out, n = [], norm(name)
    src = meta_source()
    if src == "tmdb":
        for kind, path in (("collection", "/search/collection"), ("keyword", "/search/keyword"), ("company", "/search/company")):
            for r in (tmdb_get(path, {"query": name}).get("results") or [])[:6]:
                out.append({"source": f"{kind}:{r['id']}", "kind": kind, "name": r.get("name")})
    elif src == "seerr":
        for kind, path in (("keyword", "/search/keyword"), ("company", "/search/company")):
            data = seerr_call("GET", f"{path}?page=1&query=" + urllib.parse.quote(name)) or {}
            for r in (data.get("results") or [])[:6]:
                out.append({"source": f"{kind}:{r['id']}", "kind": kind, "name": r.get("name")})
        # collections: from the movies called like it
        try:
            for r in (seerr_call("GET", "/search?page=1&query=" + urllib.parse.quote(name)).get("results") or [])[:5]:
                if r.get("mediaType") == "movie":
                    col = (seerr_call("GET", f"/movie/{r['id']}") or {}).get("collection")
                    if col and not any(o["source"] == f"collection:{col['id']}" for o in out):
                        out.append({"source": f"collection:{col['id']}", "kind": "collection", "name": col.get("name")})
        except Exception:
            pass
    else:
        url, key = arr_conn("radarr", 7878, "/api/v3")
        for col in (arr_call(url, key, "GET", "/collection") if key else []) or []:
            if n and n in norm(col.get("title")):
                out.append({"source": f"radarr:{col['id']}", "kind": "collection", "name": col.get("title")})

    def score(o):   # the name itself first; then a whole word of it ("(mcu)"); collections before keywords
        on = norm(o["name"])
        return (0 if on == n or on == f"{n} collection" else 1 if n in on.split() else 2 if n in on else 3,
                {"collection": 0, "keyword": 1, "company": 2}[o["kind"]])
    return sorted(out, key=score)


def franchise_items(source):
    kind, _, sid = source.partition(":")
    src = meta_source()
    if kind == "collection":
        return collection_parts(sid)[1]
    if kind == "radarr":
        url, key = arr_conn("radarr", 7878, "/api/v3")
        col = arr_call(url, key, "GET", f"/collection/{sid}") or {}
        return [meta("movie", x.get("title"), f"{x['year']}-01-01" if x.get("year") else None, tmdb=x.get("tmdbId"), poster=_img(x.get("images"), "poster"))
                for x in col.get("movies") or []]
    items = []
    if src == "tmdb":
        param = "with_keywords" if kind == "keyword" else "with_companies"
        for path, mkind, sort in (("/discover/movie", "movie", "primary_release_date.asc"), ("/discover/tv", "show", "first_air_date.asc")):
            for page in range(1, 4):
                data = tmdb_get(path, {param: sid, "sort_by": sort, "page": page, "include_adult": "false"})
                items += [m_tmdb(r, mkind) for r in data.get("results") or []]
                if page >= (data.get("total_pages") or 1):
                    break
    else:
        paths = ([f"/discover/movies?keywords={sid}", f"/discover/tv?keywords={sid}"] if kind == "keyword"
                 else [f"/discover/movies/studio/{sid}"])
        for path in paths:
            for page in range(1, 4):
                data = seerr_call("GET", f"{path}&page={page}" if "?" in path else f"{path}?page={page}") or {}
                items += [m_seerr(r) for r in data.get("results") or []]
                if page >= (data.get("totalPages") or 1):
                    break
    seen, out = set(), []
    for m in items:
        k = (m["kind"], m.get("tmdb"))
        if k not in seen and m.get("title"):
            seen.add(k)
            out.append(m)
    return out


def franchise(c, name, source=None):
    if not source:
        cands = franchise_sources(name)
        if not cands:
            raise ValueError(f"nothing called like '{name}' (a collection, keyword or studio)")
        source, chosen, alts = cands[0]["source"], cands[0]["name"], cands[1:8]
    else:
        chosen, alts = source, []
    items = franchise_items(source)
    items.sort(key=lambda m: m.get("released") or "9999")
    return {"name": chosen, "source": source, "alternatives": alts, "items": annotate(c, items)}


IMPORT_MAX = 1000


def parse_list(text):
    """a watchlist from elsewhere: [{query, year, kind}]. Understands IMDb list exports (CSV with Const,
    Title, Year, Title Type), Letterboxd exports (Date,Name,Year,Letterboxd URI), Trakt exports (JSON:
    [{"movie"|"show": {"title", "year", "ids": {"tmdb"}}}]) and plain lines ("Title (Year)", "Title")."""
    import csv
    import io
    text = (text or "").lstrip("\ufeff").strip()
    if not text:
        return []
    out = []
    if text[:1] in "[{":
        try:
            data = json.loads(text)
        except ValueError:
            data = None
        if isinstance(data, dict):
            data = data.get("items") or data.get("list") or []
        if isinstance(data, list):
            for it in data:
                if not isinstance(it, dict):
                    continue
                kind = "show" if "show" in it else "movie"
                m = it.get(kind) if isinstance(it.get(kind), dict) else it
                tmdb = str(((m.get("ids") or {}).get("tmdb")) or "")
                q = f"tmdb:{tmdb}" if tmdb.isdigit() else (m.get("title") or "").strip()
                if q:
                    out.append({"query": q, "year": m.get("year") if isinstance(m.get("year"), int) else None, "kind": kind, "title": m.get("title")})
            return out[:IMPORT_MAX]
    first = text.splitlines()[0]
    if "," in first and any(h in first for h in ("Const", "Letterboxd URI", "Name,Year", "Title,")):
        for r in csv.DictReader(io.StringIO(text)):
            title = (r.get("Title") or r.get("Name") or r.get("Original Title") or "").strip()
            if not title:
                continue
            y = (r.get("Year") or "").strip()
            tt = (r.get("Title Type") or r.get("Type") or "").lower()
            kind = "show" if tt.startswith("tv") and tt not in ("tvmovie", "tv movie", "tvspecial", "tv special") else "movie"
            out.append({"query": title, "year": int(y) if y.isdigit() else None, "kind": kind, "title": title})
        return out[:IMPORT_MAX]
    for line in text.splitlines():
        line = line.strip().lstrip("-*•").strip()
        if not line or line.startswith("#"):
            continue
        m = re.fullmatch(r"(.+?)\s*\((\d{4})\)\s*", line)
        title, year = (m.group(1), int(m.group(2))) if m else (line, None)
        out.append({"query": title[:200], "year": year, "kind": "movie", "title": title[:200]})
    return out[:IMPORT_MAX]


def import_list(c, text, status="wanted", kind=None, by=None):
    """a watchlist into the catalog: wanted (handed over by the next sync) or known (looked up now).
    Nothing is listed twice. {"listed": n, "already": n, "failed": [...]}"""
    if status not in ("wanted", "known"):
        raise ValueError("status: wanted or known")
    rows = parse_list(text)
    if not rows:
        raise ValueError("no titles found: an IMDb or Letterboxd CSV export, a Trakt JSON export, or one title per line")
    before = c.execute("SELECT COUNT(*) FROM wanted").fetchone()[0]
    failed = []
    for r in rows:
        k = kind or r["kind"]
        try:
            if status == "known":
                wid, cands = know(c, r["query"], k, r["year"])
                if not wid:
                    failed.append(f"{r['title'] or r['query']}{' (' + str(r['year']) + ')' if r['year'] else ''}: "
                                  + ("which one? " + "; ".join(describe(x) for x in cands or []) if cands else "not found"))
                    continue
            else:
                wid = want(c, r["query"], k, r["year"])
            if by:
                c.execute("UPDATE wanted SET requested_by = COALESCE(requested_by, ?) WHERE id = ?", (by, wid))
        except (ValueError, OSError) as e:
            failed.append(f"{r['title'] or r['query']}: {e}")
    c.commit()
    listed = c.execute("SELECT COUNT(*) FROM wanted").fetchone()[0] - before
    return {"read": len(rows), "listed": listed, "already": len(rows) - listed - len(failed), "failed": failed[:50],
            "next": "handed over at the next sync" if status == "wanted" else None}


def want_many(c, items):
    """several titles at once (franchise, related): by id, so there is nothing to guess"""
    ids = []
    for m in items:
        kind = m.get("kind", "movie")
        if kind not in ("movie", "show") or not str(m.get("tmdb") or "").isdigit():
            raise ValueError("each item: kind movie|show and its tmdb id")
        rid = upsert(c, meta(kind, m.get("title") or f"tmdb:{m['tmdb']}", m.get("released") or (f"{m['year']}-01-01" if m.get("year") else None),
                             tmdb=m["tmdb"], poster=m.get("poster")), "pending", source="you", force=False)
        row = c.execute("SELECT status FROM wanted WHERE id = ?", (rid,)).fetchone()
        if row and row[0] in ("known", "not found", "error", "unavailable"):
            c.execute("UPDATE wanted SET status = 'pending', note = NULL, wanted_at = NULL WHERE id = ?", (rid,))
        ids.append(rid)
    c.commit()
    return ids


def lookup(c, kind, text):
    """search results to choose from, each with its status here and the id to want it by"""
    if kind not in APPS:
        raise ValueError("kind: movie, show or album")
    text = (text or "").strip()
    if not text or len(text) > 200:
        raise ValueError("what to search for")
    out = annotate(c, search_meta(kind, text))
    for o in out:   # the older field names, kept for callers of 1.8
        o["have"], o["listed"] = o["status"] == "have", o["status"] in ("wanted", "known", "unavailable")
    return [o for o in out if o["want"]]


# ---------------------------------------------------------------- the commands

def opt(args, name, default=None):
    return args[args.index(name) + 1] if name in args and args.index(name) + 1 < len(args) else default


def words(args, with_value=("--year", "--kind", "--artist", "--entry", "--source", "--want", "--status")):
    out, skip = [], False
    for a in args:
        if skip:
            skip = False
        elif a in with_value:
            skip = True
        elif not a.startswith("--"):
            out.append(a)
    return " ".join(out)


def _line(m):
    st = {"have": "have it", None: ""}.get(m.get("status"), m.get("status") or "")
    extra = "  show" if m["kind"] == "show" else ""
    return f"[{st:<11}] {m['title']}{' (' + str(m['year']) + ')' if m.get('year') else ''}{extra}"


def cmd_want(args):
    c = db()
    if opt(args, "--entry"):
        try:
            set_status(c, opt(args, "--entry"), "wanted")
        except ValueError as e:
            print(f"medialib: {e}", file=sys.stderr)
            return 2
        print("medialib: wanted")
    else:
        year = opt(args, "--year")
        try:
            wid = want(c, words(args), opt(args, "--kind", "movie"), int(year) if year else None, opt(args, "--artist"))
        except ValueError as e:
            print(f"medialib: {e}", file=sys.stderr)
            return 2
        print(f"medialib: on the wanted list (#{wid})")
    for line in sync(c):
        print("medialib:", line)
    return 0


def cmd_know(args):
    c = db()
    try:
        if opt(args, "--entry"):
            set_status(c, opt(args, "--entry"), "known")
            print("medialib: known (not downloaded)")
            return 0
        year = opt(args, "--year")
        rid, cands = know(c, words(args), opt(args, "--kind", "movie"), int(year) if year else None, opt(args, "--artist"))
    except (ValueError, OSError) as e:
        print(f"medialib: {e}", file=sys.stderr)
        return 2
    if not rid:
        print("medialib: which one? " + ("; ".join(describe(x) for x in cands) if cands else "nothing found") + " (add the year, or the id)", file=sys.stderr)
        return 1
    print(f"medialib: known, not downloaded (#{rid})")
    return 0


def cmd_wanted(args):
    rs = titles(db(), opt(args, "--status"))
    if "--json" in args:
        print(json.dumps(rs, indent=1))
        return 0
    if not rs:
        print("nothing here yet: medialib want \"Some movie\" --year 2021   (or: medialib know ...)")
    for r in rs:
        what = r["title"] or r["query"]
        print(f"#{r['id']:<4} {r['kind']:<6} {r['shown']:<11} {what}{' (' + str(r['year']) + ')' if r['year'] else ''}{'  - ' + r['note'] if r['note'] else ''}")
    return 0


def cmd_unwant(args):
    if not args or not args[0].isdigit():
        print("usage: medialib unwant ID", file=sys.stderr)
        return 2
    c = db()
    n = c.execute("DELETE FROM wanted WHERE id = ?", (int(args[0]),)).rowcount
    c.commit()
    print("medialib: removed from the catalog" if n else "medialib: no such entry")
    return 0 if n else 1


def cmd_sync(_args):
    for line in sync(db()):
        print("medialib:", line)
    return 0


def cmd_lookup(args):
    try:
        res = lookup(db(), opt(args, "--kind", "movie"), words(args))
    except (ValueError, OSError) as e:
        print(f"medialib: {e}", file=sys.stderr)
        return 2
    if "--json" in args:
        print(json.dumps(res, indent=1))
        return 0
    for o in res:
        print(f"{o['want']:<46} {(o.get('artist') + ' - ') if o.get('artist') else ''}{_line(o)}")
    if res:
        print(f"medialib: want one with:  medialib want {res[0]['want']}" + (" --kind " + opt(args, "--kind") if opt(args, "--kind") else ""))
    return 0


def cmd_related(args):
    try:
        r = related(db(), words(args), opt(args, "--kind", "movie"))
    except (ValueError, OSError) as e:
        print(f"medialib: {e}", file=sys.stderr)
        return 2
    if "--json" in args:
        print(json.dumps(r, indent=1))
        return 0
    if "seasons" in r:
        print(r["title"])
        for s in r["seasons"]:
            print(f"  season {s['season']:<3} {s['have']}/{s['of']} episodes" + ("" if s["have"] >= s["of"] else "   (missing some)"))
        return 0
    if not r.get("collection"):
        print("medialib: not part of a series" + (f" ({r['note']})" if r.get("note") else ""))
        return 0
    print(r["collection"])
    for m in r["items"]:
        print(f"  {_line(m)}   {m['want']}")
    return 0


def cmd_franchise(args):
    c = db()
    try:
        r = franchise(c, words(args), opt(args, "--source"))
    except (ValueError, OSError) as e:
        print(f"medialib: {e}", file=sys.stderr)
        return 2
    sel = opt(args, "--want")
    if sel:
        items = r["items"]
        if sel == "missing":
            chosen = [m for m in items if not m.get("status")]
        else:
            nums = {int(x) for x in sel.split(",") if x.strip().isdigit()}
            chosen = [m for i, m in enumerate(items, 1) if i in nums]
        want_many(c, chosen)
        print(f"medialib: {len(chosen)} title(s) on the wanted list")
        for line in sync(c):
            print("medialib:", line)
        return 0
    if "--json" in args:
        print(json.dumps(r, indent=1))
        return 0
    print(f"{r['name']}  ({r['source']})")
    for i, m in enumerate(r["items"], 1):
        print(f"{i:>4}. {_line(m)}")
    if r["alternatives"]:
        print("not this one? " + "; ".join(f"{a['name']} (--source {a['source']})" for a in r["alternatives"][:5]))
    print("pick: medialib franchise ... --source " + r["source"] + " --want 2,5,7   (or --want missing)")
    return 0


def cmd_collections(args):
    for line in collections(db(), force="--all" in args, limit=10 ** 6 if "--all" in args else None):
        print("medialib:", line)
    return 0


def cmd_import(args):
    """medialib import FILE|- [--known] [--kind movie|show]"""
    src = next((x for x in args if not x.startswith("--") and x != opt(args, "--kind")), None)
    if not src:
        print("usage: medialib import FILE|- [--known] [--kind movie|show]   (IMDb/Letterboxd CSV, Trakt JSON, or one title per line)", file=sys.stderr)
        return 2
    text = sys.stdin.read() if src == "-" else open(src, encoding="utf-8-sig", errors="replace").read()
    c = db()
    try:
        r = import_list(c, text, "known" if "--known" in args else "wanted", opt(args, "--kind"))
    except ValueError as e:
        print(f"medialib: {e}", file=sys.stderr)
        return 1
    print(f"{r['read']} read, {r['listed']} added, {r['already']} already listed" + (f", {len(r['failed'])} not added:" if r["failed"] else ""))
    for f in r["failed"]:
        print("  " + f)
    return 0


COMMANDS = {"import": cmd_import, "want": cmd_want, "know": cmd_know, "wanted": cmd_wanted, "titles": cmd_wanted, "unwant": cmd_unwant,
            "forget": cmd_unwant, "sync": cmd_sync, "lookup": cmd_lookup, "related": cmd_related,
            "franchise": cmd_franchise, "collections": cmd_collections}
