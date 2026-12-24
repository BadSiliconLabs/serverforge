#!/usr/bin/env bash
# Small, fast checks of shared helpers and module internals (no system changes).
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
# shellcheck disable=SC1091
. "$HERE/lib/common.sh"
DRY_RUN=0 CURRENT_MODULE=units
# (defined after common.sh, whose own ok() is a log helper)
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
expect() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }

echo "== network helpers"
expect "192.168.1.10 is private"        "$(ipv4_is_private 192.168.1.10 && echo y || echo n)" y
expect "172.31.0.1 is private"          "$(ipv4_is_private 172.31.0.1 && echo y || echo n)" y
expect "172.32.0.1 is not"              "$(ipv4_is_private 172.32.0.1 && echo y || echo n)" n
expect "100.64.1.1 (CGNAT) is not a LAN" "$(ipv4_is_private 100.64.1.1 && echo y || echo n)" n
expect "8.8.8.8 is public"              "$(ipv4_is_private 8.8.8.8 && echo y || echo n)" n
expect "cidr_network /24"               "$(cidr_network 192.168.1.77/24)" 192.168.1.0/24
expect "cidr_network /20"               "$(cidr_network 10.20.47.3/20)" 10.20.32.0/20
expect "cidr_network /32"               "$(cidr_network 10.8.0.1/32)" 10.8.0.1/32
expect "valid domain"                   "$(valid_hostname dash.example.com && echo y || echo n)" y
expect "Caddyfile injection rejected"   "$(valid_hostname 'a.com { evil }' && echo y || echo n)" n
expect "leading dash rejected"          "$(valid_hostname -x.com && echo y || echo n)" n
expect "trim keeps inner quotes"        "$(trim "  Bob's \"NAS\"  ")" "Bob's \"NAS\""

echo "== tcp_listening (reads /proc, no ss/netstat)"
PORT="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')"
python3 -c 'import socket,sys,time;s=socket.socket();s.bind(("127.0.0.1",int(sys.argv[1])));s.listen();time.sleep(30)' "$PORT" &
L=$!
for _ in $(seq 1 30); do tcp_listening "$PORT" && break; sleep 0.1; done
expect "open port detected"   "$(tcp_listening "$PORT" && echo y || echo n)" y
kill "$L"; wait "$L" 2>/dev/null || true
expect "closed port not detected" "$(tcp_listening "$PORT" && echo y || echo n)" n

echo "== write_file_checked"
printf 'good\n' | write_file_checked "$T/f" 0640 grep -q good {} >/dev/null 2>&1
expect "valid content written with its mode" "$(cat "$T/f") $(stat -c %a "$T/f")" "good 640"
printf 'bad\n' | write_file_checked "$T/f" 0640 grep -q good {} >/dev/null 2>&1 && bad "invalid content accepted" || ok "invalid content refused"
expect "old content kept" "$(cat "$T/f")" good

echo "== base: /etc/hosts keeps the domain when the host is renamed"
# shellcheck disable=SC1091
. "$HERE/modules/base.sh"
printf '127.0.0.1 localhost\n127.0.1.1 oldbox.example.com oldbox\n::1 localhost\n' >"$T/hosts"
_base_hosts_rename oldbox nas01 "$T/hosts"
expect "renamed in place, FQDN kept" "$(grep '^127.0.1.1' "$T/hosts")" "127.0.1.1 nas01.example.com nas01"
expect "already named: nothing to do" "$(_base_hosts_has nas01 "$T/hosts" && echo y || echo n)" y
printf '127.0.0.1 localhost\n' >"$T/hosts2"
_base_hosts_rename oldbox nas01 "$T/hosts2"
expect "missing line added"          "$(grep '^127.0.1.1' "$T/hosts2")" "127.0.1.1 nas01"
printf '127.0.1.1\tubuntu\n' >"$T/hosts3"
_base_hosts_rename oldbox nas01 "$T/hosts3"
expect "unrelated name kept, ours added" "$(grep '^127.0.1.1' "$T/hosts3")" "127.0.1.1	ubuntu nas01"

echo "== user: SSH key validation"
# shellcheck disable=SC1091
. "$HERE/modules/user.sh"
K="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl me@laptop"
expect "a key with Windows line endings is cleaned" "$(_user_valid_keys "$K"$'\r')" "$K"
expect "comments and blank lines are skipped"       "$(_user_valid_keys "# mine"$'\n\n'"$K")" "$K"
_user_valid_keys "$K"$'\n'"not a key at all" >/dev/null && bad "garbage accepted" || ok "a garbage line is refused"

echo "== docker: daemon.json merge keeps your settings"
# shellcheck disable=SC1091
. "$HERE/modules/docker.sh"
M="$(_docker_daemon_json '{"registry-mirrors":["https://m.example"],"log-opts":{"max-size":"50m"}}' "")"
expect "your registry mirror kept"   "$(jq -r '."registry-mirrors"[0]' <<<"$M")" "https://m.example"
expect "your log size kept"          "$(jq -r '."log-opts"."max-size"' <<<"$M")" "50m"
expect "our defaults filled in"      "$(jq -r '."log-opts"."max-file" + " " + (."live-restore"|tostring)' <<<"$M")" "3 true"
expect "DOCKER_DATA_ROOT wins"       "$(_docker_daemon_json '{"data-root":"/old"}' /srv/docker | jq -r '."data-root"')" "/srv/docker"
J="$(_docker_daemon_json '{"log-driver":"journald"}' "")"
expect "journald: no max-size added (dockerd would refuse it)" "$(jq -c '."log-opts" // "none"' <<<"$J") $(jq -r '."log-driver"' <<<"$J")" '"none" journald'
expect "json-file: rotation added"   "$(_docker_daemon_json '{"log-driver":"json-file"}' "" | jq -r '."log-driver" + " " + ."log-opts"."max-size"')" "json-file 10m"
expect "swarm node: no live-restore" "$(_docker_daemon_json '{}' "" 1 | jq -r '."live-restore" // "absent"')" "absent"
expect "your live-restore=false kept" "$(_docker_daemon_json '{"live-restore":false}' "" | jq -r '."live-restore"')" "false"
expect "idempotent"                  "$(_docker_daemon_json "$M" "" | jq -c .)" "$(jq -c . <<<"$M")"

echo "== nas: Samba parameter name by version"
# shellcheck disable=SC1091
. "$HERE/modules/nas.sh"
mkdir -p "$T/bin"
printf '#!/bin/sh\necho "Version 4.13.13-Debian"\n' >"$T/bin/smbd"; chmod +x "$T/bin/smbd"
expect "Samba 4.13 -> smb encrypt"        "$(PATH="$T/bin:$PATH" _nas_encrypt_line | xargs)" "smb encrypt = desired"
printf '#!/bin/sh\necho "Version 4.19.5-Ubuntu"\n' >"$T/bin/smbd"
expect "Samba 4.19 -> server smb encrypt" "$(PATH="$T/bin:$PATH" _nas_encrypt_line | xargs)" "server smb encrypt = desired"

echo "== media: existing folders are never re-owned"
mkdir -p "$T/media/movies"
MEDIA_ROOT="$T/media" MEDIA_CONFIG_ROOT="$T/appdata" "$HERE/setup.sh" -n -m media >"$T/out" 2>&1 || true
grep -q 'chown -R' "$T/out" && bad "recursive chown" || ok "no recursive chown"
grep -q "chown [0-9]*:[0-9]* $T/media/movies$" "$T/out" && bad "existing folder re-owned" || ok "existing folder left alone"
grep -q "chown [0-9]*:[0-9]* $T/media/tv$" "$T/out" && ok "new folder handed to the media user" || bad "new folder not chowned"
MEDIA_SERVICES="jellyfin,plex" "$HERE/setup.sh" -n -m media >"$T/out" 2>&1 || true
grep -q "unknown service in MEDIA_SERVICES: 'plex'" "$T/out" && ok "unknown media service refused" || bad "typo in MEDIA_SERVICES accepted"

echo "== keep_config_copy (1.8.0 locked /etc/serverforge to 0700)"
K="$T/kc/serverforge"; mkdir -p "$K/dashboard"; chmod 0700 "$K"; printf 'MODULES="base"\n' >"$T/kc.env"
( . "$HERE/lib/common.sh"; keep_config_copy "$T/kc.env" "$K/config.env" )
expect "the folder 0755 again (the dashboard can reach its config)" "$(stat -c %a "$K")" 755
expect "the copy root-only" "$(stat -c %a "$K/config.env")" 600
cmp -s "$T/kc.env" "$K/config.env" && ok "the copy is the config" || bad "copy differs"
chmod 0750 "$K"; ( . "$HERE/lib/common.sh"; keep_config_copy "$T/kc.env" "$K/config.env" )
expect "a mode you chose yourself is left alone" "$(stat -c %a "$K")" 750
( . "$HERE/lib/common.sh"; keep_config_copy "$T/kc.env" "$T/kc2/new/config.env" )
expect "a missing folder is made 0755" "$(stat -c %a "$T/kc2/new")" 755

[[ $fail -eq 0 ]] && echo "UNIT TESTS PASSED" || { echo "UNIT TESTS FAILED"; exit 1; }
