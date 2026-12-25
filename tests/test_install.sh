#!/usr/bin/env bash
# install.sh and tools/release.sh: a release signed with a throwaway key, installed from a folder; a
# changed tarball, a changed SHA256SUMS or another key's signature installs nothing. Temp dirs only.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid GIT_CONFIG_NOSYSTEM=1 HOME="$T"
fails=0
ok()  { printf '  ok   %s\n' "$1"; }
bad() { printf '  FAIL %s\n' "$1"; fails=$((fails + 1)); }

echo "== a signed release"
command -v ssh-keygen >/dev/null || { echo "  (ssh-keygen missing: skipped)"; exit 0; }
ssh-keygen -q -t ed25519 -N "" -C test -f "$T/key"; ssh-keygen -q -t ed25519 -N "" -C other -f "$T/other"
# a copy of the repository whose release key is the throwaway one (as release.sh insists)
git -C "$HERE" archive --format=tar HEAD | (mkdir -p "$T/repo" && tar -xf - -C "$T/repo")
cp "$HERE/install.sh" "$T/repo/install.sh"; mkdir -p "$T/repo/tools" "$T/repo/keys"; cp "$HERE/tools/release.sh" "$T/repo/tools/"
pub="$(cut -d' ' -f1,2 "$T/key.pub")"
echo "release@serverforge namespaces=\"serverforge-release\" $pub" >"$T/repo/keys/release.allowed_signers"
sed -i "s|^SIGNERS=.*|SIGNERS='release@serverforge namespaces=\"serverforge-release\" $pub'|" "$T/repo/install.sh"
(cd "$T/repo" && git init -q && git add -A && git -c user.name=t -c user.email=t@t commit -qm r && git tag -a v9.9.9 -m v9.9.9)
sed -i 's/^SERVERFORGE_VERSION=.*/SERVERFORGE_VERSION="9.9.9"/' "$T/repo/setup.sh"; (cd "$T/repo" && git -c user.name=t -c user.email=t@t commit -qam v && git tag -f -a v9.9.9 -m v9.9.9 >/dev/null)
set +e; SF_RELEASE_KEY="$T/other" "$T/repo/tools/release.sh" 9.9.9 "$T/rel/v9.9.9" >"$T/r0" 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && grep -q "not the release key" "$T/r0" && ok "release.sh: refuses a key install.sh does not trust" || bad "release with another key: $(cat "$T/r0")"
SF_RELEASE_KEY="$T/key" "$T/repo/tools/release.sh" 9.9.9 "$T/rel/v9.9.9" >/dev/null
[[ -s "$T/rel/v9.9.9/serverforge-9.9.9.tar.gz" && -s "$T/rel/v9.9.9/SHA256SUMS" && -s "$T/rel/v9.9.9/SHA256SUMS.sig" ]] && ok "release.sh: the tarball, SHA256SUMS and its signature" || bad "release files: $(ls "$T/rel/v9.9.9")"
cp -R "$T/rel/v9.9.9" "$T/rel/latest"

echo "== install.sh"
inst() { SF_INSTALL_BASE="$T/rel" SF_INSTALL_DIR="$T/opt/serverforge" bash "$T/repo/install.sh" "$@"; }
inst >"$T/i1" 2>&1 && [[ -x "$T/opt/serverforge/setup.sh" ]] && grep -q 'SERVERFORGE_VERSION="9.9.9"' "$T/opt/serverforge/setup.sh" && grep -q "signature and checksum good" "$T/i1" \
  && ok "installs the latest signed release" || bad "install: $(cat "$T/i1")"
echo 'MODULES="base"' >"$T/opt/serverforge/config.env"
inst 9.9.9 >/dev/null 2>&1 && [[ -f "$T/opt/serverforge/config.env" && -d "$T/opt/serverforge.previous" ]] && ok "an update keeps your config and the version it replaced" || bad "update"
try_bad() {   # what, then a change to the release
  rm -rf "$T/bad"; cp -R "$T/rel" "$T/bad"; (cd "$T/bad/latest" && eval "$2")
  rm -rf "$T/opt2"; set +e; SF_INSTALL_BASE="$T/bad" SF_INSTALL_DIR="$T/opt2/serverforge" bash "$T/repo/install.sh" >"$T/ib" 2>&1; rc=$?; set -e
  [[ $rc -ne 0 && ! -e "$T/opt2/serverforge" ]] && ok "refused, nothing installed: $1" || bad "$1 installed: $(cat "$T/ib")"
}
try_bad "a changed tarball" 'printf x >>serverforge-9.9.9.tar.gz'
try_bad "a changed SHA256SUMS (another tarball's sum)" 'printf x >>serverforge-9.9.9.tar.gz; sha256sum serverforge-9.9.9.tar.gz >SHA256SUMS'
try_bad "signed with another key" "rm -f SHA256SUMS.sig; ssh-keygen -q -Y sign -f '$T/other' -n serverforge-release SHA256SUMS"
try_bad "the right key, another namespace" "rm -f SHA256SUMS.sig; ssh-keygen -q -Y sign -f '$T/key' -n file SHA256SUMS"
set +e; SF_INSTALL_BASE="$T/rel" SF_INSTALL_DIR="$T/opt3" bash "$T/repo/install.sh" '1.0; rm -rf /' >/dev/null 2>&1; rc=$?; set -e
[[ $rc -ne 0 ]] && ok "only a version number" || bad "bad version accepted"
grep -qF "$(cut -d' ' -f1,2 "$HERE/keys/release.allowed_signers" | sed 's/^release@serverforge namespaces="serverforge-release" //')" "$HERE/install.sh" 2>/dev/null \
  && grep -qF "$(awk '{print $3" "$4}' "$HERE/keys/release.allowed_signers")" "$HERE/install.sh" && ok "the repository's install.sh trusts keys/release.allowed_signers" || bad "install.sh and keys/ disagree"

echo
[[ $fails -eq 0 ]] && echo "INSTALL TESTS PASSED" || { echo "INSTALL TESTS FAILED ($fails)"; exit 1; }
