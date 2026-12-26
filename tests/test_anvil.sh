#!/usr/bin/env bash
# The Anvil identity: anvil-os (renaming in /etc/os-release, upgrades, restore), the anvil screen,
# the zsh theme, and modules/anvil.sh end to end in a scratch root (ANVIL_ROOT).
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
expect() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }
# shellcheck disable=SC1090
osval() { ( . "$1" >/dev/null 2>&1; printf '%s' "${!2:-}" ); }
AOS="$HERE/anvil/anvil-os"

debian12() { cat <<'EOF'
PRETTY_NAME="Debian GNU/Linux 12 (bookworm)"
NAME="Debian GNU/Linux"
VERSION_ID="12"
VERSION="12 (bookworm)"
VERSION_CODENAME=bookworm
ID=debian
HOME_URL="https://www.debian.org/"
EOF
}

echo "== anvil-os on Debian (/etc/os-release links to /usr/lib/os-release)"
D="$T/deb"; mkdir -p "$D/etc" "$D/usr/lib"
debian12 >"$D/usr/lib/os-release"; ln -s ../usr/lib/os-release "$D/etc/os-release"
ANVIL_ROOT="$D" "$AOS" apply >/dev/null
F="$D/etc/os-release"
[[ -f "$F" && ! -L "$F" ]] && ok "the link is replaced by a file" || bad "still a link"
expect "NAME"                 "$(osval "$F" NAME)" "Anvil Debian GNU/Linux"
expect "PRETTY_NAME"          "$(osval "$F" PRETTY_NAME)" "Anvil Debian GNU/Linux 12 (bookworm)"
expect "ID unchanged (apt, Docker repos)" "$(osval "$F" ID) $(osval "$F" VERSION_ID) $(osval "$F" VERSION_CODENAME)" "debian 12 bookworm"
expect "original name kept"   "$(osval "$F" ANVIL_BASE_PRETTY_NAME)" "Debian GNU/Linux 12 (bookworm)"
expect "distribution file untouched" "$(debian12 | cmp -s - "$D/usr/lib/os-release" && echo y)" y
expect "mode 644"             "$(stat -c %a "$F")" 644
before="$(md5sum <"$F")"; ino="$(stat -c %i "$F")"
ANVIL_ROOT="$D" "$AOS" apply >/dev/null
expect "second apply: no double 'Anvil', file not rewritten" "$(md5sum <"$F") $(stat -c %i "$F")" "$before $ino"
expect "status" "$(ANVIL_ROOT="$D" "$AOS" status | head -n 1)" "renamed: Anvil Debian GNU/Linux 12 (bookworm)  (base: Debian GNU/Linux 12 (bookworm))"
# a release upgrade: base-files ships a new file and puts the link back
debian12 | sed 's/12/13/g; s/bookworm/trixie/g' >"$D/usr/lib/os-release"; rm "$F"; ln -s ../usr/lib/os-release "$F"
ANVIL_ROOT="$D" "$AOS" apply --quiet
expect "after an upgrade: renamed again, new version" "$(osval "$F" PRETTY_NAME)" "Anvil Debian GNU/Linux 13 (trixie)"
ANVIL_ROOT="$D" "$AOS" restore >/dev/null
expect "restore puts the original link back" "$(readlink "$F")" "../usr/lib/os-release"
expect "restored name" "$(osval "$F" PRETTY_NAME)" "Debian GNU/Linux 13 (trixie)"

echo "== the anvil drawing in the dashboard is the same as the source drawing"
d() { python3 -c 'import re,sys; s=open(sys.argv[1]).read(); print(" ".join(re.search(r"<path fill=\"[^\"]+\" d=\"([^\"]+)\"", s).group(1).split()))' "$1"; }
expect "dashboard/static/anvil.svg path = anvil/art/anvil.svg path" "$(d "$HERE/dashboard/static/anvil.svg")" "$(d "$HERE/anvil/art/anvil.svg")"
expect "anvil --logo: the logo alone, no blank lines on top" "$("$HERE/anvil/anvil" --logo | head -n 1)" "              _______________________"

echo "== the console banner: getty drop-ins, /etc/issue (a base-files conffile) never touched"
G="$T/getty"; mkdir -p "$G/etc" "$G/usr/lib" "$G/lib/systemd/system"
debian12 >"$G/usr/lib/os-release"; ln -s ../usr/lib/os-release "$G/etc/os-release"
printf 'Debian GNU/Linux 12 \\n \\l\n\n' >"$G/etc/issue"; cp "$G/etc/issue" "$T/issue.orig"
printf '[Service]\nExecStart=-/sbin/agetty -o %s --noclear - $TERM\n' "'-p -- \\\\u'" >"$G/lib/systemd/system/getty@.service"
printf '[Service]\nExecStart=-/sbin/agetty -o %s --keep-baud 115200,57600,38400,9600 - $TERM\n' "'-p -- \\\\u'" >"$G/lib/systemd/system/serial-getty@.service"
ANVIL_ROOT="$G" "$AOS" apply >/dev/null
GD="$G/etc/systemd/system/getty@.service.d/anvil-issue.conf"
expect "getty: the distribution's command, plus our banner" "$(sed -n 4p "$GD")" "ExecStart=-/sbin/agetty --issue-file /etc/anvil/issue -o '-p -- \\\\u' --noclear - \$TERM"
expect "getty: ExecStart reset first" "$(sed -n 2,3p "$GD" | tr '\n' ' ')" "[Service] ExecStart= "
grep -q -- '--issue-file /etc/anvil/issue .*--keep-baud' "$G/etc/systemd/system/serial-getty@.service.d/anvil-issue.conf" && ok "serial console too" || bad "serial getty"
expect "banner follows os-release (agetty \\S)" "$(head -n 1 "$G/etc/anvil/issue")" '\S{PRETTY_NAME} \n \l'
cmp -s "$G/etc/issue" "$T/issue.orig" && ok "/etc/issue untouched (no conffile question at upgrades)" || bad "/etc/issue changed"
before="$(md5sum <"$GD")"; ANVIL_ROOT="$G" "$AOS" apply --quiet
expect "second apply: drop-in unchanged" "$(md5sum <"$GD")" "$before"
sed -i 's/--noclear/--noclear --8bits/' "$G/lib/systemd/system/getty@.service"; ANVIL_ROOT="$G" "$AOS" apply --quiet
grep -q -- '--noclear --8bits' "$GD" && ok "a changed distribution unit is followed" || bad "stale drop-in"
expect "status names the banner" "$(ANVIL_ROOT="$G" "$AOS" status | tail -n 1)" "console banner: Anvil ($G/etc/anvil/issue)"
ANVIL_ROOT="$G" "$AOS" restore >/dev/null
[[ ! -e "$GD" && ! -d "$G/etc/systemd/system/getty@.service.d" && ! -e "$G/etc/anvil/issue" ]] && ok "restore removes the drop-ins and the banner" || bad "restore left files"
# agetty --show-issue needs a terminal: give it one with script(1), where both exist
if command -v agetty >/dev/null && command -v script >/dev/null && grep -q -- --show-issue <<<"$(agetty --help 2>&1)"; then
  ANVIL_ROOT="$G" "$AOS" apply >/dev/null
  shown="$(script -qc "agetty --show-issue --issue-file $G/etc/anvil/issue" /dev/null 2>/dev/null </dev/null | tr -d '\r\n')"
  [[ "$shown" == *"$(. /etc/os-release; echo "$PRETTY_NAME")"* ]] && ok "agetty renders it with this system's name" || bad "agetty rendering: '$shown'"
fi

echo "== anvil-os on Ubuntu, and serverforge's own detection afterwards"
U="$T/ubu"; mkdir -p "$U/etc" "$U/usr/lib"
cat >"$U/usr/lib/os-release" <<'EOF'
PRETTY_NAME="Ubuntu 24.04.1 LTS"
NAME="Ubuntu"
VERSION_ID="24.04"
VERSION="24.04.1 LTS (Noble Numbat)"
VERSION_CODENAME=noble
ID=ubuntu
ID_LIKE=debian
UBUNTU_CODENAME=noble
EOF
ln -s ../usr/lib/os-release "$U/etc/os-release"
ANVIL_ROOT="$U" "$AOS" apply >/dev/null
expect "Ubuntu becomes Anvil Ubuntu" "$(osval "$U/etc/os-release" NAME) | $(osval "$U/etc/os-release" PRETTY_NAME)" "Anvil Ubuntu | Anvil Ubuntu 24.04.1 LTS"
expect "codenames the Docker module reads" "$(osval "$U/etc/os-release" UBUNTU_CODENAME) $(osval "$U/etc/os-release" ID_LIKE)" "noble debian"

echo "== anvil-os without /usr/lib/os-release (a plain file), odd characters"
P="$T/plain"; mkdir -p "$P/etc"
printf 'NAME=Weird\\ OS\nPRETTY_NAME="Weird \\"quoted\\" $HOME `x` OS 1"\nID=weird\n' >"$P/etc/os-release"
orig="$(osval "$P/etc/os-release" PRETTY_NAME)"
ANVIL_ROOT="$P" "$AOS" apply >/dev/null
expect "unquoted value"  "$(osval "$P/etc/os-release" NAME)" "Anvil Weird OS"
expect "quotes, \$ and backticks survive" "$(osval "$P/etc/os-release" PRETTY_NAME)" "Anvil $orig"
[[ -f "$P/var/lib/anvil/os-release.orig" ]] && ok "original saved before the first change" || bad "no saved original"
ANVIL_ROOT="$P" "$AOS" restore >/dev/null
expect "restored from the saved copy" "$(osval "$P/etc/os-release" PRETTY_NAME)" "$orig"
M="$T/min"; mkdir -p "$M/etc"; printf 'ID=tiny\n' >"$M/etc/os-release"
ANVIL_ROOT="$M" "$AOS" apply >/dev/null
expect "no NAME at all: Anvil Linux" "$(osval "$M/etc/os-release" NAME) | $(osval "$M/etc/os-release" PRETTY_NAME)" "Anvil Linux | Anvil Linux"

echo "== the anvil screen"
S="$T/scr"; mkdir -p "$S/etc/anvil"
debian12 >"$S/etc/os-release"; ANVIL_ROOT="$S" "$AOS" apply >/dev/null
printf 'ANVIL_SUPPORT=%q\nANVIL_SERVERFORGE_VERSION=1.4.0\n' "help@example.com, +39 000" >"$S/etc/anvil/anvil.conf"
ANVIL_ROOT="$S" "$HERE/anvil/anvil" --plain >"$T/plain.txt"
grep -q '^OS: *Anvil Debian GNU/Linux 12 (bookworm)$' "$T/plain.txt" && ok "report: OS" || { bad "report OS"; cat "$T/plain.txt"; }
grep -q '^Based on: *Debian GNU/Linux 12 (bookworm)$' "$T/plain.txt" && ok "report: base" || bad "report base"
grep -q '^Support: *help@example.com, +39 000$' "$T/plain.txt" && ok "report: support contact" || bad "report support"
grep -q '^Forged by: *serverforge 1.4.0' "$T/plain.txt" && ok "report: serverforge version" || bad "report version"
grep -q '^Security: *firewall off' "$T/plain.txt" && ok "report: firewall off without ufw" || bad "firewall state (off)"
mkdir -p "$S/etc/ufw"; printf 'ENABLED=yes\n' >"$S/etc/ufw/ufw.conf"   # ufw.service is inactive until a reboot
grep -q '^Security: *firewall on' <<<"$(ANVIL_ROOT="$S" "$HERE/anvil/anvil" --plain)" && ok "report: an enabled ufw counts as on" || bad "firewall state (ufw enabled)"
! grep -q $'\033' "$T/plain.txt" && ok "report has no colour codes" || bad "colour codes in the report"
mkdir -p "$S/var/lib/serverforge/health"
grep -q '^Health: *all good$' <<<"$(ANVIL_ROOT="$S" "$HERE/anvil/anvil" --plain)" && ok "report: health all good" || bad "health line (all good)"
printf 'disk:/srv\ndisk /srv is 95%% full\n' >"$S/var/lib/serverforge/health/disk__srv"; printf '2026-12-24\n' >"$S/var/lib/serverforge/health/digest-day"
grep -q '^Health: *1 problem(s): sudo sf-health --status$' <<<"$(ANVIL_ROOT="$S" "$HERE/anvil/anvil" --plain)" && ok "report: open health problems counted (digest marker ignored)" || bad "health line (problem)"
mkdir -p "$S/etc/serverforge/gpu"
printf '%s' '{"vendor":"intel","model":"Intel Corporation Arrow Lake-S [Intel Graphics]","method":"qsv","encode":["h264","hevc","hevc10","av1"],"reboot_pending":false}' >"$S/etc/serverforge/gpu/gpu.json"
if command -v jq >/dev/null; then
  grep -q '^GPU: *Intel Arrow Lake-S \[Intel Graphics\], QSV: H.264 HEVC AV1$' <<<"$(ANVIL_ROOT="$S" "$HERE/anvil/anvil" --plain)" && ok "report: the GPU and what it encodes" || bad "GPU line"
mkdir -p "$S/run/serverforge-gpu"; printf '{"time":%s,"busy":61.4,"engines":{"render":3,"video":61.4}}' "$(date +%s)" >"$S/run/serverforge-gpu/load.json"
grep -q '^GPU: *Intel Arrow Lake-S \[Intel Graphics\], QSV: H.264 HEVC AV1, 61% busy (video 61%)$' <<<"$(ANVIL_ROOT="$S" "$HERE/anvil/anvil" --plain)" && ok "report: how busy the GPU is now" || bad "GPU load: $(ANVIL_ROOT="$S" "$HERE/anvil/anvil" --plain | grep GPU)"
printf '{"time":1000,"busy":61.4}' >"$S/run/serverforge-gpu/load.json"
grep -q '^GPU: .*AV1$' <<<"$(ANVIL_ROOT="$S" "$HERE/anvil/anvil" --plain)" && ok "report: an old sample left out" || bad "old GPU load shown"
rm -rf "$S/run/serverforge-gpu"
fi
LANG=C.UTF-8 ANVIL_ROOT="$S" "$HERE/anvil/anvil" --no-color >"$T/blocks.txt"
grep -qF "|_______,-/'''\-,_______|" "$T/blocks.txt" && grep -q 'Anvil Debian' "$T/blocks.txt" && ok "screen: anvil logo + name" || bad "screen"
# every info column starts at the same column (the logo is padded by width, not bytes)
cols="$(python3 -c 'import re,sys; print(len({m.start() for l in open(sys.argv[1], encoding="utf-8") for m in [re.search(r"\b(OS|Kernel|Memory|Support) ", l)] if m}))' "$T/blocks.txt")"
expect "info aligned next to the logo" "$cols" 1
LANG=C ANVIL_ROOT="$S" "$HERE/anvil/anvil" --no-color >"$T/ascii.txt"
grep -qF "|_______,-/'''\-,_______|" "$T/ascii.txt" && ! LC_ALL=C grep -q '[^ -~]' "$T/ascii.txt" && ok "pure ASCII without a UTF-8 locale" || bad "ascii fallback"
env -i PATH="$PATH" ANVIL_ROOT="$S" "$HERE/anvil/anvil" --motd </dev/null >"$T/motd.txt" 2>&1 && ok "--motd runs with no terminal, locale or USER" || bad "--motd failed"
grep -q $'\033\\[38;5;208m' "$T/motd.txt" && grep -qF "|_______,-/'''\-,_______|" "$T/motd.txt" && ok "--motd: colour + logo" || bad "--motd output"
# the logo is generated from the vector drawing: it must still be what the drawing traces to
if python3 -c 'import cairosvg, numpy, PIL' 2>/dev/null && [[ -f /usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf ]]; then
  want="$(python3 "$HERE/anvil/art/svg2ascii.py" "$HERE/anvil/art/anvil.svg" --cols 40 --thick 1 --bash)"
  have="$(sed -n '/^LOGO=(/,/^)/p' "$HERE/anvil/anvil" | grep -v "^LOGO=(\|^)\|^    ''$")"
  expect "logo = the trace of anvil/art/anvil.svg" "$have" "$want"
else
  echo "  skip logo vs. drawing check (needs python3 cairosvg, numpy, Pillow and DejaVu Sans Mono)"
fi

if command -v zsh >/dev/null; then
  echo "== zsh theme"
  out="$(zsh -f -c "source '$HERE/anvil/anvil.zsh-theme'; print -P \"\$PROMPT\"; false; print -P \"\$RPROMPT\"" 2>&1)"
  grep -q "$(id -un)" <<<"$out" && grep -q '╭─' <<<"$out" && grep -q '❯' <<<"$out" && ok "prompt renders: user, frame, arrow" || { bad "prompt"; echo "$out"; }
  grep -q '✘ 1' <<<"$out" && ok "failed command shows its exit code" || bad "exit code not shown"
fi

echo "== module, in a scratch root"
R="$T/root"; mkdir -p "$R/etc/update-motd.d" "$R/usr/lib" "$T/bin" "$R/etc/systemd/system"
debian12 >"$R/usr/lib/os-release"; ln -s ../usr/lib/os-release "$R/etc/os-release"
printf '/bin/sh\n/bin/bash\n' >"$R/etc/shells"
ME="$(id -un)"; MYHOME="$(getent passwd "$ME" | cut -d: -f6)"; MYSHELL="$(getent passwd "$ME" | cut -d: -f7)"
for c in systemctl usermod; do printf '#!/bin/sh\necho "%s $*" >>"%s/calls.log"\n' "$c" "$T" >"$T/bin/$c"; chmod +x "$T/bin/$c"; done
printf '#!/bin/sh\nexit 0\n' >"$T/bin/dpkg"; chmod +x "$T/bin/dpkg"   # every package "installed"
# a tiny stand-in for oh-my-zsh: loads the theme the way the real one does
O="$T/omz-src"; mkdir -p "$O"
printf 'git_prompt_info() { :; }\nsetopt prompt_subst\nsource "$ZSH_CUSTOM/themes/$ZSH_THEME.zsh-theme"\nOMZ_LOADED=1\n' >"$O/oh-my-zsh.sh"
git -C "$O" init -q && git -C "$O" add -A && git -C "$O" -c user.name=t -c user.email=t@t commit -qm omz

run_anvil() (
  set -Eeuo pipefail
  export PATH="$T/bin:$PATH" DRY_RUN=0 ASSUME_YES=1 FORGE_DIR="$HERE" ANVIL_ROOT="$R" BACKUP_DIR="$T/backups"
  export ANVIL_OMZ_REPO="$O" ANVIL_ZSH_USERS="$ME" ANVIL_SUPPORT="ops@example.com" SERVERFORGE_VERSION=9.9.9 CURRENT_MODULE=anvil
  for kv in "$@"; do export "${kv?}"; done
  # shellcheck disable=SC1091
  . "$HERE/lib/common.sh"; detect_os; PKG=apt
  # shellcheck disable=SC1091
  . "$HERE/modules/anvil.sh"
  module_anvil
  # shellcheck disable=SC1091
  . "$HERE/lib/steps.sh"; STEPS_DIR="$T/steps"; steps_anvil
)

set +e; run_anvil >"$T/run1.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "module run failed"; tail -20 "$T/run1.log"; }
expect "OS renamed" "$(osval "$R/etc/os-release" PRETTY_NAME)" "Anvil Debian GNU/Linux 12 (bookworm)"
[[ -x "$R/usr/local/bin/anvil" && -x "$R/usr/local/sbin/anvil-os" ]] && ok "anvil and anvil-os installed" || bad "tools missing"
grep -q "ANVIL_SUPPORT=ops@example.com" "$R/etc/anvil/anvil.conf" && grep -q "ANVIL_SERVERFORGE_VERSION=9.9.9" "$R/etc/anvil/anvil.conf" && ok "screen settings written" || bad "anvil.conf"
cmp -s "$R/etc/anvil/logo.txt" <("$HERE/anvil/anvil" --logo) && grep -q '"source": "/etc/anvil/logo.txt"' "$R/etc/xdg/fastfetch/config.jsonc" && ok "fastfetch: the anvil logo, system-wide" || bad "fastfetch config"
python3 -c 'import json,re,sys; json.loads(re.sub(r"^\s*//.*$", "", open(sys.argv[1]).read(), flags=re.M))' "$R/etc/xdg/fastfetch/config.jsonc" && ok "fastfetch config is valid JSON(C)" || bad "fastfetch json"
[[ -x "$R/etc/update-motd.d/05-anvil" ]] && ok "login screen added to the login message" || bad "no update-motd entry"
grep -q 'anvil-os apply --quiet' "$R/etc/apt/apt.conf.d/99anvil-os" && ok "apt hook keeps the name after upgrades" || bad "apt hook"
grep -q 'PathChanged=/usr/lib/os-release' "$R/etc/systemd/system/anvil-os.path" && grep -q "enable --now --quiet anvil-os.path" "$T/calls.log" && ok "path unit installed and enabled" || bad "path unit"
[[ -f "$R/opt/oh-my-zsh/oh-my-zsh.sh" ]] && ok "oh-my-zsh cloned" || bad "oh-my-zsh missing"
[[ -f "$R/usr/local/share/anvil/zsh/themes/anvil.zsh-theme" ]] && grep -q 'ZSH_THEME="anvil"' "$R/usr/local/share/anvil/zshrc" && ok "theme + shared zshrc" || bad "theme/zshrc"
grep -q 'plugins=(git sudo docker docker-compose systemd colored-man-pages)' "$R/usr/local/share/anvil/zshrc" && ok "plugins" || bad "plugins"
grep -qx "source /usr/local/share/anvil/zshrc" "$R$MYHOME/.zshrc" && ok "zshrc created for $ME" || bad "zshrc missing"
if [[ "$MYSHELL" != */zsh ]]; then
  grep -q "usermod -s .*zsh $ME" "$T/calls.log" && ok "login shell switched to zsh" || bad "usermod not called"
  grep -q "zsh" "$R/etc/shells" && ok "zsh listed in /etc/shells" || bad "/etc/shells"
fi
if command -v zsh >/dev/null; then
  # the real generated zshrc, pointed at the scratch root, in an interactive zsh
  sed "s|/usr/local/share/anvil|$R/usr/local/share/anvil|g; s|\"/opt/oh-my-zsh\"|\"$R/opt/oh-my-zsh\"|" "$R/usr/local/share/anvil/zshrc" >"$T/zshrc.test"
  mkdir -p "$T/zhome"; printf 'source %s\n' "$T/zshrc.test" >"$T/zhome/.zshrc"
  zout="$(HOME="$T/zhome" ZDOTDIR="$T/zhome" zsh -i -c 'print "loaded=$OMZ_LOADED theme=$ZSH_THEME"; print -P "$PROMPT"' 2>&1)"
  grep -q "loaded=1 theme=anvil" <<<"$zout" && grep -q '╭─' <<<"$zout" && ok "generated zshrc loads oh-my-zsh + theme in zsh -i" || { bad "zshrc in zsh"; echo "$zout"; }
  ! grep -qiE "error|not found|no such" <<<"$zout" && ok "no errors from zsh" || bad "zsh printed errors"
fi

echo "== second run: idempotent; an existing ~/.zshrc is never touched"
printf '# my own\nalias x=y\n' >"$R$MYHOME/.zshrc"
: >"$T/calls.log"
printf '{ "logo": "debian" }\n' >"$T/ff-mine"; cp "$T/ff-mine" "$R/etc/xdg/fastfetch/config.jsonc"
set +e; run_anvil >"$T/run2.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "second run failed"; tail -20 "$T/run2.log"; }
cmp -s "$T/ff-mine" "$R/etc/xdg/fastfetch/config.jsonc" && ok "someone else's fastfetch config is left alone" || bad "fastfetch config overwritten"
expect "own ~/.zshrc kept" "$(cat "$R$MYHOME/.zshrc")" $'# my own\nalias x=y'
grep -q "already has a ~/.zshrc" "$T/run2.log" && grep -q "source /usr/local/share/anvil/zshrc" "$T/steps/anvil.txt" && ok "told how to add the prompt (warning + manual step)" || bad "no hint for an existing ~/.zshrc"
! grep -q "wrote" "$T/run2.log" && ok "nothing rewritten" || { bad "files rewritten: $(grep wrote "$T/run2.log" | tr '\n' ' ')"; }
! grep -q "daemon-reload" "$T/calls.log" && ok "no daemon-reload when units are unchanged" || bad "needless daemon-reload"

echo "== turning things off"
: >"$T/calls.log"
set +e; run_anvil ANVIL_OS_NAME=no ANVIL_MOTD=no >"$T/run3.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "off run failed"; tail -20 "$T/run3.log"; }
expect "original name back (link restored)" "$(readlink "$R/etc/os-release") | $(osval "$R/etc/os-release" PRETTY_NAME)" "../usr/lib/os-release | Debian GNU/Linux 12 (bookworm)"
[[ ! -e "$R/etc/apt/apt.conf.d/99anvil-os" && ! -e "$R/etc/systemd/system/anvil-os.path" && ! -e "$R/etc/update-motd.d/05-anvil" ]] && ok "hook, units and login screen removed" || bad "leftovers"
grep -q "disable --now --quiet anvil-os.path anvil-os.service" "$T/calls.log" && ok "units disabled" || bad "units not disabled"

echo "== login screen where there is no update-motd.d"
rm -rf "$R/etc/update-motd.d"
set +e; run_anvil >"$T/run4.log" 2>&1; rc=$?; set -e; [[ $rc -eq 0 ]] || { bad "run 4 failed"; tail -20 "$T/run4.log"; }
grep -q 'anvil --motd' "$R/etc/profile.d/anvil-motd.sh" && ok "shown from /etc/profile.d instead" || bad "no profile.d fallback"

echo "== dry run changes nothing"
DR="$T/dry"; mkdir -p "$DR/etc" "$DR/usr/lib"; debian12 >"$DR/usr/lib/os-release"; ln -s ../usr/lib/os-release "$DR/etc/os-release"
( export PATH="$T/bin:$PATH" DRY_RUN=1 FORGE_DIR="$HERE" ANVIL_ROOT="$DR" ANVIL_ZSH_USERS="nosuchuser-sf"
  . "$HERE/lib/common.sh"; detect_os; PKG=apt; . "$HERE/modules/anvil.sh"; module_anvil ) >"$T/dry.log" 2>&1 || { bad "dry run failed"; tail "$T/dry.log"; }
grep -q "would name this system: Anvil Debian GNU/Linux 12 (bookworm)" "$T/dry.log" && ok "dry run says what the name would be" || bad "dry run message"
expect "dry run wrote nothing" "$(find "$DR" -newer "$DR/usr/lib/os-release" -type f | wc -l) $(readlink "$DR/etc/os-release")" "0 ../usr/lib/os-release"

[[ $fail -eq 0 ]] && echo "ANVIL TESTS PASSED" || { echo "ANVIL TESTS FAILED"; exit 1; }
