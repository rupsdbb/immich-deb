#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Test of publish-immich-deb.sh on a throw-away repository: a small dummy package is
# published twice with a temporary signing key, then apt reads the repository over HTTP.
# Checks that every index is also published under by-hash/SHA256 and by-hash/SHA512 (Release
# lists both and apt asks for the strongest), that apt fetches the indexes by hash, that an
# interrupted publish leaves clients a complete repository and the next publish finishes it,
# that impossible dependency ranges are refused, and that --init refreshes an extended key.
# Nothing outside a temporary directory changes (MIRROR_PACKAGES is empty, so nothing is
# mirrored; --init only installs keys into temporary keyrings given with --keyring).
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
# A plain http.server, except that it never answers "304 Not Modified": it compares
# modification times in whole seconds, so on a fast machine a publish and the next apt update
# can fall in the same second, and apt would keep the index it already has.
python3 -u -c '
import functools, http.server, sys
class Handler(http.server.SimpleHTTPRequestHandler):
    def send_head(self):
        del self.headers["If-Modified-Since"]
        return super().send_head()
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(Handler, directory=sys.argv[1]))
print(f"Serving HTTP on 127.0.0.1 port {srv.server_address[1]}", flush=True)
srv.serve_forever()' "$T/www" > "$T/http.log" 2>&1 & HTTP=$!
PORT=""
for _ in $(seq 50); do
  PORT=$(sed -n 's/.*port \([0-9]*\).*/\1/p' "$T/http.log" | head -1); [ -n "$PORT" ] && break; sleep 0.1
done
A=$T/apt; mkdir -p "$A/lists/partial" "$A/cache/archives/partial" "$A/etc/sources.list.d" "$A/etc/preferences.d"
printf 'Types: deb\nURIs: http://127.0.0.1:%s/immich\nSuites: trixie\nComponents: main\nArchitectures: amd64\nSigned-By: %s\n' \
  "$PORT" "$T/keyring.gpg" > "$A/etc/sources.list.d/test.sources"
# APT::Sandbox::User=root: run as root (CI containers), apt would download as its _apt user,
# which cannot write into this test's temporary directory, and warn about it.
APT=(apt-get -o Dir::Etc="$A/etc" -o Dir::Etc::sourcelist=/dev/null -o Dir::State="$A" \
  -o Dir::State::status=/dev/null -o Dir::Cache="$A/cache" -o Debug::NoLocking=1 -o APT::Architecture=amd64 \
  -o APT::Sandbox::User=root)
t "apt update over HTTP" "${APT[@]}" update
t "apt fetched the index by-hash/SHA512 (200)" grep -qE "by-hash/SHA512/[0-9a-f]+ HTTP/[0-9.]+\" 200" "$T/http.log"
t "apt sees version 2.0" sh -c "$(printf '%q ' "${APT[@]}") -s install publish-test-dummy | grep -q 'publish-test-dummy (2.0'"

# Version apt sees as the newest publish-test-dummy (empty if apt update fails or warns).
seen() {
  "${APT[@]}" update > "$T/apt-update.log" 2>&1 || { sed 's/^/    apt: /' "$T/apt-update.log" >&2; return 0; }
  ! grep -qE '^(W|E):' "$T/apt-update.log" || { grep -E '^(W|E):' "$T/apt-update.log" | sed 's/^/    apt: /' >&2; return 0; }
  "${APT[@]}" -s install publish-test-dummy 2>/dev/null | sed -n 's/^Inst publish-test-dummy (\([^ ]*\) .*/\1/p'
}

echo "--- interrupted publish"
# Stop a publish after each stage, as a crash or power loss would: apt (over HTTP, as clients
# read it) must still see a complete, signed repository, the old or the new state, and the
# next publish must finish the job. "partial-file" stops after the first .new file is written.
prev=2.0; n=3
for st in partial-file pool by-hash indexes Release Release.gpg; do
  v=$n.0; deb=$(mkdeb "$v")
  rc=0; IMMICH_DEB_PUBLISH_STOP_AFTER=$st publish "$deb" > "$T/stop.log" 2>&1 || rc=$?
  t "stopped after '$st'" bash -c "[ $rc = 99 ] && grep -q \"STOPPED after stage '$st'\" '$T/stop.log'"
  got=$(seen)
  t "  apt reads a complete signed repository (newest: ${got:-none})" bash -c "[ '$got' = '$prev' ] || [ '$got' = '$v' ]"
  t "  publishing again completes it" bash -c "$(printf '%q ' "$T/kit/publish-immich-deb.sh" --repo "$REPO" --keyring "$T/keyring.gpg" --unchecked "$deb") >/dev/null 2>&1 && [ -z \"\$(find '$REPO' -name '*.new')\" ]"
  t "  and apt sees $v" test "$(seen)" = "$v"
  prev=$v; n=$((n + 1))
done

echo "--- one publish at a time"
# The lock is a root-owned file in the repository root; while it is held, a second publish
# is refused without touching the repository.
before=$(sha256sum "$REPO/dists/trixie/InRelease")
exec 9<"$REPO/.publish.lock"; flock -n 9   # this shell holds it, as a running publish would
rc=0; publish "$(mkdeb 2.0)" > "$T/lock.log" 2>&1 || rc=$?
exec 9<&-
t "a second publish while one runs is refused" bash -c "[ $rc != 0 ] && grep -q 'another publish to' '$T/lock.log'"
t "  and the repository is unchanged" test "$(sha256sum "$REPO/dists/trixie/InRelease")" = "$before"
t "the lock is a root-owned regular file, not group/other-writable" \
  bash -c "[ -f '$REPO/.publish.lock' ] && [ ! -L '$REPO/.publish.lock' ] && [ \"\$(stat -c '%U %a' '$REPO/.publish.lock')\" = 'root 644' ]"
L2=$T/linked-repo; mkdir -p "$L2/pool" "$L2/dists"; ln -s /etc/hostname "$L2/.publish.lock"
rc=0; "$T/kit/publish-immich-deb.sh" --repo "$L2" --keyring "$T/keyring.gpg" --unchecked "$(mkdeb 2.0)" > "$T/lock2.log" 2>&1 || rc=$?
t "a link in place of the lock is refused" bash -c "[ $rc != 0 ] && grep -q 'is a symbolic link' '$T/lock2.log'"
rm "$L2/.publish.lock"; ln -s "$T/no-such-file" "$L2/.publish.lock"
rc=0; "$T/kit/publish-immich-deb.sh" --repo "$L2" --keyring "$T/keyring.gpg" --unchecked "$(mkdeb 2.0)" > "$T/lock2.log" 2>&1 || rc=$?
t "a dangling link in place of the lock is refused" bash -c "[ $rc != 0 ] && grep -q 'is a symbolic link' '$T/lock2.log'"
t "  and left as it was (still a link, its target not created)" bash -c "[ -L '$L2/.publish.lock' ] && ! test -e '$T/no-such-file'"
chmod 0777 "$L2"; rm "$L2/.publish.lock"
rc=0; "$T/kit/publish-immich-deb.sh" --repo "$L2" --keyring "$T/keyring.gpg" --unchecked "$(mkdeb 2.0)" > "$T/lock3.log" 2>&1 || rc=$?
t "a repository others can write to is refused" bash -c "[ $rc != 0 ] && grep -q 'only root can write to' '$T/lock3.log'"

echo "--- names that would reach outside the repository"
before=$(sha256sum "$REPO/dists/trixie/InRelease")
for opt in "--dist ../../escape" "--component ../../escape" "--arches amd64 ../../escape"; do
  rc=0; publish "${opt%% *}" "${opt#* }" "$(mkdeb 2.0)" > "$T/name.log" 2>&1 || rc=$?
  t "$opt is refused" bash -c "[ $rc != 0 ] && grep -q 'is not a plain name' '$T/name.log'"
done
t "  nothing was written outside it" bash -c "! test -e '$T/escape' && ! test -e '$REPO/escape' && ! find '$T' -name 'escape*' | grep -q ."
t "  and the repository is unchanged" test "$(sha256sum "$REPO/dists/trixie/InRelease")" = "$before"

echo "--- dependency ranges and alternatives"
# A package whose range on another package of this repository no single version meets is
# refused, and the repository stays as it was.
mkdep() {   # mkdep NAME VERSION [DEPENDS] -> path of a dummy amd64 package
  local d=$T/dep-$1-$2; mkdir -p "$d/DEBIAN"
  printf 'Package: %s\nVersion: %s\nArchitecture: amd64\nMaintainer: Test <test@example.org>\n%bDescription: dummy\n' \
    "$1" "$2" "${3:+Depends: $3\n}" > "$d/DEBIAN/control"
  dpkg-deb -Zxz --root-owner-group -b "$d" "$T/$1_$2_amd64.deb" >/dev/null
  echo "$T/$1_$2_amd64.deb"
}
before=$(sha256sum "$REPO/dists/trixie/InRelease")
rc=0; publish "$(mkdep publish-test-lib 3.0)" "$(mkdep publish-test-app 1.0 'publish-test-lib (>= 1), publish-test-lib (<< 2)')" > "$T/dep.log" 2>&1 || rc=$?
t "a range no version meets is refused" bash -c "[ $rc != 0 ] && grep -q 'satisfies all of it' '$T/dep.log'"
t "  and the repository is unchanged" test "$(sha256sum "$REPO/dists/trixie/InRelease")" = "$before"
t "a range one version meets is published" publish "$(mkdep publish-test-lib 1.5)" "$(mkdep publish-test-app 1.0 'publish-test-lib (>= 1), publish-test-lib (<< 2)')"
# Alternatives: one of them is enough, but none at all is refused.
before=$(sha256sum "$REPO/dists/trixie/InRelease")
rc=0; publish "$(mkdep publish-test-alt 1.0)" "$(mkdep publish-test-app 1.1 'publish-test-lib (>= 5) | publish-test-alt (>= 2)')" > "$T/alt.log" 2>&1 || rc=$?
t "alternatives none of which is met are refused" bash -c "[ $rc != 0 ] && grep -q 'publish-test-lib (>= 5) | publish-test-alt (>= 2)' '$T/alt.log'"
t "  and the repository is unchanged" test "$(sha256sum "$REPO/dists/trixie/InRelease")" = "$before"
t "alternatives one of which is met are published" publish "$(mkdep publish-test-alt 2.0)" "$(mkdep publish-test-app 1.1 'publish-test-lib (>= 5) | publish-test-alt (>= 2)')"

kill "$HTTP" 2>/dev/null; HTTP=""

echo "--- signing key expiry"
# A key close to expiring warns; extending it and running --init again refreshes the apt
# keyring copy and the key file clients download (clients judge expiry by their own copy).
XK_HOME=$T/exp-gnupg; install -d -m 0700 "$XK_HOME"
GNUPGHOME=$XK_HOME gpg --batch --pinentry-mode loopback --passphrase '' --quick-generate-key "expiry test" ed25519 sign 30d 2>/dev/null
XK=$(GNUPGHOME=$XK_HOME gpg --batch --with-colons --list-secret-keys | awk -F: '/^fpr/{print $10; exit}')
R2=$T/repo2 K2=$T/keyring2.gpg
exp_of() { gpg --batch --with-colons --show-keys "$1" 2>/dev/null | awk -F: '/^pub/{print $7; exit}'; }
rc=0; GNUPGHOME=$XK_HOME "$T/kit/publish-immich-deb.sh" --init --repo "$R2" --keyring "$K2" --key "$XK" --url "file://$R2" > "$T/exp.log" 2>&1 || rc=$?
t "a key expiring in 30 days publishes, with a warning" bash -c "[ $rc = 0 ] && grep -q 'expires in' '$T/exp.log'"
old=$(exp_of "$K2")
GNUPGHOME=$XK_HOME gpg --batch --quiet --pinentry-mode loopback --passphrase '' --quick-set-expire "$XK" 2y 2>/dev/null
rc=0; GNUPGHOME=$XK_HOME "$T/kit/publish-immich-deb.sh" --init --repo "$R2" --keyring "$K2" --key "$XK" > "$T/exp.log" 2>&1 || rc=$?
new=$(exp_of "$K2")
t "after extending it, --init refreshes the apt keyring" bash -c "[ $rc = 0 ] && grep -q 'refreshed' '$T/exp.log' && [ '${new:-0}' -gt '${old:-0}' ]"
t "  and the key file clients download" bash -c "cmp -s '$K2' \"\$(ls '$R2'/*.gpg | head -1)\""
t "  and no longer warns" bash -c "! grep -q 'expires in' '$T/exp.log'"
GNUPGHOME=$XK_HOME gpgconf --kill all 2>/dev/null

printf '\n%d passed, %d failed\n' "$P" "$F"
for x in "${FAILS[@]}"; do echo "  FAILED: $x"; done
[ "$F" = 0 ]
