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
run_apps APPS="vaultwarden syncthing paperless" DNS_DOMAIN=home.lan LOCAL_HTTPS=yes >"$T/r1.log" 2>&1 || { bad "run failed"; tail "$T/r1.log"; }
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
run_apps APPS="syncthing" APPS_BIND=lan >/dev/null 2>&1 && grep -q '"127.0.0.1:8384:8384", "192.168.1.20:8384:8384"' <<<"$(svc syncthing)" && ! grep -q vaultwarden "$C" && ok "APPS_BIND=lan adds the LAN address; removed apps leave the file" || bad "lan bind / removal"
if [[ -n "$REAL_DOCKER" ]] && "$REAL_DOCKER" compose version >/dev/null 2>&1; then
  run_apps APPS="vaultwarden syncthing paperless" >/dev/null 2>&1
  "$REAL_DOCKER" compose -f "$C" config -q && ok "docker compose accepts it" || bad "docker compose rejects it"
fi
set +e; run_apps APPS="nextcloud" >/dev/null 2>&1; rc=$?; set -e; [[ $rc -ne 0 ]] && ok "unknown app refused" || bad "unknown app accepted"
names="$( . "$HERE/lib/common.sh"; . "$HERE/modules/dns.sh"; SF_CONFIG_MODULES="apps,dns"; MODULES=dns; APPS="vaultwarden paperless"; _dns_apps | awk '{print $1}' | tr '\n' ' ')"
[[ "$names" == *"vaultwarden "* && "$names" == *"paperless "* && "$names" != *"syncthing"* ]] && ok "dns names the apps you run" || bad "dns names: $names"
[[ $fail -eq 0 ]] && echo "APPS TESTS PASSED" || { echo "APPS TESTS FAILED"; exit 1; }
