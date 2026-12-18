#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Self-test of watch-immich-releases.sh. No network, no real build, nothing outside a
# temporary directory: the GitHub answer is simulated (IMMICH_RELEASE_URL=file://...), and
# build-immich-deb.sh / publish-immich-deb.sh are replaced by stand-ins that record how they
# were called. Needs bash, curl, python3, dpkg and flock.
#
#   tests/watch-test.sh        exit 0 if every check passed
set -uo pipefail

KIT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/kit" "$T/ws/state"
cp "$KIT/watch-immich-releases.sh" "$T/kit/"
cp "$KIT/config.env.example" "$T/kit/config.env"
WS=$T/ws; CALLS=$T/calls; PUBLISHED=$T/published

# Stand-in build: records its arguments and environment, then behaves as STUB_MODE says.
cat > "$T/kit/build-immich-deb.sh" <<'EOF'
#!/bin/bash
{ echo "args: $*"; echo "env-workspace: ${IMMICH_DEB_WORKSPACE:-}"; } >> "$CALLS"
ws=${IMMICH_DEB_WORKSPACE:-}
for ((i = 1; i <= $#; i++)); do [ "${!i}" = --workspace ] && { j=$((i + 1)); ws=${!j}; }; done
case $STUB_MODE in
  built) a=$(dpkg --print-architecture); mkdir -p "$ws/state/$a"; echo "LAST_UPSTREAM=$1" > "$ws/state/$a/last.env"
         echo "=== [00:00:01 +1s] Done: $ws/out/immich_$1-1_amd64.deb" ;;
  fail)  echo "ERROR: simulated build failure"; exit 1 ;;
  drift) echo "STOPPED FOR REVIEW: upstream build recipes changed since they were last reviewed (diff above, also in"
         exit 3 ;;
  review) echo "STOPPED FOR REVIEW: release $1 is not yet reviewed. Read its release notes:"
         exit 3 ;;
  busy)  echo "another build is running in $ws" >&2; exit 1 ;;   # its lock was taken after the watcher looked
esac
EOF
printf '#!/bin/sh\necho "$*" >> "%s"\n' "$PUBLISHED" > "$T/kit/publish-immich-deb.sh"
chmod +x "$T/kit/"*.sh
export CALLS

release() {  # release <tag> <hours-ago>: what GitHub's /releases/latest answers
  printf '{"tag_name": "%s", "published_at": "%s", "prerelease": false}\n' \
    "$1" "$(date -u -d "-$2 hours" +%Y-%m-%dT%H:%M:%SZ)" > "$T/release.json"
}
ARCH=$(dpkg --print-architecture)
built() { mkdir -p "$WS/state/$ARCH"; echo "LAST_UPSTREAM=$1" > "$WS/state/$ARCH/last.env"; rm -f "$WS/state/watch.env"; }

PASS=0; FAIL=0; OUT=""; RC=0
watch() {  # watch <stub-mode> [watcher args...]: run it, keep output and exit status
  local mode=$1; shift
  : > "$CALLS"
  OUT=$(STUB_MODE=$mode IMMICH_RELEASE_URL=file://$T/release.json IMMICH_DEB_WORKSPACE=$WS \
        "$T/kit/watch-immich-releases.sh" "$@" 2>&1); RC=$?
}
check() {  # check <description> <condition...>
  local d=$1; shift
  if "$@"; then PASS=$((PASS + 1)); echo "ok   $d"
  else FAIL=$((FAIL + 1)); echo "FAIL $d"; printf '%s\n' "$OUT" | sed 's/^/     | /'; fi
}
has() { printf '%s' "$OUT" | grep -qF -- "$1"; }
rc() { [ "$RC" = "$1" ]; }
no_build() { [ ! -s "$CALLS" ]; }
build_args() { grep -qxF -- "args: $1" "$CALLS"; }
state() { [ "$( { tr '\n' ' ' < "$WS/state/watch.env"; } 2>/dev/null)" = "$1" ]; }
log_kept() { local f; for f in "$WS/logs/watch-$1-"*.log; do [ -f "$f" ] && return 0; done; return 1; }

echo "--- no new release"
release v3.4.2 100; built 3.4.2
watch built
check "same version: nothing to do, exit 0" rc 0
check "same version: no build" no_build
release v3.4.1 100; watch built
check "older latest release: no build" no_build
release v3.10.0 100; built 3.9.9; watch built --check
check "3.10.0 counts as newer than 3.9.9 (version order, not text)" rc 4

echo "--- --check and --min-age"
release v3.5.0 2; built 3.4.2
watch built --check
check "--check with a newer release: exit 4" rc 4
check "--check: reports the release" has "new Immich release: 3.5.0"
check "--check: no build" no_build
watch built --min-age 48
check "--min-age 48, release 2 h old: exit 0, waits" rc 0
check "--min-age: says it waits" has "building once it is 48 h old"
check "--min-age: no build" no_build
check "--min-age: not counted as a try" state ""

echo "--- failed build"
watch fail --notify "cat > $T/notify.txt"
check "failure: exit 1" rc 1
check "failure: build ran with the default --prune 2" build_args "3.5.0 --prune 2"
check "failure: recorded as tried" state "TRIED=3.5.0 TRIED_RESULT=failed "
check "failure: notify command got the report" grep -q "build FAILED" "$T/notify.txt"
check "failure: report includes the build's last lines" grep -q "simulated build failure" "$T/notify.txt"
check "failure: build log kept" log_kept 3.5.0
watch fail
check "same release next day: not retried" no_build
check "same release next day: says why" has "not trying again (--retry to force)"

echo "--- upstream drift"
watch drift --retry
check "--retry: build ran again" build_args "3.5.0 --prune 2"
check "drift: exit 3" rc 3
check "drift: tells how to accept the review" has "build-immich-deb.sh 3.5.0 --accept-upstream"
check "drift: shows the build's reason" has "upstream build recipes changed"
check "drift: recorded" state "TRIED=3.5.0 TRIED_RESULT=needs-review "

echo "--- release not yet reviewed"
watch review --retry
check "unreviewed release: exit 3" rc 3
check "unreviewed release: shows the build's reason" has "release 3.5.0 is not yet reviewed"
check "unreviewed release: tells how to accept it" has "build-immich-deb.sh 3.5.0 --accept-upstream"
check "unreviewed release: recorded" state "TRIED=3.5.0 TRIED_RESULT=needs-review "

echo "--- successful build"
watch built --retry
check "success: exit 0" rc 0
check "success: names the package" has "built: $WS/out/immich_3.5.0-1_amd64.deb"
check "success: says it is not published" has "Not published."
check "success: recorded" state "TRIED=3.5.0 TRIED_RESULT=built "
watch built
check "after the build: nothing to do" has "nothing to do"
check "after the build: no build" no_build

echo "--- build options and workspace"
release v3.5.1 5
watch built -- --prune 3
check "-- --prune 3 replaces the default" build_args "3.5.1 --prune 3"
built 3.5.0; watch built --
check "a bare -- passes no options" build_args "3.5.1"
built 3.5.0; watch built -- --workspace "$T/other"   # 3.5.1 would be built if accepted
check "-- --workspace refused: exit 2" rc 2
check "-- --workspace refused: no build" no_build
built 3.5.0; watch built -- --revision 3
check "-- --revision refused: exit 2" rc 2
check "-- --revision refused: no build" no_build
# ws2 is in the older state layout (state/last.env, LAST_VERSION): still read.
mkdir -p "$T/ws2/state"; echo "LAST_VERSION=3.5.1" > "$T/ws2/state/last.env"
watch built --workspace "$T/ws2"
check "older state layout: its last build is read (nothing to do)" has "nothing to do"
echo "LAST_VERSION=3.4.2" > "$T/ws2/state/last.env"
before=$(cat "$WS/state/watch.env" "$WS/state/$ARCH/last.env" 2>/dev/null)
watch built --workspace "$T/ws2"
check "--workspace: passed to the build" build_args "3.5.1 --workspace $T/ws2 --prune 2"
check "--workspace: state kept in that workspace" grep -q "TRIED=3.5.1" "$T/ws2/state/watch.env"
check "--workspace: the default workspace untouched" test "$(cat "$WS/state/watch.env" "$WS/state/$ARCH/last.env" 2>/dev/null)" = "$before"

echo "--- locks"
built 3.5.0
flock "$WS/.lock" sleep 3 & sleep 0.5
watch built
check "another build running: exit 0" rc 0
check "another build running: no build" no_build
check "another build running: not counted as a try" state ""
wait
flock "$WS/state/.watch.lock" sleep 3 & sleep 0.5
watch built
check "a second watcher: exits" has "another watch-immich-releases.sh is running"
check "a second watcher: no build" no_build
wait
watch busy
check "build lock taken after the watcher looked: exit 0" rc 0
check "build lock taken after the watcher looked: says it tries again" has "trying again next time"
check "build lock taken after the watcher looked: not counted as a try" state ""
watch built
check "next run after that: builds the release" build_args "3.5.1 --prune 2"

echo "--- release lookup failures"
printf '{"tag_name": "nightly-20261128", "published_at": "2026-11-28T00:00:00Z"}\n' > "$T/release.json"
watch built
check "unexpected tag: exit 1" rc 1
check "unexpected tag: no build" no_build
echo 'not json' > "$T/release.json"; watch built
check "malformed answer: exit 1" rc 1
rm -f "$T/release.json"; watch built
check "GitHub unreachable: exit 1" rc 1
check "GitHub unreachable: says so" has "could not ask GitHub"

echo "--- fresh workspace"
release v3.5.1 5; rm -rf "$WS/state/$ARCH" "$WS/state/watch.env"
watch built
check "no build yet: builds the latest release" build_args "3.5.1 --prune 2"

echo "--- never publishes"
check "publish-immich-deb.sh was never called" test ! -e "$PUBLISHED"

echo; echo "$PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
