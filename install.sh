#!/usr/bin/env bash
# install.sh - install or update serverforge from a signed release, checked before anything is unpacked.
#
#   curl -fsSL https://raw.githubusercontent.com/BadSiliconLabs/serverforge/main/install.sh | sudo bash
#   curl -fsSL .../install.sh | sudo bash -s -- 1.10.0          a given version (default: the latest)
#
# It downloads serverforge-VERSION.tar.gz, SHA256SUMS and SHA256SUMS.sig from the GitHub release, checks
# the signature with the release key below (ssh-keygen -Y verify) and the tarball against SHA256SUMS,
# and only then unpacks it to /opt/serverforge (the version it replaces stays in /opt/serverforge.previous).
# It changes nothing else: run setup.sh yourself afterwards (a dry run first).
#
# SF_INSTALL_DIR (default /opt/serverforge), SF_INSTALL_BASE (where releases are; tests use a folder),
# SF_INSTALL_SIGNERS (an allowed-signers file instead of the key below; tests).
set -Eeuo pipefail

REPO="BadSiliconLabs/serverforge"
DEST="${SF_INSTALL_DIR:-/opt/serverforge}"
BASE="${SF_INSTALL_BASE:-https://github.com/$REPO/releases}"
# the release key (keys/release.allowed_signers in the repository): only it can sign a release
SIGNERS='release@serverforge namespaces="serverforge-release" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICmvemVR083q0fC1gOFt2UtNmm2KGhIKaPqXL4z7wiQc'

say() { printf '%s\n' "$*" >&2; }
die() { say "install.sh: $*"; exit 1; }

version="${1:-latest}"
[[ "$version" == latest || "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "the version looks like 1.10.0 (got '$version')"
command -v ssh-keygen >/dev/null || die "ssh-keygen is needed to check the signature (Debian/Ubuntu: apt install openssh-client)"
command -v sha256sum >/dev/null && command -v tar >/dev/null || die "sha256sum and tar are needed"
if [[ "$BASE" == http* ]]; then command -v curl >/dev/null || die "curl is needed"; fi
[[ -n "${SF_INSTALL_DIR:-}" || "$(id -u)" == 0 ]] || die "run it as root (sudo), it installs to $DEST"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fetch() {   # fetch NAME : one file of the release into $work
  if [[ "$BASE" == http* ]]; then
    local url
    if [[ "$version" == latest ]]; then url="$BASE/latest/download/$1"; else url="$BASE/download/v$version/$1"; fi
    curl -fsSL --proto '=https' --tlsv1.2 --retry 3 -o "$work/$1" "$url" || die "could not download $1 ($url)"
  else
    cp "$BASE/$([[ "$version" == latest ]] && echo latest || echo "v$version")/$1" "$work/$1" 2>/dev/null || die "could not get $1"
  fi
}

fetch SHA256SUMS
fetch SHA256SUMS.sig
signers="$work/allowed_signers"
if [[ -n "${SF_INSTALL_SIGNERS:-}" ]]; then cp "$SF_INSTALL_SIGNERS" "$signers"; else printf '%s\n' "$SIGNERS" >"$signers"; fi
ssh-keygen -Y verify -f "$signers" -I release@serverforge -n serverforge-release -s "$work/SHA256SUMS.sig" <"$work/SHA256SUMS" >/dev/null 2>&1 \
  || die "the signature of SHA256SUMS is not the release key's: nothing was installed"
tarball="$(awk '$2 ~ /^serverforge-[0-9]+\.[0-9]+\.[0-9]+\.tar\.gz$/ { print $2; exit }' "$work/SHA256SUMS")"
[[ -n "$tarball" ]] || die "SHA256SUMS names no serverforge tarball"
got="${tarball#serverforge-}"; got="${got%.tar.gz}"
[[ "$version" == latest || "$version" == "$got" ]] || die "asked for $version, the signed release is $got"
fetch "$tarball"
(cd "$work" && grep -E "  $tarball\$" SHA256SUMS | sha256sum -c --status) || die "$tarball does not match SHA256SUMS: nothing was installed"
say "serverforge $got: signature and checksum good"

# unpack next to the destination, then swap (a failed unpack leaves the installed version as it was)
mkdir -p "$(dirname "$DEST")"
new="$DEST.new"
rm -rf "$new"; mkdir -p "$new"
tar -xzf "$work/$tarball" -C "$new" --strip-components=1 --no-same-owner
[[ -x "$new/setup.sh" ]] || die "the tarball has no setup.sh"
if [[ -d "$DEST" ]]; then
  for keep in config.env vm.env; do [[ -f "$DEST/$keep" ]] && cp -p "$DEST/$keep" "$new/$keep"; done   # your config stays
  rm -rf "$DEST.previous"; mv "$DEST" "$DEST.previous"
fi
mv "$new" "$DEST"
[[ -n "${SF_INSTALL_DIR:-}" ]] || chown -R root:root "$DEST"
chmod -R go-w "$DEST"
say "installed to $DEST$([[ -d "$DEST.previous" ]] && echo " (the version it replaced: $DEST.previous)")"
say "next: cd $DEST && cp -n config.example.env config.env && chmod 600 config.env, edit it, then: sudo ./setup.sh -c config.env -n"
