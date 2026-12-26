#!/usr/bin/env bash
# Lint + every test, with a summary.  Usage: tests/run_all.sh [--system]
#
# Most tests run in temp dirs against mocks and fakes and leave the machine alone. Tests marked
# "system" install real files (a system user, /opt/serverforge-dashboard, a unit in
# /etc/systemd/system): they only run with --system, meant for CI or a throwaway VM/container.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SYSTEM=0
[[ "${1:-}" == "--system" ]] && SYSTEM=1
cd "$HERE" || exit 1

results=() failed=0
record() { # name status seconds
  results+=("$(printf '  %-24s %-6s %4ss' "$1" "$2" "$3")")
  [[ "$2" == "FAIL" ]] && failed=1
  return 0
}
run_test() { # name script [system]
  local name="$1" script="$2" kind="${3:-}" start=$SECONDS log
  if [[ "$kind" == "system" && $SYSTEM -eq 0 ]]; then record "$name" "skip" 0; return 0; fi
  if [[ "$kind" == "system" && $EUID -ne 0 ]]; then echo "$name needs root"; record "$name" "FAIL" 0; return 0; fi
  log="$(mktemp)"
  echo "=== $name"
  if bash "$script" >"$log" 2>&1; then
    if grep -q '^SKIP' "$log"; then record "$name" "skip" $((SECONDS - start)); else record "$name" "ok" $((SECONDS - start)); fi
  else
    record "$name" "FAIL" $((SECONDS - start))
    # every failed check first (they can be far up in a long log), then how it ended
    grep -E '^ *FAIL' "$log" | sed 's/^/    /' || true
    echo "    ..."; tail -n 40 "$log" | sed 's/^/    /'
  fi
  rm -f "$log"
}

echo "=== lint"
start=$SECONDS lint_ok=1
for f in setup.sh install.sh tools/release.sh lib/*.sh lib/medialink/*.sh modules/*.sh addons/*/module.sh addons/*/actions/* tests/*.sh tests/vm/*.sh anvil/anvil anvil/anvil-os notify/sf-notify notify/sf-health links/sf-links media/sf-diskguard pool/sf-snapraid docker/sf-image-updates docker/sf-app-update backup/serverforge-restore-test ddns/sf-ddns; do bash -n "$f" || lint_ok=0; done
if command -v zsh >/dev/null; then zsh -n anvil/anvil.zsh-theme || lint_ok=0; fi
if command -v shellcheck >/dev/null; then
  shellcheck -x -S warning setup.sh install.sh tools/release.sh lib/*.sh lib/medialink/*.sh modules/*.sh addons/*/module.sh addons/*/actions/* tests/*.sh tests/vm/*.sh anvil/anvil anvil/anvil-os notify/sf-notify notify/sf-health links/sf-links media/sf-diskguard pool/sf-snapraid docker/sf-image-updates docker/sf-app-update backup/serverforge-restore-test ddns/sf-ddns || lint_ok=0
else
  echo "    (shellcheck not installed: only syntax was checked)"
fi
python3 -m py_compile dashboard/app.py dashboard/common.py dashboard/sysinfo.py dashboard/dockerinfo.py tests/mock_media.py || lint_ok=0
python3 -c 'import ast,sys; [ast.parse(open(f).read()) for f in sys.argv[1:]]' medialib/medialib mcp/serverforge-mcp schema/check.py media/sf-jellyfin-discovery medialib/catalog.py gateway/sf-gateway plugins/sf-plugins || lint_ok=0
rm -rf dashboard/__pycache__ tests/__pycache__
# a module that installs a long-running service must restart it when its code changes (a running daemon
# keeps the old code in memory: medialib's API did, after 1.9.0)
for f in modules/*.sh; do
  if grep -qE '^Restart=(on-failure|always)' "$f" && ! grep -qE 'systemctl restart|svc_restart' "$f"; then
    echo "    $f: installs a long-running service but never restarts it after an update"; lint_ok=0
  fi
done
# a module run inside && / || / if has errexit off: a failure in the middle of it would pass unnoticed
python3 tools/lint-tests.py . || lint_ok=0
if command -v node >/dev/null; then node --check dashboard/static/app.js || lint_ok=0; fi
if [[ $lint_ok -eq 1 ]]; then record lint ok $((SECONDS - start)); else record lint FAIL $((SECONDS - start)); fi

run_test "helpers + internals"  tests/test_units.sh
run_test "setup.sh runner"      tests/test_setup.sh
run_test "mcp server"           tests/test_mcp.sh
run_test "ssh lockout guards"   tests/test_ssh.sh
run_test "ssh two-factor"       tests/test_ssh2fa.sh
run_test "wireguard clients"    tests/test_vpn.sh
run_test "tailscale"            tests/test_tailscale.sh
run_test "firewall (ipv4+ipv6)"  tests/test_firewall.sh
run_test "backup (restic)"      tests/test_backup.sh
run_test "dockerui (portainer)" tests/test_dockerui.sh
run_test "drift"                tests/test_drift.sh
run_test "ddns"                 tests/test_ddns.sh
run_test "crowdsec"             tests/test_crowdsec.sh
run_test "remove a module"      tests/test_remove.sh
run_test "rebuild from backups" tests/test_rebuild.sh
run_test "cloudflare tunnel"    tests/test_cftunnel.sh
run_test "wanted list"          tests/test_wanted.sh
run_test "catalog + jellyseerr"  tests/test_catalog.sh
run_test "gateway (app login)"  tests/test_gateway.sh
run_test "plugins (all services)" tests/test_plugins.sh
run_test "add-ons (minecraft)"   tests/test_addons.sh
run_test "signed install"        tests/test_install.sh
run_test "jellyfin discovery"   tests/test_jf_discovery.sh
run_test "links (connections)"  tests/test_links.sh
run_test "dns (adguard)"        tests/test_dns.sh
run_test "sso (authelia)"       tests/test_sso.sh
run_test "notify + health"      tests/test_notify.sh
run_test "pool (mergerfs+snapraid)" tests/test_pool.sh
run_test "ups (nut)"            tests/test_ups.sh
run_test "gpu (intel/amd)"      tests/test_gpu.sh
run_test "media (compose, routes)" tests/test_media.sh
run_test "image updates"        tests/test_image_updates.sh
run_test "medialib (catalog)"   tests/test_medialib.sh
run_test "medialink + steps"    tests/test_medialink.sh
run_test "wizard"               tests/test_wizard.sh
run_test "anvil identity"       tests/test_anvil.sh
run_test "design tokens"        tests/test_design.sh
run_test "config templates"     tests/test_templates.sh
run_test "encrypted config (age)" tests/test_age.sh
run_test "iptv (tunarr)"        tests/test_iptv.sh
run_test "cloud (nextcloud)"    tests/test_cloud.sh
run_test "photos (immich)"      tests/test_photos.sh
run_test "apps (vaultwarden...)" tests/test_apps.sh
run_test "dashboard app"        tests/test_dashboard.sh
run_test "dashboard GPU load"   tests/test_dashboard_gpu.sh
run_test "dashboard layout"     tests/test_dashboard_layout.sh
run_test "dashboard module"     tests/test_dashboard_module.sh system

echo
printf '%s\n' "${results[@]}"
if [[ $failed -eq 0 ]]; then echo "ALL GREEN"; else echo "SOMETHING FAILED"; fi
[[ $SYSTEM -eq 1 ]] || echo "(system tests skipped: run with --system on a throwaway machine or in CI)"
exit "$failed"
