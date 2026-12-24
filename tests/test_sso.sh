#!/usr/bin/env bash
# sso: modules/sso.sh with a stub docker (Authelia's password generator answers like the real one),
# the configuration it writes, refusing a cookie domain browsers would reject, and the dns module
# putting the protected pages behind forward_auth.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
mkdir -p "$T/bin"
cat >"$T/bin/docker" <<EOS
#!/usr/bin/env bash
echo "docker \$*" >>"$T/calls.log"
if [[ "\$*" == *"crypto hash generate argon2 --random"* ]]; then
  n=\$(grep -c 'crypto hash' "$T/calls.log")
  echo "Random Password: pw\${n}Xyz-secret"
  echo "Digest: \\\$argon2id\\\$v=19\\\$m=65536,t=3,p=4\\\$salt\${n}\\\$hash\${n}"
fi
exit 0
EOS
chmod +x "$T/bin/docker"
PORT="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')"
python3 -c 'import http.server,sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self): self.send_response(200); self.end_headers(); self.wfile.write(b"{\"status\":\"OK\"}")
    def log_message(self,*a): pass
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()' "$PORT" & HP=$!
trap 'kill $HP 2>/dev/null || true; rm -rf "$T"' EXIT
run_sso() (
  set -Eeuo pipefail
  export PATH="$T/bin:$PATH" DRY_RUN=0 ASSUME_YES=1 FORGE_DIR="$HERE" BACKUP_DIR="$T/backups" CURRENT_MODULE=sso
  export SSO_DIR="$T/authelia" SSO_ETC="$T/etc" SSO_DOCKER="$T/bin/docker" SSO_API="http://127.0.0.1:$PORT" SSO_WAIT=5 SSO_SLEEP=0
  export SF_CONFIG_MODULES="base,media,sso,dns" MODULES="sso" MEDIA_SERVICES="jellyfin,sonarr,qbittorrent" DNS_DOMAIN="home.lan" SSO_USERS="alice bob"
  for kv in "$@"; do export "${kv?}"; done
  # shellcheck disable=SC1091
  . "$HERE/lib/common.sh"
  # shellcheck disable=SC1091
  . "$HERE/modules/sso.sh"
  module_sso
)

echo "== accounts and configuration"
set +e; run_sso >"$T/r1.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "run failed"; tail "$T/r1.log"; }
U="$T/authelia/config/users_database.yml" C="$T/authelia/config/configuration.yml"
grep -q "alice:" "$U" && grep -q "bob:" "$U" && grep -q 'groups: \[admins\]' <<<"$(sed -n '/alice:/,/groups/p' "$U")" && grep -q 'groups: \[users\]' <<<"$(sed -n '/bob:/,/groups/p' "$U")" \
  && ok "one account each, the first is admin" || bad "users: $(cat "$U")"
grep -q "password: '\$argon2id" "$U" && ! grep -q 'Xyz-secret' "$U" && ok "only argon2 hashes in Authelia's user file" || bad "plain password in users file"
[[ "$(stat -c %a "$U")" == 600 && "$(stat -c %a "$T/etc/passwords.env")" == 600 ]] && grep -q '^alice_PASSWORD=pw1Xyz-secret' "$T/etc/passwords.env" && ok "passwords kept root-only for you" || bad "password file"
! grep -E '^docker .*(Xyz-secret|--password)' "$T/calls.log" && ok "no password on a command line (Authelia generates them: --random)" || bad "password on argv"
grep -q "domain: \['sonarr.home.lan', 'qbittorrent.home.lan', 'dns.home.lan'\]" "$C" && grep -q 'policy: one_factor' "$C" && ok "protects the browser-only admin pages this config runs" || bad "access rules: $(grep -A2 rules "$C")"
! grep -q "jellyfin.home.lan" "$C" && ok "Jellyfin stays outside (its apps could not log in)" || bad "jellyfin behind SSO"
grep -q "domain: 'home.lan'" "$C" && grep -q "authelia_url: 'https://auth.home.lan'" "$C" && grep -q 'default_policy: deny' "$C" && ok "session cookie for home.lan, portal at auth.home.lan, deny by default" || bad "session config"
for s in jwt session storage; do [[ "$(stat -c %a "$T/authelia/secrets/$s")" == 600 ]] || bad "secret $s"; done; ok "secrets in root-only files, passed as *_FILE"
grep -q "AUTHELIA_SESSION_SECRET_FILE: /secrets/session" "$T/authelia/compose.yaml" && grep -q 'ports: \["127.0.0.1:9091:9091"\]' "$T/authelia/compose.yaml" && ok "Authelia on localhost only" || bad "compose"
n="$(grep -c 'crypto hash' "$T/calls.log")"; run_sso >/dev/null 2>&1
[[ "$(grep -c 'crypto hash' "$T/calls.log")" == "$n" ]] && ok "second run: passwords kept" || bad "passwords regenerated"
run_sso SSO_2FA=yes >/dev/null 2>&1; grep -q 'policy: two_factor' "$C" && ok "SSO_2FA=yes: two factors" || bad "2fa"

echo "== a cookie domain browsers reject"
set +e; run_sso DNS_DOMAIN=home.arpa >"$T/r2.log" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -q "not one (a public suffix" "$T/r2.log" && grep -q 'home.lan' "$T/r2.log" && ok "home.arpa refused, with domains that work" || bad "home.arpa accepted (rc=$rc)"

echo "== dns puts the protected pages behind the login"
mkdir -p "$T/caddy/conf.d"; printf 'import %s/caddy/conf.d/*.caddy\n' "$T" >"$T/caddy/Caddyfile"; printf '#!/bin/sh\nexit 0\n' >"$T/bin/caddy"; printf '#!/bin/sh\nexit 0\n' >"$T/bin/systemctl"; chmod +x "$T/bin/caddy" "$T/bin/systemctl"
( export PATH="$T/bin:$PATH" SF_CONFIG_MODULES="media,sso,dns" MODULES="dns" MEDIA_SERVICES="jellyfin,sonarr" DNS_DOMAIN="home.lan" CADDY_DIR="$T/caddy" BACKUP_DIR="$T/backups" DRY_RUN=0
  . "$HERE/lib/common.sh"; . "$HERE/modules/dns.sh"
  LOCAL_HTTPS=yes; sites=""; protect=" $(_dns_sso_protect) "; echo "protect:$protect" ) >"$T/p.log" 2>&1
grep -q "protect: sonarr dns " "$T/p.log" && ok "dns knows which pages sso protects" || bad "protect list: $(cat "$T/p.log")"

[[ $fail -eq 0 ]] && echo "SSO TESTS PASSED" || { echo "SSO TESTS FAILED"; exit 1; }
