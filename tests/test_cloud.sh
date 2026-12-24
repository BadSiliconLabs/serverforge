#!/usr/bin/env bash
# modules/cloud.sh (Nextcloud + Collabora) against tests/fake_docker.py, in temp dirs:
# compose file, secrets handling, occ settings, apps, office wiring, users, Caddy site, backup
# registration, idempotency, failure reporting.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }

mkdir -p "$T/bin" "$T/caddy"
printf '#!/usr/bin/env bash\nexec python3 %q "$@"\n' "$HERE/tests/fake_docker.py" >"$T/bin/docker"
printf '#!/usr/bin/env bash\necho "caddy $*" >>%q\nexit 0\n' "$T/caddy.calls" >"$T/bin/caddy"
printf '#!/usr/bin/env bash\necho "systemctl $*" >>%q\nexit 0\n' "$T/systemctl.calls" >"$T/bin/systemctl"
chmod +x "$T/bin/"*
echo "# managed by serverforge" >"$T/caddy/Caddyfile"
export FAKE_DOCKER_STATE="$T/state.json"

run_cloud() { # [VAR=value...] -> RC
  set +e
  (
    set -Eeuo pipefail
    export PATH="$T/bin:$PATH" DRY_RUN=0 ASSUME_YES=1 CURRENT_MODULE=cloud FORGE_DIR="$HERE"
    export CLOUD_DIR="$T/cloud" CLOUD_DATA="$T/data" CLOUD_ETC="$T/etc" CLOUD_DOCKER="$T/bin/docker"
    export CLOUD_SLEEP=0 CLOUD_WAIT=10 SF_BACKUP_D="$T/reg" CADDY_DIR="$T/caddy" BACKUP_DIR="$T/backups"
    if [[ $EUID -ne 0 ]]; then CLOUD_DATA_OWNER="$(id -u):$(id -g)"; export CLOUD_DATA_OWNER; fi   # uid 33 needs root
    export CLOUD_USERS="alice bob" CLOUD_APPS="calendar contacts notes" LOCALE="it_IT.UTF-8" TIMEZONE="Europe/Rome"
    for kv in "$@"; do export "${kv?}"; done
    # shellcheck disable=SC1091
    . "$HERE/lib/common.sh"; detect_os; PKG="none"
    # shellcheck disable=SC1091
    . "$HERE/modules/cloud.sh"
    module_cloud
  ) >"$T/out" 2>&1
  RC=$?
  set -e
}
st()    { jq -r "$1" "$T/state.json"; }
calls() { jq -r '.calls[] | join(" ")' "$T/state.json"; }
# The fake only checks that the file exists; a real `docker compose` (outside $T/bin, needs no
# daemon) checks it against the compose schema too.
real_compose() { # FILE LABEL
  if docker compose version >/dev/null 2>&1; then
    docker compose -f "$1" config -q 2>"$T/compose.err" && ok "real docker compose accepts the file ($2)" || { bad "docker compose rejects the file ($2)"; cat "$T/compose.err"; }
  else
    echo "  skip real compose check ($2): docker compose not installed"
  fi
}
# Likewise the fake caddy accepts anything; a real one parses the generated site.
real_caddy() { # SITE-FILE LABEL
  if command -v caddy >/dev/null 2>&1; then
    printf 'import %s\n' "$1" >"$T/Caddyfile.real"
    HOME="$T" XDG_DATA_HOME="$T/xdg" XDG_CONFIG_HOME="$T/xdg" caddy validate --adapter caddyfile --config "$T/Caddyfile.real" >"$T/caddy.err" 2>&1 \
      && ok "real caddy accepts the site ($2)" || { bad "caddy rejects the site ($2)"; tail -5 "$T/caddy.err"; }
  else
    echo "  skip real Caddy check ($2): caddy not installed"
  fi
}

echo "== first run, reachable on localhost (SSH tunnel)"
run_cloud
[[ $RC -eq 0 ]] && ok "module succeeded" || { bad "module failed (rc=$RC)"; tail -20 "$T/out"; }
C="$T/cloud/compose.yaml"
grep -q '"127.0.0.1:8081:80"' "$C" && grep -q '"127.0.0.1:9980:9980"' "$C" && ok "Nextcloud and Collabora published on localhost only" || bad "published ports"
grep -q 'server_name: "127.0.0.1:9980"' "$C" && grep -q 'ssl.termination=false' "$C" && ok "Collabora announces the tunnel address" || bad "Collabora public address"
grep -q 'aliasgroup1: "http://nextcloud:80"' "$C" && ok "Collabora accepts callbacks from Nextcloud on the private network" || bad "aliasgroup"
real_compose "$C" "localhost, with office"
ADMIN_PW="$(cat "$T/etc/secrets/admin_password")"; DB_PW="$(cat "$T/etc/secrets/db_password")"
[[ ${#ADMIN_PW} -ge 20 && ${#DB_PW} -ge 40 ]] && ok "admin and database passwords generated" || bad "secrets missing"
grep -qF -- "$ADMIN_PW" "$C" || grep -qF -- "$DB_PW" "$C" && bad "a password is written in compose.yaml" || ok "no password in compose.yaml (Docker secrets via *_FILE)"
[[ "$(stat -c %a "$T/etc")" == 700 && "$(stat -c %a "$T/etc/secrets")" == 700 && "$(stat -c %a "$T/etc/credentials.env")" == 600 ]] && ok "credentials are root-only" || bad "credential permissions"
grep -q "^CLOUD_ADMIN_PASSWORD=$ADMIN_PW$" "$T/etc/credentials.env" && ok "admin login recorded for you" || bad "admin password not recorded"
want_uid=33; [[ $EUID -eq 0 ]] || want_uid="$(id -u)"   # as a normal user the test hands the folder to itself
[[ "$(stat -c %u "$T/data")" == "$want_uid" && "$(stat -c %a "$T/data")" == 770 ]] && ok "data folder handed to the Nextcloud user (uid 33 for real), 0770" || bad "data folder ownership"
[[ "$(st '.system.trusted_domains | sort | join(",")')" == "127.0.0.1,localhost,nextcloud" ]] && ok "trusted domains: 127.0.0.1, localhost, nextcloud" || bad "trusted domains: $(st '.system.trusted_domains')"
[[ "$(st '.system["overwrite.cli.url"]')" == "http://127.0.0.1:8081" ]] && ok "overwrite.cli.url" || bad "overwrite.cli.url"
[[ "$(st '.system.backgroundjobs_mode')" == "cron" && "$(st '.system.default_phone_region')" == "IT" ]] && ok "cron background jobs; phone region from LOCALE" || bad "cron/region"
[[ "$(st '[.apps.enabled | keys[]] | map(select(. == "calendar" or . == "contacts" or . == "notes" or . == "richdocuments")) | length')" == 4 ]] && ok "apps installed: calendar, contacts, notes, office" || bad "apps: $(st '.apps.enabled | keys')"
[[ "$(st '.appconfig.richdocuments.wopi_url')" == "http://collabora:9980" && "$(st '.appconfig.richdocuments.wopi_callback_url')" == "http://nextcloud" ]] && ok "office wired over the private network" || bad "office internal URLs"
[[ "$(st '.appconfig.richdocuments.public_wopi_url')" == "http://127.0.0.1:9980" ]] && ok "browsers reach the office at http://127.0.0.1:9980" || bad "office public URL"
[[ "$(st '.users | keys | join(",")')" == "alice,bob" ]] && ok "family accounts alice and bob created" || bad "users"
ALICE="$(st '.users.alice')"
grep -q "^CLOUD_PASS_alice=$ALICE$" "$T/etc/credentials.env" && ok "their first passwords are recorded" || bad "user password not recorded"
grep -qF -- "$ALICE" <<<"$(calls)" && bad "a user password appeared on a command line" || ok "passwords never on a command line (OC_PASS environment)"
[[ -x "$T/reg/cloud.sh" ]] && grep -qx "$T/data" "$T/reg/cloud.paths" && grep -qx "$T/cloud/db" "$T/reg/cloud.exclude" \
  && ok "backups: database dump hook, data folder, live database excluded" || bad "backup registration"
grep -q "pg_dump -U nextcloud" "$T/reg/cloud.sh" && ok "the dump hook uses pg_dump" || bad "dump hook content"

echo "== second run: nothing is installed or created twice"
jq '.counters = {} | .calls = []' "$T/state.json" >"$T/s2" && mv "$T/s2" "$T/state.json"
run_cloud
[[ $RC -eq 0 ]] && ok "module succeeded" || { bad "re-run failed"; tail -10 "$T/out"; }
! grep -qE 'app:install|user:add|db:add-missing-indices' <<<"$(calls)" && ok "no reinstall, no duplicate users, no repeated repair" || bad "repeated work: $(calls | grep -E 'app:install|user:add|db:add' | head -3)"
[[ "$(st '.system.trusted_domains | length')" == 3 ]] && ok "trusted domains not duplicated" || bad "trusted domains duplicated"
[[ "$(cat "$T/etc/secrets/admin_password")" == "$ADMIN_PW" ]] && ok "admin password kept" || bad "admin password rotated"

echo "== new admin password in the config"
run_cloud CLOUD_ADMIN_PASSWORD="a-new-admin-password"
[[ "$(st '.users.admin')" == "a-new-admin-password" ]] && grep -q "^CLOUD_ADMIN_PASSWORD=a-new-admin-password$" "$T/etc/credentials.env" \
  && ok "admin password reset through occ and recorded" || bad "admin password change"

echo "== with a domain: HTTPS through Caddy, Collabora on the same domain"
run_cloud CLOUD_DOMAIN="cloud.example.com" CLOUD_ADMIN_PASSWORD="a-new-admin-password"
[[ $RC -eq 0 ]] && ok "module succeeded" || { bad "domain mode failed"; tail -10 "$T/out"; }
S="$T/caddy/conf.d/cloud.caddy"
grep -q "^cloud.example.com {" "$S" && grep -q "@office path /browser/\* /hosting/discovery /hosting/capabilities /cool/\*" "$S" \
  && grep -q "reverse_proxy 127.0.0.1:9980" "$S" && grep -q "reverse_proxy 127.0.0.1:8081" "$S" && ok "Caddy site routes Nextcloud and the office paths" || { bad "Caddy site"; cat "$S"; }
grep -q "redir /.well-known/caldav /remote.php/dav/ 301" "$S" && ok "calendar/contacts discovery redirects" || bad "well-known redirects"
real_caddy "$S" "cloud site"
grep -q "caddy validate" "$T/caddy.calls" && grep -q "systemctl reload caddy" "$T/systemctl.calls" && ok "Caddy config validated, then reloaded" || bad "Caddy not validated/reloaded"
grep -q 'server_name: "cloud.example.com"' "$C" && grep -q 'ssl.termination=true' "$C" && ok "Collabora announces https://cloud.example.com" || bad "Collabora domain"
real_compose "$C" "domain"
[[ "$(st '.system.overwriteprotocol')" == "https" && "$(st '.system.overwritehost')" == "cloud.example.com" && "$(st '.system.trusted_proxies[0]')" == "172.30.0.0/16" ]] \
  && ok "Nextcloud knows it is behind HTTPS and trusts only its own network as proxy" || bad "overwrite/proxy settings"
[[ "$(st '.appconfig.richdocuments.public_wopi_url')" == "https://cloud.example.com" ]] && ok "office public URL is the domain" || bad "office public URL (domain)"
grep -qx "cloud.example.com" <<<"$(st '.system.trusted_domains[]')" && ok "domain added to trusted domains" || bad "domain not trusted"

echo "== back to no domain: the Caddy site goes, overwrite settings are removed"
run_cloud CLOUD_ADMIN_PASSWORD="a-new-admin-password"
[[ ! -e "$S" ]] && [[ "$(st '.system.overwritehost // "gone"')" == "gone" ]] && ok "domain mode cleanly undone" || bad "domain leftovers"

echo "== office off"
run_cloud CLOUD_OFFICE=none CLOUD_ADMIN_PASSWORD="a-new-admin-password"
! grep -q "collabora" "$C" && ok "no Collabora container" || bad "Collabora still in compose"
real_compose "$C" "no office"

echo "== an app that does not exist: reported, everything else still done"
jq '.calls = []' "$T/state.json" >"$T/s2" && mv "$T/s2" "$T/state.json"
run_cloud CLOUD_APPS="calendar nosuchapp" CLOUD_ADMIN_PASSWORD="a-new-admin-password"
[[ $RC -ne 0 ]] && grep -q "app 'nosuchapp' could not be installed" "$T/out" && ok "module fails with a clear message" || bad "missing app not reported"
grep -q "background:cron" <<<"$(calls)" && ok "the other settings were still applied" || bad "stopped early"

echo "== refusing to publish on every address"
run_cloud CLOUD_BIND=0.0.0.0
[[ $RC -ne 0 ]] && grep -q "Docker bypasses the firewall" "$T/out" && ok "0.0.0.0 refused (Docker would bypass the firewall)" || bad "0.0.0.0 accepted"

[[ $fail -eq 0 ]] && echo "CLOUD TESTS PASSED" || { echo "CLOUD TESTS FAILED"; exit 1; }
