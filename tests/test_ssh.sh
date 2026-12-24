#!/usr/bin/env bash
# modules/ssh.sh against fake sshd/systemctl/ufw/sudo/getent, in a temp config dir:
# lockout guards, port changes (incl. Ubuntu's socket activation), port conflicts, rollback,
# root handling, idempotency.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
cleanup() { [[ -f "$T/listener.pid" ]] && kill "$(cat "$T/listener.pid")" 2>/dev/null; [[ -n "${BUSY:-}" ]] && kill "$BUSY" 2>/dev/null; rm -rf "$T"; }
trap cleanup EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
freeport() { python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])'; }
P1="$(freeport)"; P2="$(freeport)"; P3="$(freeport)"   # sshd's current port, a new port, a port that will fail

mkdir -p "$T/bin" "$T/ssh" "$T/home/admin/.ssh" "$T/home/root/.ssh" "$T/state"
CONF="$T/ssh/sshd_config.d/00-serverforge.conf"
echo "$P1" >"$T/state/ports"

# sshd: -t validates (state/sshd_rc), -T prints the effective ports (state/ports)
cat >"$T/bin/sshd" <<EOS
#!/usr/bin/env bash
echo "sshd \$*" >>"$T/calls"
case "\$1" in
  -T) for p in \$(cat "$T/state/ports"); do echo "port \$p"; done; echo "listenaddress 0.0.0.0:\$(head -n1 "$T/state/ports")" ;;
  *)  exit "\$(cat "$T/state/sshd_rc" 2>/dev/null || echo 0)" ;;
esac
EOS
# systemctl: a reload/restart starts a fake sshd (it sends an SSH banner) on the port in the drop-in
cat >"$T/bin/systemctl" <<EOS
#!/usr/bin/env bash
echo "systemctl \$*" >>"$T/calls"
serve() {
  local port
  port="\$(awk '/^Port /{print \$2}' "$CONF" 2>/dev/null)"; port="\${port:-\$(head -n1 "$T/state/ports")}"
  [[ -f "$T/listener.pid" ]] && kill "\$(cat "$T/listener.pid")" 2>/dev/null && sleep 0.2
  [[ "\$port" == "\$(cat "$T/state/fail_port" 2>/dev/null)" ]] && return 0   # sshd cannot come up there
  python3 -c '
import socket, sys
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen()
while True:
    c, _ = s.accept(); c.sendall(b"SSH-2.0-OpenSSH_fake\r\n"); c.close()
' "\$port" >/dev/null 2>&1 &
  echo \$! >"$T/listener.pid"; sleep 0.4
}
case "\$*" in
  "is-active --quiet ssh.socket") [[ -f "$T/state/socket" ]] ;;
  "list-unit-files ssh.service") echo "ssh.service enabled enabled" ;;
  "restart ssh.socket"|"reload ssh"|"restart ssh") serve ;;
  *) exit 0 ;;
esac
EOS
cat >"$T/bin/ufw" <<EOS
#!/usr/bin/env bash
case "\$1" in status) echo "Status: active" ;; *) echo "ufw \$*" >>"$T/calls" ;; esac
EOS
# getent: homes under \$T; shadow hash set only for users listed in state/passwords
cat >"$T/bin/getent" <<EOS
#!/usr/bin/env bash
case "\$1" in
  passwd) [[ "\$2" == admin || "\$2" == root ]] && echo "\$2:x:0:0::$T/home/\$2:/bin/bash" ;;
  shadow) if grep -qx "\$2" "$T/state/passwords" 2>/dev/null; then echo "\$2:\\\$6\\\$salt\\\$hash:19000:0:99999:7:::"; else echo "\$2:!:19000:0:99999:7:::"; fi ;;
esac
EOS
# sudo -n -l -U admin ; state/sudo = none | yes | nopasswd
cat >"$T/bin/sudo" <<EOS
#!/usr/bin/env bash
case "\$(cat "$T/state/sudo" 2>/dev/null || echo none)" in
  yes)      echo "User admin may run the following commands on box:"; echo "    (ALL : ALL) ALL" ;;
  nopasswd) echo "User admin may run the following commands on box:"; echo "    (ALL) NOPASSWD: ALL" ;;
  *)        echo "User admin is not allowed to run sudo on box." ;;
esac
EOS
chmod +x "$T"/bin/*
printf 'Include %s/ssh/sshd_config.d/*.conf\nPort 22\n' "$T" >"$T/ssh/sshd_config"

run_ssh() { # PORT [VAR=value...] -> RC
  local port="$1"; shift
  set +e
  (
    set -Eeuo pipefail
    export PATH="$T/bin:$PATH" DRY_RUN=0 ASSUME_YES=1 SSHD_DIR="$T/ssh" BACKUP_DIR="$T/backups"
    export ADMIN_USER=admin SSH_PORT="$port" CURRENT_MODULE=ssh SSH_ALLOW_USERS="" SSH_PERMIT_ROOT=""
    for kv in "$@"; do export "${kv?}"; done
    # shellcheck disable=SC1091
    . "$HERE/lib/common.sh"; detect_os; PKG="none"
    # shellcheck disable=SC1091
    . "$HERE/modules/ssh.sh"
    module_ssh
  ) >"$T/out" 2>&1
  RC=$?
  set -e
}
has()   { grep -qx -- "$1" "$CONF"; }
key()   { echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGtestkeytestkeytestkeytestkeytestkey test" >"$T/home/$1/.ssh/authorized_keys"; }
nokey() { rm -f "$T/home/$1/.ssh/authorized_keys"; }

echo "== admin with key + password + sudo moves sshd to a new port (Ubuntu socket activation)"
key admin; echo admin >"$T/state/passwords"; echo yes >"$T/state/sudo"; touch "$T/state/socket"; : >"$T/calls"
run_ssh "$P2"
[[ $RC -eq 0 ]] && ok "module succeeded" || { bad "module failed (rc=$RC)"; cat "$T/out"; }
has "Port $P2" && has "PasswordAuthentication no" && has "PermitRootLogin no" && has "AllowUsers admin" \
  && ok "hardened: key-only, no root login, AllowUsers" || { bad "unexpected config"; cat "$CONF"; }
grep -q "^ufw allow $P2/tcp" "$T/calls" && ok "new port opened in ufw" || bad "port not opened in ufw"
[[ "$(grep -n "ufw allow $P2/tcp" "$T/calls" | head -1 | cut -d: -f1)" -lt "$(grep -n 'systemctl restart ssh.socket' "$T/calls" | head -1 | cut -d: -f1)" ]] \
  && ok "port opened BEFORE sshd moved to it" || bad "port opened too late"
grep -q 'systemctl daemon-reload' "$T/calls" && grep -q 'systemctl restart ssh.socket' "$T/calls" \
  && ok "socket activation: daemon-reload + restart ssh.socket" || bad "ssh.socket not restarted"
grep -q "sshd -t -f $T/ssh/sshd_config" "$T/calls" && ok "config validated with sshd -t" || bad "no validation"
echo "$P2" >"$T/state/ports"   # sshd now really is on P2

echo "== same state again (idempotent)"
: >"$T/calls"; run_ssh "$P2"
[[ $RC -eq 0 ]] && ! grep -q 'restart ssh.socket\|reload ssh' "$T/calls" && ok "unchanged config: no reload" || bad "reloaded although nothing changed"

echo "== admin has a key but NO password and no NOPASSWD (a typical -y run): must not lose root"
: >"$T/state/passwords"; run_ssh "$P2"
[[ $RC -eq 0 ]] && ok "module succeeded" || { bad "module failed"; cat "$T/out"; }
! grep -q '^PermitRootLogin' "$CONF" && ! grep -q '^AllowUsers' "$CONF" && grep -q 'admin-not-ready' "$CONF" \
  && ok "root login and AllowUsers left alone (admin could not sudo)" || { bad "root access would be lost"; cat "$CONF"; }
has "PasswordAuthentication no" && ok "still key-only (a key exists)" || bad "password auth changed"
grep -q "can both log in and use sudo" "$T/out" && ok "explains why" || bad "no warning"

echo "== no key, but a password and sudo: password logins stay on"
nokey admin; echo admin >"$T/state/passwords"; run_ssh "$P2"
has "PasswordAuthentication yes" && has "PermitRootLogin no" && ok "password auth kept, root login off" || { bad "wrong lockout handling"; cat "$CONF"; }

echo "== passwordless sudo (cloud images): counts as able to sudo"
: >"$T/state/passwords"; echo nopasswd >"$T/state/sudo"; key admin; run_ssh "$P2"
has "PermitRootLogin no" && has "AllowUsers admin" && ok "NOPASSWD sudo is enough to restrict root" || { bad "NOPASSWD not recognised"; cat "$CONF"; }

echo "== no sudo rights at all"
echo admin >"$T/state/passwords"; echo none >"$T/state/sudo"; run_ssh "$P2"
! grep -q '^PermitRootLogin' "$CONF" && ok "root login left alone" || bad "root login disabled for a user without sudo"

echo "== root kept as a fallback in AllowUsers, but PermitRootLogin=no: root's key must not count"
nokey admin; key root; : >"$T/state/passwords"; echo yes >"$T/state/sudo"
run_ssh "$P2" SSH_ALLOW_USERS="root admin" SSH_PERMIT_ROOT=no
has "PasswordAuthentication yes" && ok "password logins stay on (root cannot use its key)" || { bad "key-only although nobody can log in"; cat "$CONF"; }
! grep -q '^PermitRootLogin' "$CONF" && ok "root login not switched off (nobody else can get in)" || { bad "lockout: root off, admin cannot log in"; cat "$CONF"; }
run_ssh "$P2" SSH_ALLOW_USERS="root admin" SSH_PERMIT_ROOT=prohibit-password
has "PermitRootLogin prohibit-password" && has "PasswordAuthentication no" && ok "with prohibit-password root's key does count" || { bad "root key ignored"; cat "$CONF"; }
nokey root; key admin; echo admin >"$T/state/passwords"

echo "== sshd rejects the config: the previous file is restored exactly"
run_ssh "$P2"; cp "$CONF" "$T/good.conf"
echo 1 >"$T/state/sshd_rc"
run_ssh "$P3"
rm -f "$T/state/sshd_rc"
[[ $RC -ne 0 ]] && ok "module reports failure" || bad "failure not reported"
cmp -s "$CONF" "$T/good.conf" && ok "previous config restored" || { bad "config not restored"; diff "$T/good.conf" "$CONF"; }

echo "== the new port is taken by another program (e.g. a container): refused before anything changes"
python3 -c 'import socket,sys,time;s=socket.socket();s.bind(("127.0.0.1",int(sys.argv[1])));s.listen();time.sleep(60)' "$P3" &
BUSY=$!; sleep 0.4; : >"$T/calls"
run_ssh "$P3"
kill "$BUSY" 2>/dev/null; wait "$BUSY" 2>/dev/null || true; BUSY=""
[[ $RC -ne 0 ]] && grep -q "already used by another program" "$T/out" && ok "refused with a clear message" || { bad "port conflict not detected"; cat "$T/out"; }
cmp -s "$CONF" "$T/good.conf" && ! grep -q 'restart\|reload' "$T/calls" && ok "config untouched, nothing reloaded" || bad "changed things anyway"

echo "== sshd does not come up on the new port: old config back, re-applied, module fails"
echo "$P3" >"$T/state/fail_port"; : >"$T/calls"
run_ssh "$P3"
rm -f "$T/state/fail_port"
[[ $RC -ne 0 ]] && ok "module fails" || bad "failure not reported"
cmp -s "$CONF" "$T/good.conf" && ok "previous config restored" || { bad "config not restored"; cat "$CONF"; }
grep -q "answers on its previous settings again (port $P2)" "$T/out" && ok "sshd verified back on port $P2" || { bad "no verified rollback"; tail -5 "$T/out"; }

echo "== classic (non-socket) sshd"
rm -f "$T/state/socket"; : >"$T/calls"; nokey admin
run_ssh "$P2"
grep -q 'systemctl reload ssh' "$T/calls" && [[ $RC -eq 0 ]] && ok "reload ssh + banner check" || { bad "classic service path"; tail -5 "$T/out"; }

echo "== no Include line in sshd_config: it is added"
printf 'Port 22\n' >"$T/ssh/sshd_config"; key admin; run_ssh "$P2"
grep -q "^Include $T/ssh/sshd_config.d/\*.conf" <<<"$(head -1 "$T/ssh/sshd_config")" && ok "Include added at the top" || bad "Include missing"

[[ $fail -eq 0 ]] && echo "SSH TESTS PASSED" || { echo "SSH TESTS FAILED"; exit 1; }
