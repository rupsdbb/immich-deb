#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Look for a new Immich release and build it. Never publishes.
#
#   watch-immich-releases.sh [options] [-- build-options...]
#
# Asks GitHub for the latest Immich release (drafts and pre-releases are never "latest").
# If it is newer than the last package built in the workspace, runs
#   build-immich-deb.sh <version> [build-options...]
# and reports the outcome. Publishing stays a separate, manual step: a successful build
# leaves the package in out/ for you to test and publish with publish-immich-deb.sh.
# Meant to run from a timer (see systemd/ and the README), but works by hand too.
#
# A release is tried once: after a failed build it is not retried automatically (that would
# repeat a 40-minute failure every day) until you pass --retry, build it yourself, or a newer
# release appears. A run that finds another build in progress (before or as it starts its
# own) is not counted as a try.
#
# Options:
#   --workspace DIR   build workspace (default: as build-immich-deb.sh)
#   --check           only report whether a newer release exists; build nothing
#   --retry           build the latest release even if its last automatic try failed
#   --min-age HOURS   build a release only once it has been out this long, so that a quick
#                     follow-up fix release can replace it (default 0)
#   --notify CMD      after every build it tried (built, failed or stopped for review), run
#                     CMD with the report as its standard input (default: WATCH_NOTIFY in
#                     config.env); for example 'mail -s immich-deb you@example.org'
#   -- ...            options for build-immich-deb.sh, replacing the default "--prune 2"
#                     (which keeps the two newest versions in the workspace, so that
#                     unattended builds do not fill the disk); a bare -- passes none
#
# Exit status: 0 nothing new, or the new release was built; 1 the build or the release
# lookup failed; 3 the build stopped for review: a release not yet reviewed, or changed
# upstream recipes (read the release notes and the diff, then build-immich-deb.sh <version>
# --accept-upstream and commit upstream-reviewed/); 4 a newer release exists (--check only).
set -euo pipefail

KIT=$(cd "$(dirname "$0")" && pwd)
usage() { awk 'NR > 2 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit "${1:-0}"; }
[ -f "$KIT/config.env" ] || { echo "missing $KIT/config.env: copy config.env.example to config.env and edit it" >&2; exit 2; }
# shellcheck source=config.env.example
. "$KIT/config.env"

WS=${IMMICH_DEB_WORKSPACE:-${WORKSPACE:-$HOME/immich-deb-build}}
CHECK=0; RETRY=0; MIN_AGE=0; NOTIFY=${WATCH_NOTIFY:-}; BUILD_ARGS=(--prune 2); WS_ARG=()
while [ $# -gt 0 ]; do
  case $1 in
    --workspace) WS=$2; WS_ARG=(--workspace "$2"); shift 2 ;;
    --check) CHECK=1; shift ;;
    --retry) RETRY=1; shift ;;
    --min-age) MIN_AGE=$2; shift 2 ;;
    --notify) NOTIFY=$2; shift 2 ;;
    --) shift; BUILD_ARGS=("$@"); break ;;
    -h|--help) usage ;;
    *) echo "unknown option $1" >&2; usage 2 ;;
  esac
done
[[ $MIN_AGE =~ ^[0-9]+$ ]] || { echo "--min-age takes a number of hours" >&2; exit 2; }
for a in "${BUILD_ARGS[@]}"; do
  case $a in
    --revision|--clean|--accept-upstream|--check)
      echo "$a is not for unattended builds: run build-immich-deb.sh yourself for that" >&2; exit 2 ;;
    # The watcher's lock and state live in the workspace it builds in: it must be the same one.
    --workspace|--workspace=*)
      echo "give --workspace before --: the watcher passes it to the build itself" >&2; exit 2 ;;
  esac
done

STATE=$WS/state/watch.env
mkdir -p "$WS/state" "$WS/logs"
exec 7>"$WS/state/.watch.lock"
flock -n 7 || { echo "another watch-immich-releases.sh is running for $WS"; exit 0; }

REPORT=""
say() { echo "$*"; REPORT+="$*"$'\n'; }
notify() {
  [ -n "$NOTIFY" ] || return 0
  printf '%s' "$REPORT" | sh -c "$NOTIFY" || echo "warning: the notify command failed" >&2
}

# ---------------------------------------------------------------- latest release
# IMMICH_RELEASE_URL replaces the GitHub API address (tests/watch-test.sh feeds it a
# simulated response through a file:// URL).
RELEASE_URL=${IMMICH_RELEASE_URL:-https://api.github.com/repos/immich-app/immich/releases/latest}
json=$(curl -fsSL --retry 3 --max-time 60 -H "Accept: application/vnd.github+json" "$RELEASE_URL") || {
  say "could not ask GitHub for the latest Immich release"; exit 1; }
read -r TAG PUBLISHED < <(printf '%s' "$json" | python3 -I -c '
import json, sys
d = json.load(sys.stdin)
print(d.get("tag_name", ""), d.get("published_at", ""))')
LATEST=${TAG#v}
[[ $LATEST =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { say "unexpected release tag '$TAG'"; exit 1; }

# The last build of this machine's architecture (state/<arch>/last.env); a workspace still in
# the older layout (state/last.env, LAST_VERSION) is read too, until its next build moves it.
ARCH=$(dpkg --print-architecture)
LAST_UPSTREAM=""
if [ -f "$WS/state/$ARCH/last.env" ]; then
  LAST_UPSTREAM=$(sed -n 's/^LAST_UPSTREAM=//p' "$WS/state/$ARCH/last.env")
elif [ -f "$WS/state/last.env" ]; then
  LAST_UPSTREAM=$(sed -n 's/^LAST_VERSION=//p' "$WS/state/last.env")
fi
TRIED=""; TRIED_RESULT=""
if [ -f "$STATE" ]; then
  TRIED=$(sed -n 's/^TRIED=//p' "$STATE"); TRIED_RESULT=$(sed -n 's/^TRIED_RESULT=//p' "$STATE")
fi

if [ -n "$LAST_UPSTREAM" ] && ! dpkg --compare-versions "$LATEST" gt "$LAST_UPSTREAM"; then
  echo "Immich $LATEST is the latest release; the workspace has built ${LAST_UPSTREAM}: nothing to do"
  exit 0
fi
say "new Immich release: $LATEST (published $PUBLISHED; last built: ${LAST_UPSTREAM:-none})"
say "  https://github.com/immich-app/immich/releases/tag/$TAG"

if [ "$CHECK" = 1 ]; then exit 4; fi

age_h=$(( ( $(date +%s) - $(date -d "$PUBLISHED" +%s) ) / 3600 ))
if [ "$age_h" -lt "$MIN_AGE" ]; then
  echo "it is $age_h h old; building once it is $MIN_AGE h old (--min-age)"
  exit 0
fi
if [ "$TRIED" = "$LATEST" ] && [ "$RETRY" = 0 ]; then
  echo "its automatic build already ran and ended '$TRIED_RESULT'; not trying again (--retry to force)"
  exit 0
fi
# Another build in this workspace (by hand, or a previous run still going): try next time.
# (Only a first look: a build can still start between this check and ours. The build's own
# lock catches that, and it is handled below as busy, not as a failed try.)
if ! flock -n "$WS/.lock" true 2>/dev/null; then
  echo "another build is running in $WS; trying again next time"
  exit 0
fi

# ---------------------------------------------------------------- build
LOG=$WS/logs/watch-$LATEST-$(date +%Y%m%d-%H%M%S).log
say "building: build-immich-deb.sh $(printf '%s ' "$LATEST" "${WS_ARG[@]}" "${BUILD_ARGS[@]}")(log: $LOG)"
rc=0
"$KIT/build-immich-deb.sh" "$LATEST" "${WS_ARG[@]}" "${BUILD_ARGS[@]}" </dev/null >"$LOG" 2>&1 || rc=$?

if [ "$rc" = 0 ]; then
  result=built
  deb=$(grep -oE '^=== .*Done: .*\.deb' "$LOG" | sed 's/.*Done: //' | tail -1)
  say "built: ${deb:-see the log}"
  say "Not published. Test it, then publish it with:"
  say "  $KIT/publish-immich-deb.sh ${deb:-<package>}"
  status=0
elif grep -q "^another build is running in " "$LOG"; then
  # Another build took the workspace after the check above: this release was not tried.
  echo "another build started in $WS in the meantime; trying again next time (log: $LOG)"
  exit 0
elif [ "$rc" = 3 ]; then
  result=needs-review
  say "stopped for review (a new release, or changed upstream build recipes):"
  while IFS= read -r line; do say "  $line"; done < <(sed -n '/^STOPPED FOR REVIEW/,$p' "$LOG" | head -n 20)
  say "After reviewing (the release notes; $WS/logs/upstream-drift.diff if the recipes changed), run:"
  say "  $KIT/build-immich-deb.sh $LATEST --accept-upstream"
  say "and commit upstream-reviewed/."
  status=3
else
  result=failed
  say "build FAILED (exit $rc). Last lines of $LOG:"
  while IFS= read -r line; do say "  $line"; done < <(tail -n 15 "$LOG")
  status=1
fi
printf 'TRIED=%s\nTRIED_RESULT=%s\n' "$LATEST" "$result" > "$STATE.new" && mv -f "$STATE.new" "$STATE"
notify
exit "$status"
