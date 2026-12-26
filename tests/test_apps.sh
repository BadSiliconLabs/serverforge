#!/usr/bin/env bash
# apps: the compose file for Vaultwarden, Syncthing and Paperless-ngx (localhost/LAN binding, sync
# ports on the LAN only, sign-ups off, secrets in root-only files, never in the compose file), the
# local names the dns module gives them, and validation with a real docker compose where there is one.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
REAL_DOCKER="$(command -v docker || true)"
mkdir -p "$T/bin"
printf '#!/bin/sh\necho "docker $*" >>"%s/calls.log"\n' "$T" >"$T/bin/docker"
cat >"$T/bin/ip" <<'EOS'
#!/usr/bin/env bash
case "$*" in *"route get"*) echo "1.1.1.1 via 192.168.1.1 dev eth0 src 192.168.1.20 uid 0" ;; *) exit 0 ;; esac
EOS
chmod +x "$T/bin/"*
run_apps() (
  set -Eeuo pipefail
  export PATH="$T/bin:$PATH" DRY_RUN=0 ASSUME_YES=1 FORGE_DIR="$HERE" BACKUP_DIR="$T/backups" CURRENT_MODULE=apps SF_BACKUP_D="$T/reg"
  ADMIN_USER="$(id -un)"
  export APPS_DATA="$T/apps" APPS_ETC="$T/etc" APPS_DOCKER="$T/bin/docker" SYNCTHING_ROOT="$T/sync" ADMIN_USER
  for kv in "$@"; do export "${kv?}"; done
  # shellcheck disable=SC1091
  . "$HERE/lib/common.sh"
  # shellcheck disable=SC1091
  . "$HERE/modules/apps.sh"
  module_apps
)
C="$T/apps/compose.yaml"
svc() { awk -v s="  $1:" '$0 == s { f = 1; print; next } f && /^  [a-z]/ { exit } f { print }' "$C"; }
set +e; run_apps APPS="vaultwarden syncthing paperless" DNS_DOMAIN=home.lan LOCAL_HTTPS=yes >"$T/r1.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "run failed"; tail "$T/r1.log"; }
v="$(svc vaultwarden)"
grep -q 'ports: \["127.0.0.1:8222:80"\]' <<<"$v" && grep -q 'SIGNUPS_ALLOWED: "false"' <<<"$v" && grep -q 'DOMAIN: "https://vaultwarden.home.lan"' <<<"$v" && ok "vaultwarden: localhost, sign-ups off, its HTTPS address" || bad "vaultwarden: $v"
tok="$(cat "$T/etc/vaultwarden-admin-token")"
[[ ${#tok} -ge 40 ]] && ! grep -q "$tok" "$C" && grep -qx "ADMIN_TOKEN=$tok" "$T/apps/vaultwarden/.env" && [[ "$(stat -c %a "$T/apps/vaultwarden/.env")" == 600 ]] && ok "admin token: root-only file, not in the compose file" || bad "admin token handling"
s="$(svc syncthing)"
grep -q '"127.0.0.1:8384:8384", "192.168.1.20:22000:22000/tcp", "192.168.1.20:22000:22000/udp", "192.168.1.20:21027:21027/udp"' <<<"$s" && ok "syncthing: UI on localhost, sync ports on the LAN address only" || bad "syncthing ports: $(grep ports <<<"$s")"
p="$(svc paperless)"
grep -q 'ports: \["127.0.0.1:8010:8000"\]' <<<"$p" && grep -q "env_file: \[\"$T/etc/paperless.env\"\]" <<<"$p" && grep -q 'PAPERLESS_REDIS: redis://paperless-redis:6379' <<<"$p" && ok "paperless: localhost, its redis, settings from a root-only file" || bad "paperless: $p"
grep -q '^PAPERLESS_ADMIN_PASSWORD=' "$T/etc/paperless.env" && [[ "$(stat -c %a "$T/etc/paperless.env")" == 600 ]] && ! grep -q "$(sed -n 's/^PAPERLESS_ADMIN_PASSWORD=//p' "$T/etc/paperless.env")" "$C" && ok "paperless admin password generated, root-only" || bad "paperless secrets"
pw1="$(cat "$T/etc/paperless-admin-password")"; run_apps APPS="vaultwarden syncthing paperless" >/dev/null 2>&1
[[ "$(cat "$T/etc/paperless-admin-password")" == "$pw1" && "$(cat "$T/etc/vaultwarden-admin-token")" == "$tok" ]] && ok "second run: secrets kept" || bad "secrets changed"
set +e; run_apps APPS="syncthing" APPS_BIND=lan >/dev/null 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] && grep -q '"127.0.0.1:8384:8384", "192.168.1.20:8384:8384"' <<<"$(svc syncthing)" && ! grep -q vaultwarden "$C" && ok "APPS_BIND=lan adds the LAN address; removed apps leave the file" || bad "lan bind / removal"
if [[ -n "$REAL_DOCKER" ]] && "$REAL_DOCKER" compose version >/dev/null 2>&1; then
  run_apps APPS="vaultwarden syncthing paperless" >/dev/null 2>&1
  "$REAL_DOCKER" compose -f "$C" config -q && ok "docker compose accepts it" || bad "docker compose rejects it"
fi
# forgejo: the stub docker answers the admin creation like Forgejo does
cat >"$T/bin/docker" <<EOS
#!/bin/sh
echo "docker \$*" >>"$T/calls.log"
case "\$*" in *"admin user create"*) echo "generated random password is 'Fj3-random-Pw'"; echo "New user 'forge-admin' has been successfully created!" ;; esac
exit 0
EOS
chmod +x "$T/bin/docker"
set +e; run_apps APPS="forgejo" DNS_DOMAIN=home.lan LOCAL_HTTPS=yes APPS_SLEEP=0 >"$T/rf.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "forgejo run failed"; tail "$T/rf.log"; }
fj="$(svc forgejo)"
grep -q 'image: codeberg.org/forgejo/forgejo:9' <<<"$fj" && grep -q 'FORGEJO__service__DISABLE_REGISTRATION: "true"' <<<"$fj" && grep -q 'FORGEJO__security__INSTALL_LOCK: "true"' <<<"$fj" \
  && grep -q '"127.0.0.1:3001:3000", "192.168.1.20:2223:22"' <<<"$fj" && grep -q 'ROOT_URL: "https://forgejo.home.lan/"' <<<"$fj" && grep -q 'SSH_DOMAIN: "forgejo.home.lan"' <<<"$fj" && ok "forgejo: pinned, no installer, sign-ups closed, git SSH on the LAN at 2223" || bad "forgejo: $fj"
[[ "$(cat "$T/etc/forgejo-admin-password")" == Fj3-random-Pw && "$(stat -c %a "$T/etc/forgejo-admin-password")" == 600 ]] && grep -q -- '--random-password' "$T/calls.log" && ! grep -q 'Fj3-random-Pw' "$T/calls.log" \
  && ok "forgejo admin: password generated by Forgejo, kept root-only, never on a command line" || bad "forgejo admin"
n="$(grep -c 'admin user create' "$T/calls.log")"; run_apps APPS="forgejo" APPS_SLEEP=0 >/dev/null 2>&1
[[ "$(grep -c 'admin user create' "$T/calls.log")" == "$n" ]] && ok "forgejo admin created once" || bad "admin created twice"
set +e; run_apps APPS="forgejo" FORGEJO_SSH_PORT=22 >/dev/null 2>&1; rc=$?; set -e; [[ $rc -ne 0 ]] && ok "FORGEJO_SSH_PORT equal to SSH_PORT refused" || bad "port clash accepted"
set +e; run_apps APPS="nextcloud" >/dev/null 2>&1; rc=$?; set -e; [[ $rc -ne 0 ]] && ok "unknown app refused" || bad "unknown app accepted"
names="$( . "$HERE/lib/common.sh"; . "$HERE/modules/dns.sh"; SF_CONFIG_MODULES="apps,dns"; MODULES=dns; APPS="vaultwarden paperless"; _dns_apps | awk '{print $1}' | tr '\n' ' ')"
[[ "$names" == *"vaultwarden "* && "$names" == *"paperless "* && "$names" != *"syncthing"* ]] && ok "dns names the apps you run" || bad "dns names: $names"
echo "== uptime (Uptime Kuma)"
set +e; run_apps APPS="uptime forgejo" APPS_SLEEP=0 >"$T/ru.log" 2>&1; rc=$?; set -e
u="$(svc uptime)"
[[ $rc -eq 0 ]] && grep -q 'image: louislam/uptime-kuma:2' <<<"$u" && grep -q 'network_mode: host' <<<"$u" && grep -q 'UPTIME_KUMA_PORT: "3002"' <<<"$u" && grep -q 'UPTIME_KUMA_HOST: "127.0.0.1"' <<<"$u" \
  && grep -q '"127.0.0.1:3001:3000"' <<<"$(svc forgejo)" && ok "Uptime Kuma: host network (reaches the apps on 127.0.0.1), port 3002 next to Forgejo's 3001, localhost only" || bad "uptime: rc=$rc $u"
set +e; run_apps APPS="uptime" APPS_BIND=lan APPS_SLEEP=0 >/dev/null 2>&1; set -e
grep -q 'UPTIME_KUMA_HOST: "0.0.0.0"' <<<"$(svc uptime)" && ok "APPS_BIND=lan: also on the LAN (the firewall keeps it to the LAN)" || bad "uptime lan"
prot="$( . "$HERE/lib/common.sh"; . "$HERE/modules/dns.sh"; SF_CONFIG_MODULES="apps,sso,dns"; MODULES=dns; APPS="uptime"; _dns_sso_protect )"
[[ " $prot " == *" uptime "* ]] && ok "behind the single sign-on at home (its first visitor makes the admin)" || bad "uptime not protected: $prot"
steps="$( . "$HERE/lib/common.sh"; . "$HERE/lib/steps.sh"; FORGE_DIR="$HERE"; APPS="uptime"; MODULES="media,apps,dns"; SF_CONFIG_MODULES="media,apps,dns"; MEDIA_SERVICES="jellyfin,sonarr"; step_note() { cat; }; steps_apps )"
grep -q "create its admin (the first visitor does)" <<<"$steps" && grep -q "jellyfin  http://127.0.0.1:8096" <<<"$steps" && ! grep -q "uptime  http" <<<"$steps" \
  && ok "steps: create the admin now; a monitor per app, with its address" || bad "uptime steps: $steps"
[[ $fail -eq 0 ]] && echo "APPS TESTS PASSED" || { echo "APPS TESTS FAILED"; exit 1; }
