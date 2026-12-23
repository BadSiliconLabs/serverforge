#!/usr/bin/env python3
"""A stand-in for the `docker` CLI, good enough to test modules/cloud.sh (and anything else that
drives containers through `docker compose` and `docker exec`). It never starts anything: it keeps
a small JSON state (FAKE_DOCKER_STATE) and emulates the Nextcloud `occ` commands the module uses.

State knobs a test may set before running: install_after (status calls before Nextcloud reports
"installed"), office_ready_after (activate-config calls that fail first), store (apps in the app store).
"""
import json
import os
import re
import sys

STATE = os.environ["FAKE_DOCKER_STATE"]


def load():
    try:
        with open(STATE) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def save(s):
    with open(STATE + ".tmp", "w") as f:
        json.dump(s, f, indent=1, sort_keys=True)
    os.replace(STATE + ".tmp", STATE)


s = load()
s.setdefault("calls", [])
s.setdefault("install_after", 2)
s.setdefault("office_ready_after", 1)
s.setdefault("store", ["calendar", "contacts", "tasks", "notes", "deck", "forms", "richdocuments", "spreed"])
s.setdefault("status_calls", 0)
s.setdefault("office_calls", 0)
s.setdefault("system", {"trusted_domains": []})
s.setdefault("apps", {"enabled": {"files": "1", "photos": "1"}, "disabled": {}})
s.setdefault("appconfig", {})
s.setdefault("users", {})
s.setdefault("counters", {})

argv = sys.argv[1:]
s["calls"].append(argv)


def done(code=0, out=""):
    save(s)
    if out:
        sys.stdout.write(out if out.endswith("\n") else out + "\n")
    sys.exit(code)


def bump(name):
    s["counters"][name] = s["counters"].get(name, 0) + 1


def opt(args, name):
    for a in args:
        if a.startswith("--" + name + "="):
            return a.split("=", 1)[1]
    return None


def compose_value(key):
    """Read a value from the compose file the module last brought up."""
    path = s.get("compose_file")
    if not path or not os.path.exists(path):
        return None
    m = re.search(r"^\s*" + re.escape(key) + r':\s*"?([^"\n]*)"?\s*$', open(path).read(), re.M)
    return m.group(1) if m else None


def occ(args):
    cmd, rest = args[0], args[1:]
    system = s["system"]
    if cmd == "status":
        s["status_calls"] += 1
        installed = s["status_calls"] > s["install_after"]
        if s.get("installed_once"):
            installed = True
        if installed:
            s["installed_once"] = True
        done(0, json.dumps({"installed": installed, "maintenance": False, "versionstring": "34.0.4"}))
    if cmd == "config:system:get":
        key = rest[0]
        if key == "trusted_domains":
            done(0, "\n".join(system["trusted_domains"]))
        if key in system:
            done(0, str(system[key]))
        done(1)
    if cmd == "config:system:set":
        key = rest[0]
        value = opt(rest, "value")
        if key in ("trusted_domains", "trusted_proxies"):
            idx = int(rest[1])
            lst = system.setdefault(key, [])
            while len(lst) <= idx:
                lst.append("")
            lst[idx] = value
        else:
            system[key] = value
        done(0, "System config value %s set to %s" % (key, value))
    if cmd == "config:system:delete":
        system.pop(rest[0], None)
        done(0)
    if cmd == "background:cron":
        system["backgroundjobs_mode"] = "cron"
        done(0)
    if cmd in ("db:add-missing-indices", "maintenance:repair"):
        bump(cmd)
        done(0)
    if cmd == "app:list":
        done(0, json.dumps(s["apps"]))
    if cmd == "app:install":
        app = rest[0]
        bump("app:install")
        if app in s["apps"]["enabled"]:
            done(1, "%s already installed" % app)
        if app not in s["store"]:
            done(1, "Could not download app %s" % app)
        s["apps"]["enabled"][app] = "1.0"
        done(0, "%s 1.0 installed" % app)
    if cmd == "app:enable":
        app = rest[0]
        s["apps"]["enabled"][app] = s["apps"]["disabled"].pop(app, "1.0")
        done(0, "%s enabled" % app)
    if cmd == "richdocuments:activate-config":
        s["office_calls"] += 1
        if s["office_calls"] <= s["office_ready_after"]:
            done(1, "Failed to fetch discovery endpoint")
        cfg = s["appconfig"].setdefault("richdocuments", {})
        cfg["wopi_url"] = opt(rest, "wopi-url")
        cfg["wopi_callback_url"] = opt(rest, "callback-url")
        name = compose_value("server_name") or "collabora:9980"
        tls = "ssl.termination=true" in (compose_value("extra_params") or "")
        cfg["public_wopi_url"] = ("https://" if tls else "http://") + name
        done(0, "Activated any config changes")
    if cmd == "config:app:get":
        val = s["appconfig"].get(rest[0], {}).get(rest[1])
        done(0 if val is not None else 1, val or "")
    if cmd == "user:info":
        done(0 if rest[-1] in s["users"] else 1)
    if cmd in ("user:add", "user:resetpassword"):
        if "--password-from-env" not in rest or not os.environ.get("OC_PASS"):
            done(1, "--password-from-env given, but OC_PASS is empty!")
        user = rest[-1]
        if cmd == "user:add" and user in s["users"]:
            done(1, "The user already exists")
        s["users"][user] = os.environ["OC_PASS"]
        done(0, "The user %s was created successfully" % user)
    done(1, "fake occ: unknown command " + cmd)


if not argv:
    done(1)
if argv[0] == "compose":
    f = argv[argv.index("-f") + 1] if "-f" in argv else None
    if "config" in argv:
        done(0 if f and os.path.exists(f) else 1)
    if "up" in argv:
        s["compose_file"] = f
        s.setdefault("ups", 0)
        s["ups"] += 1
    done(0)
if argv[0] == "exec":
    i, env = 1, []
    while i < len(argv) and argv[i].startswith("-"):
        if argv[i] in ("-e", "-u", "-w"):
            if argv[i] == "-e":
                env.append(argv[i + 1])
            i += 2
        else:
            i += 1
    container, cmd = argv[i], argv[i + 1:]
    # docker exec -e VAR (no value) passes our own environment's VAR; anything else must be explicit
    for e in env:
        if "=" not in e and e not in os.environ:
            done(1, "env %s not set" % e)
    if container == "nextcloud" and cmd[:2] == ["php", "occ"]:
        occ(cmd[2:])
    if container == "cloud-db" and cmd and cmd[0] == "pg_dump":
        done(0, "PGDMP-fake-dump")
    done(1, "fake docker: unhandled exec " + " ".join(cmd))
if argv[0] == "network" and argv[1] == "inspect":
    done(0, "172.30.0.0/16")
if argv[0] == "info":
    done(0, "inactive")
done(0)
