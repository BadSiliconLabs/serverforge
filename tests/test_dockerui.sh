#!/usr/bin/env bash
# Runs modules/dockerui.sh against the Portainer part of tests/mock_media.py (first init attempt fails with 303).
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'kill "${MOCK_PID:-0}" 2>/dev/null || true; rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/etc"
cat >"$T/bin/docker" <<EOS
#!/usr/bin/env bash
echo "\$*" >>"$T/docker.log"
exit 0
EOS
chmod +x "$T/bin/docker"
python3 "$HERE/tests/mock_media.py" "$T/state.json" >"$T/mock.log" 2>&1 &
MOCK_PID=$!
for _ in $(seq 1 50); do grep -q "mock ready" "$T/mock.log" 2>/dev/null && break; sleep 0.1; done

run_module() (
  set -Eeuo pipefail
  export PATH="$T/bin:$PATH" DRY_RUN=0 ASSUME_YES=1 FORGE_DIR="$HERE"
  export DOCKERUI_DIR="$T/portainer" DOCKERUI_CRED_DIR="$T/etc" DOCKERUI_API_PORT=19000 DOCKERUI_SLEEP=0 DOCKERUI_WAIT=5
  # shellcheck disable=SC1091
  . "$HERE/lib/common.sh"; detect_os
  # shellcheck disable=SC1091
  . "$HERE/modules/dockerui.sh"
  module_dockerui
)

fail=0
check() { if [[ "$(jq -r "$2" "$T/state.json")" == "true" ]]; then echo "  ok   $1"; else echo "  FAIL $1"; fail=1; fi; }
ok_if() { if eval "$2"; then echo "  ok   $1"; else echo "  FAIL $1"; fail=1; fi; }

echo "== run 1"; run_module
# shellcheck disable=SC1091
. "$T/etc/credentials.env"
check "admin created with the stored credentials" ".portainer.admin.user == \"$PORTAINER_USER\" and .portainer.admin.pass == \"$PORTAINER_PASS\""
check "init retried after the 303 timeout"        '.portainer.init_calls == 2'
ok_if "container restarted once"                  "[[ \$(grep -c '^restart portainer' '$T/docker.log') -eq 1 ]]"
ok_if "password >= 12 chars"                      "[[ \${#PORTAINER_PASS} -ge 12 ]]"
ok_if "credentials file is 0600"                  "[[ \$(stat -c %a '$T/etc/credentials.env') == 600 ]]"
ok_if "UI bound to localhost"                     "grep -q '127.0.0.1:9000:9000' '$T/portainer/compose.yaml'"
ok_if "local docker env preconfigured"            "grep -q -- '-H unix:///var/run/docker.sock' '$T/portainer/compose.yaml'"
ok_if "password never in compose or logs"         "! grep -rq \"\$PORTAINER_PASS\" '$T/portainer' '$T/docker.log'"

echo "== run 2 (idempotent)"; run_module
check "no second init"                            '.portainer.init_calls == 2'
ok_if "credentials unchanged"                     "[[ \$(. '$T/etc/credentials.env'; echo \$PORTAINER_PASS) == '$PORTAINER_PASS' ]]"

[[ $fail -eq 0 ]] && echo "DOCKERUI TESTS PASSED" || { echo "DOCKERUI TESTS FAILED"; exit 1; }
