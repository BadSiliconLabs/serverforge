#!/usr/bin/env bash
# tools/release.sh VERSION [OUT] - build a signed release: serverforge-VERSION.tar.gz (git archive of the tag
# vVERSION, or of HEAD with --head), SHA256SUMS and SHA256SUMS.sig (ssh-keygen -Y sign, namespace
# serverforge-release). install.sh checks exactly these. Attach the three files to the GitHub release.
#
#   SF_RELEASE_KEY   the signing key (default ~/.config/serverforge/release-signing-key; keep a copy offline)
#   --head           build from HEAD instead of the tag (to try it; never publish that)
set -Eeuo pipefail

die() { printf 'release.sh: %s\n' "$*" >&2; exit 1; }
head=0
args=()
for a in "$@"; do [[ "$a" == --head ]] && head=1 || args+=("$a"); done
version="${args[0]:-}" out="${args[1]:-dist}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "usage: tools/release.sh VERSION [OUT] [--head]   (VERSION like 1.10.0)"
key="${SF_RELEASE_KEY:-$HOME/.config/serverforge/release-signing-key}"
[[ -r "$key" ]] || die "no signing key at $key"
cd "$(dirname "$0")/.."
grep -q "^SERVERFORGE_VERSION=\"$version\"" setup.sh || [[ $head -eq 1 ]] || die "setup.sh says another version: set SERVERFORGE_VERSION=\"$version\" first"
ref="v$version"
if [[ $head -eq 1 ]]; then ref=HEAD; else git rev-parse -q --verify "refs/tags/$ref" >/dev/null || die "no tag $ref (git tag -a $ref)"; fi
# the key that signs must be the one install.sh trusts
pub="$(ssh-keygen -y -f "$key" | cut -d' ' -f1,2)"
grep -qF "$pub" keys/release.allowed_signers && grep -qF "$pub" install.sh || die "$key is not the release key in keys/release.allowed_signers and install.sh"

mkdir -p "$out"
tarball="serverforge-$version.tar.gz"
git archive --format=tar --prefix="serverforge-$version/" "$ref" | gzip -n -9 >"$out/$tarball"
(cd "$out" && sha256sum "$tarball" >SHA256SUMS)
rm -f "$out/SHA256SUMS.sig"
ssh-keygen -q -Y sign -f "$key" -n serverforge-release "$out/SHA256SUMS"
ssh-keygen -Y verify -f keys/release.allowed_signers -I release@serverforge -n serverforge-release -s "$out/SHA256SUMS.sig" <"$out/SHA256SUMS" >/dev/null
printf 'signed release in %s: %s, SHA256SUMS, SHA256SUMS.sig\n' "$out" "$tarball"
