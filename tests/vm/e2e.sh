#!/usr/bin/env bash
# End-to-end test on a real Debian or Ubuntu VM (QEMU): a fresh cloud image, serverforge run for real, the way a
# user would. Used by .github/workflows/vm-e2e.yml (release tags, or by hand) and runnable locally.
#
#   tests/vm/e2e.sh [WORKDIR]
#
# Checks: the dry run and the real run answer per their JSON schemas and succeed; SSH answers on the
# new port with the key and no longer on 22; a second run succeeds and --drift finds nothing; the
# login screen and --status work; the Docker module runs a container; an MCP client (tests/vm/agent.py) goes
# through the agent workflow (dry run, token, apply, refusals) and its change is made.
# Needs: qemu-system-x86_64, qemu-img, one of cloud-localds / genisoimage / xorrisofs, ssh, jq, curl.
# QEMU, QEMU_IMG, QEMU_FW (firmware dir), E2E_OS (debian12, ubuntu2404, alma9), E2E_IMAGE (a local cloud image of it), E2E_MODULES,
# E2E_EXTRA_CONFIG (more lines for config.env), E2E_MEM / E2E_CPUS (the VM's size),
# E2E_PORT / E2E_NEWPORT (the host ports, default 2222 and 2200), E2E_UPGRADE_FROM (a release to set up first:
# this code then runs over it, the upgrade test).
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
W="${1:-$(mktemp -d)}"; mkdir -p "$W"
QEMU="${QEMU:-qemu-system-x86_64}" QEMU_IMG="${QEMU_IMG:-qemu-img}"
MODULES="${E2E_MODULES:-base,user,ssh,firewall,fail2ban,updates,sysctl,anvil,notify,docker}"
PORT="${E2E_PORT:-2222}" NEWPORT="${E2E_NEWPORT:-2200}" SSH_PORT_NEW=2200   # host ports forwarded to 22 and the new SSH port
fail=0; QPID=""
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
cleanup() { [[ -n "$QPID" ]] && kill "$QPID" 2>/dev/null; return 0; }
trap cleanup EXIT

# ---- the image (checksum verified) and a throwaway disk on top of it. E2E_OS: debian12 (default), ubuntu2404 or alma9
OS="${E2E_OS:-debian12}"
case "$OS" in
  debian12) url=https://cloud.debian.org/images/cloud/bookworm/latest file=debian-12-genericcloud-amd64.qcow2 sums=SHA512SUMS sum=sha512sum label="Debian 12" pretty="Anvil Debian" first=admin ;;
  ubuntu2404) url=https://cloud-images.ubuntu.com/noble/current file=noble-server-cloudimg-amd64.img sums=SHA256SUMS sum=sha256sum label="Ubuntu 24.04" pretty="Anvil Ubuntu" first=ubuntu ;;
  alma9) url=https://repo.almalinux.org/almalinux/9/cloud/x86_64/images file=AlmaLinux-9-GenericCloud-latest.x86_64.qcow2 sums=CHECKSUM sum=sha256sum label="AlmaLinux 9" pretty="Anvil AlmaLinux" first=admin ;;
  *) echo "E2E_OS: debian12, ubuntu2404 or alma9"; exit 2 ;;
esac
IMG="${E2E_IMAGE:-$W/$file}"
if [[ ! -s "$IMG" ]]; then
  curl -fsSL -o "$IMG" "$url/$file"
  curl -fsSL -o "$W/$sums" "$url/$sums"
  (cd "$(dirname "$IMG")" && grep -E " \*?$file\$" "$W/$sums" | sed 's/ \*/  /' | "$sum" -c -) || { echo "image checksum mismatch"; exit 1; }
fi
rm -f "$W/disk.qcow2"; "$QEMU_IMG" create -q -f qcow2 -b "$IMG" -F qcow2 "$W/disk.qcow2" 20G

# ---- cloud-init: the image's first user with a fresh key (Debian: admin itself; Ubuntu: ubuntu, and serverforge
#      makes admin: Ubuntu ships an "admin" group, which useradd must cope with)
rm -f "$W/key" "$W/key.pub"; ssh-keygen -q -t ed25519 -N "" -f "$W/key"
mkdir -p "$W/seed"
printf 'instance-id: e2e\nlocal-hostname: e2e01\n' >"$W/seed/meta-data"
printf '#cloud-config\nhostname: e2e01\nusers:\n  - name: %s\n    shell: /bin/bash\n    sudo: ALL=(ALL) NOPASSWD:ALL\n    ssh_authorized_keys:\n      - %s\nssh_pwauth: false\n' "$first" "$(cat "$W/key.pub")" >"$W/seed/user-data"
if command -v cloud-localds >/dev/null; then cloud-localds "$W/seed.iso" "$W/seed/user-data" "$W/seed/meta-data"
else iso="$(command -v genisoimage || command -v xorrisofs)"; "$iso" -quiet -o "$W/seed.iso" -V cidata -J -r "$W/seed/user-data" "$W/seed/meta-data"; fi

# ---- boot (KVM when there is one)
accel=(-machine accel=tcg); [[ -w /dev/kvm ]] && accel=(-enable-kvm -cpu host)
"$QEMU" "${accel[@]}" -smp "${E2E_CPUS:-2}" -m "${E2E_MEM:-3072}" ${QEMU_FW:+-L "$QEMU_FW"} \
  -drive "file=$W/disk.qcow2,if=virtio" -drive "file=$W/seed.iso,if=virtio,media=cdrom" \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$PORT-:22,hostfwd=tcp:127.0.0.1:$NEWPORT-:$SSH_PORT_NEW" -device virtio-net-pci,netdev=n0 \
  -display none -serial "file:$W/serial.log" &
QPID=$!
vm() { local p="$1"; shift; ssh -q -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -i "$W/key" -p "$p" "${VMUSER:-admin}@127.0.0.1" "$@"; }
VMUSER="$first"   # until serverforge has made admin
for _ in $(seq 1 120); do vm "$PORT" true 2>/dev/null && break; sleep 5; done
vm "$PORT" true || { echo "the VM did not come up"; tail -20 "$W/serial.log"; exit 1; }
vm "$PORT" 'cloud-init status --wait >/dev/null 2>&1 || true'
ok "$label VM up"

# ---- serverforge in, a config like a user would write
tar -C "$HERE" --exclude=.git -czf - . | vm "$PORT" 'sudo install -d -o "$USER" /srv/serverforge && tar -xzf - -C /srv/serverforge'
vm "$PORT" "cd /srv/serverforge && cat >config.env <<EOF
MODULES=\"$MODULES\"
SSH_PORT=\"$SSH_PORT_NEW\"
ADMIN_USER=\"admin\"
ADMIN_PASSWORDLESS_SUDO=\"yes\"
ADMIN_SSH_PUBKEY=\"$(cat "$W/key.pub")\"
TIMEZONE=\"UTC\"
${E2E_EXTRA_CONFIG:-}
EOF
chmod 600 config.env"

# ---- E2E_UPGRADE_FROM=VERSION: that release first (from GitHub, its signature checked against keys/), with the
#      same config; then this code runs over it, as a user's update would
CUR="$PORT"
if [[ -n "${E2E_UPGRADE_FROM:-}" ]]; then
  v="$E2E_UPGRADE_FROM"; rel="https://github.com/BadSiliconLabs/serverforge/releases/download/v$v"
  mkdir -p "$W/old"
  for f in "serverforge-$v.tar.gz" SHA256SUMS SHA256SUMS.sig; do curl -fsSL -o "$W/old/$f" "$rel/$f" || { echo "cannot download $f of $v"; exit 1; }; done
  ssh-keygen -Y verify -f "$HERE/keys/release.allowed_signers" -I release@serverforge -n serverforge-release -s "$W/old/SHA256SUMS.sig" <"$W/old/SHA256SUMS" >/dev/null \
    && (cd "$W/old" && sha256sum -c --quiet SHA256SUMS) || { echo "release $v: signature or checksum does not match"; exit 1; }
  vm "$PORT" "sudo install -d -o \"\$USER\" /srv/sf-old && tar -xzf - -C /srv/sf-old --strip-components=1 && cp /srv/serverforge/config.env /srv/sf-old/" <"$W/old/serverforge-$v.tar.gz"
  vm "$PORT" 'cd /srv/sf-old && sudo ./setup.sh -c config.env -y --json' >"$W/old.json" 2>"$W/old.log" || true
  jq -e '.ok' "$W/old.json" >/dev/null && ok "release $v set up first (signature checked)" || { bad "release $v: $(jq -c '{failed, error}' "$W/old.json" 2>/dev/null)"; }
  CUR="$NEWPORT"; VMUSER="admin"   # the old release moved SSH and made admin already
fi

# ---- dry run, then the real run
vm "$CUR" 'cd /srv/serverforge && sudo ./setup.sh -c config.env -n --json' >"$W/plan.json" 2>"$W/plan.log" || true
python3 "$HERE/schema/check.py" "$HERE/schema/report.schema.json" <"$W/plan.json" && jq -e '.ok and .dry_run' "$W/plan.json" >/dev/null \
  && ok "dry run: ok, matches the report schema" || { bad "dry run: $(head -c 600 "$W/plan.json")"; tail -20 "$W/plan.log"; }
vm "$CUR" 'cd /srv/serverforge && sudo ./setup.sh -c config.env -y --json' >"$W/run1.json" 2>"$W/run1.log" || true
python3 "$HERE/schema/check.py" "$HERE/schema/report.schema.json" <"$W/run1.json" && jq -e '.ok and (.failed == [])' "$W/run1.json" >/dev/null \
  && ok "real run: every module ok ($(jq -r '.plan | join(",")' "$W/run1.json"))" || { bad "real run: $(jq -c '{failed, error}' "$W/run1.json" 2>/dev/null)"; jq -r '.modules[] | select(.status != "ok") | .output_tail[]?' "$W/run1.json" 2>/dev/null | tail -20; }

VMUSER="admin"; vm "$NEWPORT" 'sudo chown -R admin: /srv/serverforge' || true   # from here on as admin, made by serverforge
# ---- SSH: the new port with the key; 22 closed
vm "$NEWPORT" true && ok "SSH answers on $SSH_PORT_NEW with the key" || bad "no SSH on $SSH_PORT_NEW"
vm "$PORT" true 2>/dev/null && bad "SSH still answers on 22" || ok "SSH no longer on 22"

# ---- idempotent: a second run succeeds and nothing has drifted
vm "$NEWPORT" 'cd /srv/serverforge && sudo ./setup.sh -c config.env -y --json' >"$W/run2.json" 2>"$W/run2.log" || true
jq -e '.ok' "$W/run2.json" >/dev/null && ok "second run ok" || bad "second run: $(jq -c '{failed, error}' "$W/run2.json" 2>/dev/null)"
vm "$NEWPORT" 'cd /srv/serverforge && sudo ./setup.sh --drift --json' >"$W/drift.json" 2>/dev/null || true
jq -e '.ok and .tracked > 0' "$W/drift.json" >/dev/null && ok "no drift ($(jq .tracked "$W/drift.json") managed files)" || bad "drift: $(cat "$W/drift.json")"

# ---- what the user sees
vm "$NEWPORT" 'anvil --plain' >"$W/anvil.txt" 2>&1 || true
grep -q "$pretty" "$W/anvil.txt" && ok "login screen: $pretty" || bad "anvil: $(head -5 "$W/anvil.txt")"
vm "$NEWPORT" 'cd /srv/serverforge && sudo ./setup.sh --status --json' >"$W/status.json" 2>/dev/null || true
python3 "$HERE/schema/check.py" "$HERE/schema/status.schema.json" <"$W/status.json" && ok "--status matches its schema" || bad "status: $(head -c 300 "$W/status.json")"
if [[ ",$MODULES," == *",docker,"* ]]; then
  grep -q 'Hello from Docker' <<<"$(vm "$NEWPORT" 'sudo docker run --rm hello-world' 2>&1)" && ok "Docker runs a container" || bad "docker"
fi
# ---- the media stack (E2E_MODULES with media, medialink, medialib): what the user then opens
if [[ ",$MODULES," == *",media,"* ]]; then
  [[ "$(vm "$NEWPORT" 'curl -s http://127.0.0.1:8096/System/Info/Public' | jq -r '.StartupWizardCompleted' 2>/dev/null)" == true ]] \
    && ok "media: Jellyfin answers, its first-run wizard done by medialink" || bad "jellyfin: $(vm "$NEWPORT" 'curl -s http://127.0.0.1:8096/System/Info/Public' | head -c 200)"
  n="$(vm "$NEWPORT" 'sudo docker ps --filter label=com.docker.compose.project=media --format "{{.Status}}"' | grep -c '^Up' || true)"
  t="$(vm "$NEWPORT" 'sudo docker ps -a --filter label=com.docker.compose.project=media --format "{{.Names}}"' | grep -c . || true)"
  [[ "$t" -gt 0 && "$n" == "$t" ]] && ok "media: all $t containers up" || bad "media: $n of $t up: $(vm "$NEWPORT" 'sudo docker ps -a --filter label=com.docker.compose.project=media --format "{{.Names}} {{.Status}}"' | grep -v ' Up' | head -5)"
  if grep -q jellyseerr <<<"${E2E_EXTRA_CONFIG:-}"; then
    vm "$NEWPORT" 'curl -s http://127.0.0.1:5055/api/v1/settings/public' | jq -e '.initialized == true' >/dev/null \
      && ok "media: Seerr set up (connected to Jellyfin by medialink)" || bad "seerr: $(vm "$NEWPORT" 'curl -s http://127.0.0.1:5055/api/v1/settings/public' | head -c 200)"
  fi
fi
if [[ ",$MODULES," == *",medialib,"* ]]; then
  vm "$NEWPORT" 'p="$(sudo sed -n "s/^MEDIALIB_PORT=//p" /etc/serverforge/medialib/medialib.env 2>/dev/null)"; curl -s "http://127.0.0.1:${p:-8787}/api/stats"' | jq -e 'type == "object"' >/dev/null \
    && ok "medialib: the catalog answers" || bad "medialib: no answer"
fi
# ---- the agent workflow: an MCP client drives mcp/serverforge-mcp on the VM as an AI agent would (docs/mcp.md),
#      and the server enforces the order itself (tests/vm/agent.py): the user asked for another time zone
vm "$NEWPORT" "cd /srv/serverforge && sed -i 's|^TIMEZONE=.*|TIMEZONE=\"Europe/Rome\"|' config.env"
vm "$NEWPORT" 'python3 /srv/serverforge/tests/vm/agent.py /srv/serverforge/config.env' >"$W/agent.jsonl" 2>"$W/agent.log" || true
for s in handshake apply_without_dry_run_refused status dry_run apply token_reuse_refused changed_config_refused; do
  jq -e --arg s "$s" 'select(.step == $s) | .ok' "$W/agent.jsonl" >/dev/null && ok "agent: $s" || bad "agent: $s $(grep "\"$s\"" "$W/agent.jsonl"; tail -3 "$W/agent.log")"
done
[[ "$(vm "$NEWPORT" 'timedatectl show -p Timezone --value')" == Europe/Rome ]] && ok "agent: the change is made (time zone Europe/Rome)" || bad "time zone not changed"
vm "$NEWPORT" 'sudo systemctl poweroff' 2>/dev/null || true
[[ $fail -eq 0 ]] && echo "VM E2E PASSED" || { echo "VM E2E FAILED (files in $W)"; exit 1; }
