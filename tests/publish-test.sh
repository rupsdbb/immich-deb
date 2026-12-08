#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Test of publish-immich-deb.sh on a throw-away repository: a small dummy package is
# published twice with a temporary signing key, then apt reads the repository over HTTP.
# Checks that every index is also published under by-hash/SHA256 and by-hash/SHA512 (Release
# lists both and apt asks for the strongest), and that apt fetches the indexes by hash.
# Nothing outside a temporary directory changes (no --init, so nothing is mirrored and no key
# is installed system-wide).
#
#   tests/publish-test.sh
#
# Needs: sudo without a password (the script installs files with sudo), dpkg-dev, apt-utils,
# gpg, python3.
set -u
KIT=$(cd "$(dirname "$0")/.." && pwd)
P=0 F=0 FAILS=()
pass() { echo "PASS: $*"; P=$((P + 1)); }
fail() { echo "FAIL: $*"; F=$((F + 1)); FAILS+=("$*"); }
t() { local what=$1; shift; if "$@" >/dev/null 2>&1; then pass "$what"; else fail "$what"; fi; }
T=$(mktemp -d)
cleanup() { [ -n "${HTTP:-}" ] && kill "$HTTP" 2>/dev/null; sudo rm -rf "$T"; }
trap cleanup EXIT

# A copy of the kit with a config that mirrors nothing and names the temporary key.
mkdir -p "$T/kit"; cp -a "$KIT/publish-immich-deb.sh" "$KIT/lib" "$T/kit/"
export GNUPGHOME=$T/gnupg; install -d -m 0700 "$GNUPGHOME"
gpg --batch --pinentry-mode loopback --passphrase '' --quick-generate-key "publish test" rsa2048 sign 1y 2>/dev/null
KEY=$(gpg --batch --with-colons --list-secret-keys | awk -F: '/^fpr/{print $10; exit}')
gpg --batch --export "$KEY" > "$T/keyring.gpg"
printf 'DIST=trixie\nREPO_KEY=%s\nMIRROR_PACKAGES=""\n' "$KEY" > "$T/kit/config.env"

REPO=$T/www/immich
mkdir -p "$REPO/pool/main"
for a in amd64 arm64; do mkdir -p "$REPO/dists/trixie/main/binary-$a"; done

mkdeb() {   # mkdeb VERSION -> path of a dummy amd64 package
  local d=$T/pkg-$1; mkdir -p "$d/DEBIAN"
  printf 'Package: publish-test-dummy\nVersion: %s\nArchitecture: amd64\nMaintainer: Test <test@example.org>\nDescription: dummy\n' "$1" > "$d/DEBIAN/control"
  dpkg-deb -Zxz --root-owner-group -b "$d" "$T/publish-test-dummy_$1_amd64.deb" >/dev/null
  echo "$T/publish-test-dummy_$1_amd64.deb"
}
publish() { "$T/kit/publish-immich-deb.sh" --repo "$REPO" --keyring "$T/keyring.gpg" --unchecked "$@"; }

echo "--- publish twice"
t "first publish" publish "$(mkdeb 1.0)"
t "second publish" publish "$(mkdeb 2.0)"

echo "--- by-hash copies"
BIN=$REPO/dists/trixie/main/binary-amd64
for h in SHA256 SHA512; do
  for f in Packages Packages.gz; do
    sum=$("${h,,}sum" "$BIN/$f" | cut -d' ' -f1)
    t "$f under by-hash/$h" cmp "$BIN/$f" "$BIN/by-hash/$h/$sum"
  done
  # Release lists this hash for the index (what apt will ask for).
  t "Release lists $h of Packages" grep -q "$("${h,,}sum" "$BIN/Packages" | cut -d' ' -f1)" "$REPO/dists/trixie/Release"
  # The first publish's copies stay too (clients holding the old InRelease still need them).
  t "older generation kept under by-hash/$h" test "$(find "$BIN/by-hash/$h" -type f | wc -l)" -ge 4
done

echo "--- apt over HTTP"
python3 -u -m http.server --bind 127.0.0.1 0 --directory "$T/www" > "$T/http.log" 2>&1 & HTTP=$!
PORT=""
for _ in $(seq 50); do
  PORT=$(sed -n 's/.*port \([0-9]*\).*/\1/p' "$T/http.log" | head -1); [ -n "$PORT" ] && break; sleep 0.1
done
A=$T/apt; mkdir -p "$A/lists/partial" "$A/cache/archives/partial" "$A/etc/sources.list.d" "$A/etc/preferences.d"
printf 'Types: deb\nURIs: http://127.0.0.1:%s/immich\nSuites: trixie\nComponents: main\nArchitectures: amd64\nSigned-By: %s\n' \
  "$PORT" "$T/keyring.gpg" > "$A/etc/sources.list.d/test.sources"
APT=(apt-get -o Dir::Etc="$A/etc" -o Dir::Etc::sourcelist=/dev/null -o Dir::State="$A" \
  -o Dir::State::status=/dev/null -o Dir::Cache="$A/cache" -o Debug::NoLocking=1 -o APT::Architecture=amd64)
t "apt update over HTTP" "${APT[@]}" update
t "apt fetched the index by-hash/SHA512 (200)" grep -qE "by-hash/SHA512/[0-9a-f]+ HTTP/[0-9.]+\" 200" "$T/http.log"
t "apt sees version 2.0" sh -c "$(printf '%q ' "${APT[@]}") -s install publish-test-dummy | grep -q 'publish-test-dummy (2.0'"

printf '\n%d passed, %d failed\n' "$P" "$F"
for x in "${FAILS[@]}"; do echo "  FAILED: $x"; done
[ "$F" = 0 ]
