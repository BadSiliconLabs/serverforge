#!/usr/bin/env bash
# crowdsec in a scratch root: the local API moved off qBittorrent's 8080 (its own config, the bouncer's,
# the agent's login), SSH from the journal, the whitelist, DOCKER-USER guarded with Docker, the agent's
# password left alone. (The real install, detections and bans ran on a Debian 12 VM.)
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
R="$T/root"; mkdir -p "$R/etc/crowdsec" "$T/bin"
printf 'url: http://127.0.0.1:8080\nlogin: machine1\npassword: S3cretMachinePw\n' >"$R/etc/crowdsec/local_api_credentials.yaml"
printf '#!/bin/sh\necho "cscli $*" >>"%s/calls.log"\n' "$T" >"$T/bin/cscli"; printf '#!/bin/sh\nexit 0\n' >"$T/bin/dpkg"
chmod +x "$T/bin/"*
run_cs() (
  set -Eeuo pipefail
  export PATH="$T/bin:$PATH" DRY_RUN=0 ASSUME_YES=1 FORGE_DIR="$HERE" BACKUP_DIR="$T/backups" CURRENT_MODULE=crowdsec
  export CROWDSEC_ROOT="$R" CROWDSEC_CSCLI="$T/bin/cscli" SF_CONFIG_MODULES="base,crowdsec"
  for kv in "$@"; do export "${kv?}"; done
  # shellcheck disable=SC1091
  . "$HERE/lib/common.sh"; detect_os; PKG=apt
  is_debian_family() { return 0; }; have() { if [[ "$1" == docker ]]; then [[ -n "${FAKE_DOCKER:-}" ]]; return; fi; command -v "$1" >/dev/null 2>&1; }   # Docker present or not, whatever this machine has
  # shellcheck disable=SC1091
  . "$HERE/modules/crowdsec.sh"
  module_crowdsec
)
set +e; run_cs CROWDSEC_WHITELIST="203.0.113.5 198.51.100.0/24" >"$T/r1.log" 2>&1; rc=$?; set -e
[[ $rc -eq 0 ]] && ok "module runs" || { bad "run failed"; tail -5 "$T/r1.log"; }
grep -qx '    listen_uri: 127.0.0.1:8070' "$R/etc/crowdsec/config.yaml.local" && ok "local API on 8070 (8080 is qBittorrent's), in config.yaml.local" || bad "config.yaml.local"
grep -qx 'url: http://127.0.0.1:8070' "$R/etc/crowdsec/local_api_credentials.yaml" && grep -qx 'password: S3cretMachinePw' "$R/etc/crowdsec/local_api_credentials.yaml" \
  && ok "the agent's login points there, its password untouched" || bad "credentials: $(cat "$R/etc/crowdsec/local_api_credentials.yaml")"
B="$R/etc/crowdsec/bouncers/crowdsec-firewall-bouncer.yaml.local"
grep -qx 'api_url: http://127.0.0.1:8070/' "$B" && grep -qx 'iptables_chains: \[INPUT\]' "$B" && [[ "$(stat -c %a "$B")" == 600 ]] && ok "bouncer: same API, INPUT only without Docker" || bad "bouncer: $(cat "$B")"
grep -q '_SYSTEMD_UNIT=ssh.service' "$R/etc/crowdsec/acquis.d/serverforge-ssh.yaml" && ok "SSH read from the journal" || bad "acquisition"
W="$R/etc/crowdsec/parsers/s02-enrich/serverforge-whitelist.yaml"
grep -q '    - "203.0.113.5"' "$W" && grep -q '198.51.100.0/24' <<<"$(grep -A1 '^  cidr:' "$W")" && ok "whitelist: addresses and networks" || bad "whitelist: $(cat "$W")"
grep -q 'collections install crowdsecurity/linux crowdsecurity/sshd' "$T/calls.log" && ok "Linux/SSH detections installed" || bad "collections"
run_cs FAKE_DOCKER=1 >/dev/null 2>&1
grep -qx 'iptables_chains: \[INPUT, DOCKER-USER\]' "$B" && ok "with Docker: its published ports guarded too (DOCKER-USER)" || bad "docker chains"
run_cs >/dev/null 2>&1; [[ ! -e "$W" ]] && ok "empty whitelist: file removed" || bad "whitelist kept"
set +e; run_cs CROWDSEC_WHITELIST="not-an-ip" >/dev/null 2>&1; r1=$?; run_cs CROWDSEC_API_PORT=80 >/dev/null 2>&1; r2=$?; set -e
[[ $r1 -ne 0 && $r2 -ne 0 ]] && ok "bad whitelist entry and privileged API port refused" || bad "validation"
[[ $fail -eq 0 ]] && echo "CROWDSEC TESTS PASSED" || { echo "CROWDSEC TESTS FAILED"; exit 1; }
