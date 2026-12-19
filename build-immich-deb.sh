#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Build a native Debian package of Immich from an upstream release tag.
#
#   build-immich-deb.sh <immich-version> [options]
#
# Everything is derived from the Immich source at tag v<version>:
#   mise.lock         Node.js, pnpm, extism, binaryen, Jellyfin FFmpeg (URLs + SHA-256)
#   server/Dockerfile base-server-prod image (-> immich-app/base-images commit, which pins
#                     the libvips/libheif/libjxl/libraw/ImageMagick/jpegli stack and the
#                     reverse-geocoding data), restic and restic-proxy images (3.4.0+)
#
# The workspace caches every expensive component by its pin, so upgrading to a new Immich
# version only rebuilds what changed (usually just the application). The staging tree is
# assembled fresh on every run; the Debian changelog and revision carry over from the
# previous build in the same workspace.
#
# Options:
#   --workspace DIR   work directory (default: $IMMICH_DEB_WORKSPACE, else WORKSPACE in config.env)
#   --revision N      Debian revision (default: automatic, see below)
#   --message TEXT    extra changelog bullet (repeatable)
#   --no-lintian      skip the Lintian check
#   --clean           delete cached app build, staging tree and output for this version first
#   --check           preflight only: resolve pins, review gate, compare upstream recipes, check layout
#   --accept-upstream after reviewing the release (its notes, and the recipe diff if one is
#                     shown), record it in upstream-reviewed/releases and, for the newest
#                     accepted release, its recipes as the reviewed snapshot
#   --prune N         afterwards keep only the N newest versions: their sources, application
#                     builds, the newest package of each in out/, and the components (tools,
#                     FFmpeg, restic, image stack, geodata, downloads) they use; everything
#                     else is deleted, including the image-library sources in src/image-stack
#
# Debian revision: 1 for a new upstream version; the previous revision again if nothing
# that goes into the package changed; previous+1 if the same upstream version is rebuilt
# with different inputs (packaging, kit or upstream pins).
#
# Review gate: a release not yet listed in upstream-reviewed/releases stops the build for
# review (exit 3), as does a change of the upstream build recipes this kit re-implements; a
# listed release whose tag now names a different commit is refused.
set -euo pipefail

KIT=$(cd "$(dirname "$0")" && pwd)
ORIG_ARGS=("$@")
usage() { awk 'NR > 2 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit "${1:-0}"; }
for arg in "$@"; do case $arg in -h|--help) usage ;; esac; done
[ -f "$KIT/config.env" ] || { echo "missing $KIT/config.env: copy config.env.example to config.env and edit it" >&2; exit 2; }
# shellcheck source=config.env.example
. "$KIT/config.env"
case "${MAINTAINER:-}" in
  ""|*@example.org*) echo "set MAINTAINER in $KIT/config.env (it goes into the package)" >&2; exit 2 ;;
  *[!\ ]\ \<*@*\>) ;;
  *) echo "MAINTAINER in $KIT/config.env must look like \"Name <address>\", not \"$MAINTAINER\"" >&2; exit 2 ;;
esac

VERSION=""; REVISION=""; MESSAGES=(); LINTIAN=1; CLEAN=0; CHECK_ONLY=0; ACCEPT=0; PRUNE=0
WS=${IMMICH_DEB_WORKSPACE:-${WORKSPACE:-$HOME/immich-deb-build}}
while [ $# -gt 0 ]; do
  case $1 in
    --workspace) WS=$2; shift 2 ;;
    --revision) REVISION=$2; shift 2 ;;
    --message) MESSAGES+=("$2"); shift 2 ;;
    --no-lintian) LINTIAN=0; shift ;;
    --clean) CLEAN=1; shift ;;
    --check) CHECK_ONLY=1; shift ;;
    --accept-upstream) ACCEPT=1; shift ;;
    --prune) PRUNE=$2; shift 2 ;;
    -h|--help) usage ;;
    -*) echo "unknown option $1" >&2; usage 2 ;;
    *) [ -z "$VERSION" ] || usage 2; VERSION=${1#v}; shift ;;
  esac
done
[ -n "$VERSION" ] || usage 2
[[ $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+(-rc\.[0-9]+)?$ ]] || { echo "version must look like 3.4.2 (or 4.0.0-rc.1)" >&2; exit 2; }
# Debian form of an upstream version: a release candidate sorts before its release
# (4.0.0-rc.1 -> 4.0.0~rc.1), so the final 4.0.0 upgrades it.
debver() { printf '%s' "${1/-rc./~rc.}"; }
DEB_UPSTREAM=$(debver "$VERSION")
[[ -z $REVISION || $REVISION =~ ^[1-9][0-9]*$ ]] || { echo "--revision must be a positive integer" >&2; exit 2; }
[[ $PRUNE =~ ^[0-9]+$ ]] || { echo "--prune takes a number" >&2; exit 2; }

# Build architecture = the machine's (native builds only; no cross-compiling).
DEB_ARCH=$(dpkg --print-architecture)
case $DEB_ARCH in
  amd64) MISE_PLATFORM=linux-x64;   NODE_PLATFORM=linux-x64;   GNU_TRIPLET=x86_64-linux-gnu;  RUST_TRIPLE=x86_64-unknown-linux-gnu ;;
  arm64) MISE_PLATFORM=linux-arm64; NODE_PLATFORM=linux-arm64; GNU_TRIPLET=aarch64-linux-gnu; RUST_TRIPLE=aarch64-unknown-linux-gnu ;;
  *) echo "unsupported architecture $DEB_ARCH (amd64 and arm64 are supported)" >&2; exit 2 ;;
esac
export OCI_ARCH=$DEB_ARCH
if [ -z "${DIST:-}" ]; then DIST=$(. /etc/os-release && echo "${VERSION_CODENAME:-}"); fi
[ -n "$DIST" ] || { echo "cannot tell the Debian release; set DIST in config.env" >&2; exit 2; }

# Build dependencies (Debian packages).
NEED=(git curl ca-certificates xz-utils unzip file binutils jq python3 build-essential
      dpkg-dev lintian gpg gpgv util-linux nasm
      cmake meson ninja-build pkg-config autoconf automake libtool libltdl-dev
      libbrotli-dev libde265-dev libexif-dev libexpat1-dev libglib2.0-dev libgsf-1-dev
      libjpeg62-turbo-dev liblcms2-dev libopenjp2-7-dev librsvg2-dev libspng-dev
      libdav1d-dev libhwy-dev libwebp-dev libsharpyuv-dev libaom-dev)
missing_packages() {
  local p
  for p in "${NEED[@]}"; do
    dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q "install ok installed" || echo "$p"
  done
}

# Re-run in a clean environment and in a process group of our own, so the build cannot be
# influenced by the caller's environment (npm/pnpm/node/git settings, proxies, NODE_OPTIONS)
# and an interrupt stops every child (compilers, pnpm, tee) instead of leaving orphans.
# Anything that may need the terminal (sudo asking for a password) happens before that,
# because the detached build has no controlling terminal.
if [ -z "${IMMICH_DEB_CLEAN_ENV:-}" ]; then
  mapfile -t missing < <(missing_packages)
  if [ ${#missing[@]} -gt 0 ]; then
    command -v sudo >/dev/null 2>&1 || {
      echo "missing build dependencies: ${missing[*]}" >&2
      echo "sudo is not available; install them as root (apt-get install ...) and re-run" >&2; exit 1; }
    echo "installing build dependencies: ${missing[*]}"
    sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing[@]}" || {
      echo "could not install build dependencies (stale package lists? run: sudo apt-get update)" >&2; exit 1; }
  fi
  unshare -rm true 2>/dev/null || { echo "unprivileged user namespaces are required (unshare -rm)" >&2; exit 1; }
  exec env -i IMMICH_DEB_CLEAN_ENV=1 HOME="$HOME" USER="${USER:-$(id -un)}" LOGNAME="${LOGNAME:-$(id -un)}" \
    PATH=/usr/sbin:/usr/bin:/sbin:/bin LANG=C.UTF-8 TERM="${TERM:-dumb}" \
    ${IMMICH_DEB_WORKSPACE:+IMMICH_DEB_WORKSPACE="$IMMICH_DEB_WORKSPACE"} \
    ${SOURCE_DATE_EPOCH:+SOURCE_DATE_EPOCH="$SOURCE_DATE_EPOCH"} \
    setsid --wait bash "$KIT/$(basename "$0")" "${ORIG_ARGS[@]}"
fi
trap 'trap - INT TERM HUP; echo "interrupted; stopping all build processes" >&2; kill -TERM 0 2>/dev/null; exit 130' INT TERM HUP
# SOURCE_DATE_EPOCH from the environment dates a new changelog entry (and so every timestamp
# in the package); without it the entry gets the current time. Two builds of the same inputs
# with the same SOURCE_DATE_EPOCH and the same build history (the package's changelog holds
# every earlier entry of its workspace), e.g. both in empty workspaces, give identical packages.
ENTRY_EPOCH=${SOURCE_DATE_EPOCH:-}; unset SOURCE_DATE_EPOCH
[[ -z $ENTRY_EPOCH || $ENTRY_EPOCH =~ ^[0-9]+$ ]] || { echo "SOURCE_DATE_EPOCH must be a number of seconds" >&2; exit 2; }

mkdir -p "$WS"; WS=$(cd "$WS" && pwd -P)   # physical path: compared with readlink -f results
mkdir -p "$WS"/{cache/dl,cache/pnpm-store,tools,src,build,stage,out,state/"$DEB_ARCH",logs}
exec 9>"$WS/.lock"; flock -n 9 || { echo "another build is running in $WS" >&2; exit 1; }
# Tools must not read or write the user's own configuration (git, npm, pnpm, node-gyp).
export HOME=$WS/xdg/home XDG_CONFIG_HOME=$WS/xdg/config XDG_CACHE_HOME=$WS/xdg/cache \
       XDG_DATA_HOME=$WS/xdg/data XDG_STATE_HOME=$WS/xdg/state GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME"
# Temporary files on the workspace disk: /tmp is a small RAM-backed tmpfs on Debian 13,
# and Lintian alone unpacks the whole ~1 GB package.
export TMPDIR=$WS/tmp; mkdir -p "$TMPDIR"; find "$TMPDIR" -mindepth 1 -maxdepth 1 -mmin +1440 -exec rm -rf {} +
# Every curl in the build: give up on dead connections and stalled transfers instead of hanging.
printf '%s\n' 'connect-timeout = 20' 'speed-limit = 1024' 'speed-time = 60' 'retry = 3' 'retry-delay = 5' > "$HOME/.curlrc"
LOG=$WS/logs/build-$VERSION-$(date +%Y%m%d-%H%M%S).log
exec > >(tee -a "$LOG") 2>&1
T0=$(date +%s)
step() { printf '\n=== [%s +%ss] %s\n' "$(date +%T)" "$(( $(date +%s) - T0 ))" "$*"; }
die() { echo "ERROR: $*" >&2; exit 1; }
review() { printf 'STOPPED FOR REVIEW: %s\n' "$*" >&2; exit 3; }
py() { python3 -I "$@"; }
retry() {  # retry <attempts> cmd... : for network operations
  local n=$1 i=1; shift
  until "$@"; do
    [ "$i" -ge "$n" ] && return 1
    echo "retry $i/$n in $((i * 10))s: $*" >&2; sleep $((i * 10)); i=$((i + 1))
  done
}
tag_commit() {  # repo-url tag -> commit (an annotated tag's peeled "^{}" entry, else the tag)
  local out
  out=$(retry 3 git ls-remote "$1" "refs/tags/$2" "refs/tags/$2^{}") || return 1
  awk -v t="refs/tags/$2" '$2 == t "^{}" { p = $1 } $2 == t { l = $1 } END { print (p != "" ? p : l) }' <<<"$out"
}

# ----------------------------------------------------------------------------- prerequisites
step "Host prerequisites"
# Installed before the build detached from the terminal (see above); only verify here.
mapfile -t missing < <(missing_packages)
[ ${#missing[@]} -eq 0 ] || die "build dependencies still missing: ${missing[*]}"
echo "all ${#NEED[@]} build dependencies installed"

# Download into the content-addressed cache, verifying the SHA-256 from the pins.
fetch() {  # url sha256 -> prints path
  local url=$1 sum=$2 name f
  [[ $sum =~ ^[0-9a-f]{64}$ ]] || die "no SHA-256 for $url"
  name=$(basename "${url%%\?*}")
  f=$WS/cache/dl/$sum-$name
  if [ ! -f "$f" ]; then
    retry 3 curl -fsSL --retry 3 -o "$f.part" "$url"
    echo "$sum  $f.part" | sha256sum -c --quiet - || { rm -f "$f.part"; die "checksum mismatch: $url"; }
    mv "$f.part" "$f"
  fi
  echo "$f"
}

# ----------------------------------------------------------------------------- source
step "Immich v$VERSION source"
SRC=$WS/src/immich-$VERSION
if [ ! -d "$SRC/.git" ]; then
  rm -rf "$SRC.part"
  retry 3 git clone -q --depth 1 --branch "v$VERSION" https://github.com/immich-app/immich.git "$SRC.part"
  mv "$SRC.part" "$SRC"
fi
IMMICH_COMMIT=$(git -C "$SRC" rev-parse HEAD)
REMOTE_COMMIT=$(tag_commit https://github.com/immich-app/immich.git "v$VERSION") \
  || die "cannot look up tag v$VERSION on github.com/immich-app/immich (network?)"
[ -n "$REMOTE_COMMIT" ] || die "tag v$VERSION not found on github.com/immich-app/immich"
[ "$IMMICH_COMMIT" = "$REMOTE_COMMIT" ] || die "checkout $IMMICH_COMMIT does not match tag v$VERSION ($REMOTE_COMMIT)"
echo "v$VERSION = $IMMICH_COMMIT"

step "Pins"
PINS=$(py "$KIT/lib/pins.py" "$SRC" "$MISE_PLATFORM") || die "cannot read the pins of v$VERSION (see above)"
eval "$PINS"
[ "$IMMICH_PKG_VERSION" = "$VERSION" ] || die "server/package.json says $IMMICH_PKG_VERSION"
[ "$IMMICH_LICENSE_FIELD" = "GNU Affero General Public License version 3" ] \
  || die "Immich licence field changed to '$IMMICH_LICENSE_FIELD'; review packaging/doc/copyright.in"
BASE_IMAGES_REV=$(py "$KIT/lib/oci.py" label "$BASE_IMAGE" "$BASE_IMAGE_DIGEST" org.opencontainers.image.revision)
[[ $BASE_IMAGES_REV =~ ^[0-9a-f]{40}$ ]] || die "cannot resolve base-images revision for $BASE_IMAGE_TAG"
cat <<EOF
Node.js $NODE_VERSION, pnpm $PNPM_VERSION, extism $EXTISM_VERSION, extism-js $EXTISM_JS_VERSION, binaryen $BINARYEN_VERSION
Jellyfin FFmpeg $FFMPEG_VERSION
base-server-prod:$BASE_IMAGE_TAG -> immich-app/base-images $BASE_IMAGES_REV
EOF
if [ "$HAS_FUTO" = 1 ]; then
  echo "FUTO Backups: restic $RESTIC_TAG ($RESTIC_DIGEST), restic-proxy $RESTIC_PROXY_TAG ($RESTIC_PROXY_DIGEST)"
else
  echo "FUTO Backups: not in v$VERSION (no restic / restic-proxy images)"
fi
[ "$HAS_NATIVE_CORE" = 1 ] || echo "native_core: not in v$VERSION"

step "Preflight: upstream recipes and layout"
BI=$WS/src/base-images-${BASE_IMAGES_REV:0:12}
if [ ! -d "$BI/server/sources" ]; then
  # Into a temporary folder first: an interrupted download must not leave a partial tree
  # that later runs would take as complete.
  rm -rf "$BI" "$BI.part"
  retry 3 sh -c 'rm -rf "$2"; mkdir -p "$2" && curl -fsSL "$1" | tar -xz -C "$2" --strip-components=1' sh \
    "https://codeload.github.com/immich-app/base-images/tar.gz/$BASE_IMAGES_REV" "$BI.part"
  [ -d "$BI.part/server/sources" ] || die "base-images $BASE_IMAGES_REV has no server/sources"
  mv "$BI.part" "$BI"
fi
# Review gate. upstream-reviewed/releases lists every reviewed release with its tag's commit:
# a release not listed stops for review (exit 3); a listed one whose tag now names another
# commit is refused. One reviewed recipe snapshot per major release (upstream-reviewed/v3,
# v4, ...), so accepting a new major's recipes leaves the previous major buildable; each
# snapshot belongs to the newest accepted release of its major.
REVIEWED=$KIT/upstream-reviewed/v${VERSION%%.*}
RELEASES=$KIT/upstream-reviewed/releases
# Oldest first: by major, minor, patch; a pre-release (4.0.0-rc.1) before its final release
# (as Debian orders 4.0.0~rc.1), pre-releases in version order (rc.2 before rc.10).
sort_releases() {
  awk '{ split($1, v, /[.-]/); print v[1], v[2], v[3], (index($1, "-") ? 0 : 1), $0 }' |
    LC_ALL=C sort -k1,1n -k2,2n -k3,3n -k4,4n -k5,5V | cut -d' ' -f5-
}
newest_accepted() { awk -v m="${VERSION%%.*}" 'index($1, m ".") == 1' "$RELEASES" | sort_releases | sed -n '$s/ .*//p'; }
if [ "$ACCEPT" = 1 ]; then
  touch "$RELEASES"
  old=$(awk -v v="$VERSION" '$1 == v { print $2 }' "$RELEASES")
  [ -z "$old" ] || [ "$old" = "$IMMICH_COMMIT" ] \
    || die "release $VERSION was reviewed at commit $old; tag v$VERSION now names $IMMICH_COMMIT: refusing"
  { awk -v v="$VERSION" '$1 != v' "$RELEASES"; echo "$VERSION $IMMICH_COMMIT"; } | sort_releases > "$RELEASES.new"
  mv -f "$RELEASES.new" "$RELEASES"
  # Accepting an older release (a rollback target, an upgrade baseline) keeps the newest's snapshot.
  if [ "$(newest_accepted)" = "$VERSION" ]; then
    py "$KIT/lib/drift.py" snapshot "$BI" "$SRC" "$REVIEWED"
    echo "recorded release $VERSION and the base-images ${BASE_IMAGES_REV:0:7} and Immich v$VERSION recipes as reviewed (commit upstream-reviewed/)"
  else
    echo "recorded release $VERSION as reviewed in $RELEASES (commit it); the recipes stay those of the newest release, $(newest_accepted)"
  fi
fi
pinned=$(awk -v v="$VERSION" '$1 == v { print $2 }' "$RELEASES" 2>/dev/null || true)
if [ -z "$pinned" ]; then
  # Shown with the release notes: what changed in the recipes since the newest reviewed release.
  if ! py "$KIT/lib/drift.py" compare "$REVIEWED" "$BI" "$SRC" > "$WS/logs/upstream-drift.diff"; then
    cat "$WS/logs/upstream-drift.diff"
    echo "upstream build recipes differ from the reviewed snapshot (diff above, also in $WS/logs/upstream-drift.diff):"
    echo "lib/build-image-stack.sh and this script re-implement them; update them to match as well"
  fi
  review "release $VERSION is not yet reviewed. Read its release notes:
  https://github.com/immich-app/immich/releases/tag/v$VERSION
then run: build-immich-deb.sh $VERSION --accept-upstream   and commit upstream-reviewed/"
fi
[ "$pinned" = "$IMMICH_COMMIT" ] \
  || die "release $VERSION was reviewed at commit $pinned; tag v$VERSION now names $IMMICH_COMMIT (re-pointed upstream): refusing"
echo "release $VERSION reviewed (commit $IMMICH_COMMIT)"
if [ "$VERSION" != "$(newest_accepted)" ]; then
  echo "an older accepted release (the newest is $(newest_accepted)): the recipe comparison applies to the newest only"
elif ! py "$KIT/lib/drift.py" compare "$REVIEWED" "$BI" "$SRC" > "$WS/logs/upstream-drift.diff"; then
  cat "$WS/logs/upstream-drift.diff"
  review "upstream build recipes changed since they were last reviewed (diff above, also in
  $WS/logs/upstream-drift.diff). lib/build-image-stack.sh and this script re-implement those
  recipes: update them to match, then re-run with --accept-upstream and commit upstream-reviewed/."
else
  echo "upstream recipes match the reviewed snapshot"
fi
problems=()
for f in LICENSE server/bin/start.sh server/bin/immich-admin server/bin/get-cpus.sh \
         packages/cli/bin/immich packages/plugin-core/manifest.json pnpm-lock.yaml; do
  [ -e "$SRC/$f" ] || problems+=("missing $f")
done
# The package depends on libmimalloc3 because start.sh preloads this exact file (see Depends).
grep -qF '/usr/lib/$(arch)-linux-gnu/libmimalloc.so.3' "$SRC/server/bin/start.sh" 2>/dev/null ||
  problems+=("server/bin/start.sh no longer preloads libmimalloc.so.3: update the libmimalloc3 dependency")
for v in NODE_URL PNPM_URL EXTISM_URL EXTISM_JS_URL BINARYEN_URL FFMPEG_URL; do
  retry 2 curl -fsIL -o /dev/null "${!v}" || problems+=("unreachable ${!v}")
done
[ ${#problems[@]} -eq 0 ] || die "preflight: ${problems[*]}"
echo "layout and download URLs OK"
if [ "$CHECK_ONLY" = 1 ]; then step "Preflight passed (--check)"; exit 0; fi

# ----------------------------------------------------------------------------- tools
step "Build tools"
# An unpacked tool or runtime is reused only if it came from the same URL and checksum
# (recorded in its .done): a re-pinned download under the same version is unpacked again.
cached() {  # dir url sha256 -> true if dir/.done records this url and sha256
  [ -f "$1/.done" ] && [ "$(cat "$1/.done")" = "$2 $3" ]
}
tool() {  # dir url sha256 kind
  local dir=$1 f
  cached "$dir" "$2" "$3" && return 0
  rm -rf "$dir"; mkdir -p "$dir"
  f=$(fetch "$2" "$3")
  case $4 in
    tar)  tar -xf "$f" -C "$dir" --strip-components=1 ;;
    tar0) tar -xf "$f" -C "$dir" ;;
    gz)   gzip -dc "$f" > "$dir/$(basename "${2%.gz}" | sed -E 's/-(x86_64|aarch64)-linux-v[0-9.]*$//')"; chmod 0755 "$dir"/* ;;
  esac
  echo "$2 $3" > "$dir/.done"
}
NODE_DIR=$WS/tools/node-$NODE_VERSION
tool "$NODE_DIR" "$NODE_URL" "$NODE_SHA256" tar
tool "$WS/tools/pnpm-$PNPM_VERSION" "$PNPM_URL" "$PNPM_SHA256" tar0
tool "$WS/tools/extism-$EXTISM_VERSION" "$EXTISM_URL" "$EXTISM_SHA256" tar0
tool "$WS/tools/extism-js-$EXTISM_JS_VERSION" "$EXTISM_JS_URL" "$EXTISM_JS_SHA256" gz
tool "$WS/tools/binaryen-$BINARYEN_VERSION" "$BINARYEN_URL" "$BINARYEN_SHA256" tar
PNPM_BIN=$(find "$WS/tools/pnpm-$PNPM_VERSION" -maxdepth 2 -type f -name pnpm -perm -u+x | head -1)
[ -n "$PNPM_BIN" ] || die "pnpm executable not found in $PNPM_URL"
mkdir -p "$WS/tools/bin-$VERSION"
ln -sfn "$PNPM_BIN" "$WS/tools/bin-$VERSION/pnpm"
BUILD_PATH=$WS/tools/bin-$VERSION:$NODE_DIR/bin:$WS/tools/extism-$EXTISM_VERSION:$WS/tools/extism-js-$EXTISM_JS_VERSION:$WS/tools/binaryen-$BINARYEN_VERSION/bin:/usr/bin:/bin
# shellcheck disable=SC2034  # used indirectly by the template export loop
NPM_VERSION=$(jq -r .version "$NODE_DIR/lib/node_modules/npm/package.json")
PATH=$BUILD_PATH node --version >/dev/null
PATH=$BUILD_PATH pnpm --version | grep -qx "$PNPM_VERSION" || die "pnpm version mismatch"
# Rust, for the native module (Immich 4.0 on): the release mise.lock names, from the Rust
# project's own archives (rustc, cargo, rust-std), each verified against its signature by the
# Rust release key, pinned by fingerprint (mise.lock has no checksum: upstream uses rustup).
RUST_KEY_FPR=108F66205EAEB0AAA8DD5E1C85AB96E6FA1BE5FE
RUST_DIR=""
if [ "$HAS_NATIVE_NODE" = 1 ]; then
  RUST_DIR=$WS/tools/rust-$RUST_VERSION
  if [ ! -e "$RUST_DIR/.done" ]; then
    rm -rf "$RUST_DIR" "$RUST_DIR.part"; mkdir -p "$RUST_DIR.part"
    G=$(mktemp -d); chmod 0700 "$G"
    retry 3 curl -fsSL -o "$G/key.asc" https://static.rust-lang.org/rust-key.gpg.ascii
    # The file must hold exactly the pinned key. Read and converted without importing it: an
    # import starts gpg-agent, which a minimal build host lacks (gpg then exits 2).
    fprs=$(gpg --batch --homedir "$G" --show-keys --with-colons "$G/key.asc" 2>/dev/null |
           awk -F: '$1 == "pub" { p = 1; next } p && $1 == "fpr" { print $10; p = 0 }' | paste -sd' ')
    [ "$fprs" = "$RUST_KEY_FPR" ] \
      || die "rust-key.gpg.ascii does not hold exactly the Rust release key $RUST_KEY_FPR (found: ${fprs:-none})"
    gpg --batch --homedir "$G" --dearmor < "$G/key.asc" > "$G/rust.gpg"
    for c in rustc cargo rust-std; do
      f=$c-$RUST_VERSION-$RUST_TRIPLE.tar.xz
      [ -f "$WS/cache/dl/$f" ] || retry 3 curl -fsSL -o "$WS/cache/dl/$f" "https://static.rust-lang.org/dist/$f"
      retry 3 curl -fsSL -o "$G/$f.asc" "https://static.rust-lang.org/dist/$f.asc"
      gpgv --quiet --keyring "$G/rust.gpg" "$G/$f.asc" "$WS/cache/dl/$f" 2>/dev/null \
        || { rm -f "$WS/cache/dl/$f"; die "signature check failed: $f"; }
      tar -xJf "$WS/cache/dl/$f" -C "$G"
      "$G/$c-$RUST_VERSION-$RUST_TRIPLE/install.sh" --prefix="$RUST_DIR.part" --disable-ldconfig >/dev/null
    done
    rm -rf "$G"; mv "$RUST_DIR.part" "$RUST_DIR"; touch "$RUST_DIR/.done"
  fi
  "$RUST_DIR/bin/rustc" --version | grep -q "^rustc $RUST_VERSION " || die "rustc is not $RUST_VERSION"
  echo "Rust $RUST_VERSION (signed by $RUST_KEY_FPR)"
fi

# ----------------------------------------------------------------------------- image stack
# Before the application: Immich 4.0's native module is compiled against this libvips.
step "Image stack for base-images ${BASE_IMAGES_REV:0:7}"
# shellcheck disable=SC2034  # LIBULTRAHDR_VERSION: set by the loop below (declare), read through ${!v}
LIBULTRAHDR_VERSION=none; HAS_ULTRAHDR=0; [ -f "$BI/server/sources/libultrahdr.json" ] && HAS_ULTRAHDR=1
for n in libvips libheif libjxl libraw imagemagick libultrahdr; do
  [ -f "$BI/server/sources/$n.json" ] || continue
  v=$(jq -r '.version // ""' "$BI/server/sources/$n.json"); declare "$(echo "${n^^}" | tr -cd 'A-Z')_VERSION=$v"
done
STACK=$WS/build/imagestack-${BASE_IMAGES_REV:0:12}
# Reused only if built by this version of lib/build-image-stack.sh.
STACK_RECIPE=$(grep -v '^[[:space:]]*#' "$KIT/lib/build-image-stack.sh" | sha256sum | cut -c1-16)   # comments do not count
if [ -e "$STACK/.done" ] && [ ! -e "$STACK/.recipe" ]; then echo "$STACK_RECIPE" > "$STACK/.recipe"; fi   # built before recipe tracking
# Stacks recorded with the older whole-file hash (comments included) were built by this same recipe.
if [ -e "$STACK/.done" ] && [ "$(cat "$STACK/.recipe")" = "$(sha256sum < "$KIT/lib/build-image-stack.sh" | cut -c1-16)" ]; then
  echo "$STACK_RECIPE" > "$STACK/.recipe"
fi
if [ -e "$STACK/.done" ] && [ "$(cat "$STACK/.recipe")" != "$STACK_RECIPE" ]; then
  echo "lib/build-image-stack.sh changed: rebuilding the image stack"; rm -f "$STACK/.done"
fi
in_ns() {  # run "$@" with $1 bind-mounted at /opt/immich/runtime/vips (private namespace)
  local prefix=$1; shift
  unshare -rm sh -c 'mount -t tmpfs tmpfs /opt && mkdir -p /opt/immich/runtime/vips &&
    mount --bind "$0" /opt/immich/runtime/vips && exec "$@"' "$prefix" "$@"
}
# The smoke test's HEIC sample lives with the stack, so the library sources in src/image-stack
# are only a download cache that --prune may delete. A stack built before that, whose
# sources are gone, is rebuilt.
HEIC_SAMPLE=$STACK/example.heic
HEIC_SRC=$WS/src/image-stack/libheif/examples/example.heic
if [ -e "$STACK/.done" ] && [ ! -f "$HEIC_SAMPLE" ] && [ ! -f "$HEIC_SRC" ]; then
  echo "image stack has no HEIC sample and its sources are gone: rebuilding it"; rm -f "$STACK/.done"
fi
if [ ! -e "$STACK/.done" ]; then
  rm -rf "$STACK"; mkdir -p "$STACK/prefix"
  in_ns "$STACK/prefix" bash "$KIT/lib/build-image-stack.sh" libs "$BI/server/sources" "$WS/src/image-stack"
  cp "$HEIC_SRC" "$HEIC_SAMPLE"
  echo "$STACK_RECIPE" > "$STACK/.recipe"
  touch "$STACK/.done"
else
  echo "cached: $STACK"
  [ -f "$HEIC_SAMPLE" ] || cp "$HEIC_SRC" "$HEIC_SAMPLE"
fi
# ----------------------------------------------------------------------------- application
APPB=$WS/build/app-$VERSION
if [ "$CLEAN" = 1 ]; then
  step "Cleaning previous build of $VERSION"
  rm -rf "$APPB" "$WS/stage/immich-$VERSION" "$WS"/out/immich_"$DEB_UPSTREAM"-*
fi
# The cached application build is reused only if it was built by these same commands.
APP_RECIPE=$(sed -n '/^  step "Application build (pnpm/,/^  touch "\$APPB\/.done"/p' "$KIT/build-immich-deb.sh" \
  | grep -v '^[[:space:]]*#' | sha256sum | cut -c1-16)   # comment lines do not count
# The native module is compiled against the image stack: a rebuilt stack rebuilds it.
[ "$HAS_NATIVE_NODE" = 1 ] && APP_RECIPE=$APP_RECIPE-$(echo "$STACK $STACK_RECIPE" | sha256sum | cut -c1-8)
if [ -e "$APPB/.done" ] && [ ! -e "$APPB/.recipe" ]; then echo "$APP_RECIPE" > "$APPB/.recipe"; fi   # built before recipe tracking
if [ -e "$APPB/.done" ] && [ "$(cat "$APPB/.recipe")" != "$APP_RECIPE" ]; then
  echo "application build recipe changed: rebuilding $APPB"; rm -f "$APPB/.done"
fi
if [ ! -e "$APPB/.done" ]; then
  step "Application build (pnpm, as in server/Dockerfile)"
  rm -rf "$APPB"; mkdir -p "$APPB"
  git -C "$SRC" checkout -q -- . && git -C "$SRC" clean -qfdx -e node_modules
  (
    cd "$SRC"
    # Isolate pnpm/npm from the user's own configuration and caches: a global
    # ~/.config/pnpm/config.yaml storeDir would otherwise win over the environment.
    X=$WS/xdg; mkdir -p "$X"/{config,cache,data,state}
    export XDG_CONFIG_HOME=$X/config XDG_CACHE_HOME=$X/cache XDG_DATA_HOME=$X/data XDG_STATE_HOME=$X/state
    export npm_config_userconfig=$X/config/npmrc npm_config_cache=$X/cache/npm
    export npm_config_store_dir=$WS/cache/pnpm-store pnpm_config_store_dir=$WS/cache/pnpm-store
    export PATH=$BUILD_PATH CI=1 COREPACK_ENABLE_DOWNLOAD_PROMPT=0 PYTHONDONTWRITEBYTECODE=1
    case "$(pnpm store path)" in
      "$WS/cache/pnpm-store"*) ;;
      *) die "pnpm would use store $(pnpm store path), not $WS/cache/pnpm-store" ;;
    esac
    retry 3 pnpm install --frozen-lockfile
    pnpm --filter @immich/sdk build
    pnpm --filter @immich/plugin-sdk build
    if [ "$HAS_NATIVE_NODE" = 1 ]; then
      # As upstream's native stage, against the bundled libvips (rs-vips links it through
      # pkg-config) in the build namespace; rpath and paths as for the other native code.
      export CARGO_HOME=$WS/cache/cargo CARGO_NET_RETRY=5 CARGO_INCREMENTAL=0
      export RUSTFLAGS="-C link-arg=-Wl,-rpath,/opt/immich/runtime/vips/lib --remap-path-prefix=$SRC=/usr/src/app --remap-path-prefix=$CARGO_HOME=/cargo"
      in_ns "$STACK/prefix" env PATH="$RUST_DIR/bin:$PATH" PKG_CONFIG_PATH=/opt/immich/runtime/vips/lib/pkgconfig \
        pnpm --filter @immich/native-core build
      unset RUSTFLAGS
    fi
    pnpm --filter immich build
    pnpm --filter immich --prod deploy "$APPB/server"
    pnpm --filter immich-web build
    pnpm --filter @immich/cli build
    pnpm --filter @immich/cli --prod --no-optional deploy "$APPB/cli"
    pnpm --filter @immich/plugin-core build
  )
  cp -a "$SRC/web/build" "$APPB/www"
  mkdir -p "$APPB/plugins/immich-plugin-core"
  cp -a "$SRC/packages/plugin-core/dist" "$APPB/plugins/immich-plugin-core/dist"
  cp "$SRC/packages/plugin-core/manifest.json" "$APPB/plugins/immich-plugin-core/"
  echo "$APP_RECIPE" > "$APPB/.recipe"
  touch "$APPB/.done"
else
  step "Application build: cached ($APPB)"
fi
# The sharp the server itself depends on (pnpm links it as node_modules/sharp); Immich 4.0
# replaced it with its native module.
SHARP_PKG=""; SHARP_VERSION=none; HAS_SHARP=0
if [ -n "$SHARP_RANGE" ]; then
  SHARP_PKG=$(readlink -f "$APPB/server/node_modules/sharp")
  [ -f "$SHARP_PKG/package.json" ] || die "server/node_modules/sharp not found in the application build"
  SHARP_VERSION=$(jq -r .version "$SHARP_PKG/package.json"); HAS_SHARP=1
fi
[ "$HAS_SHARP" = 1 ] || [ "$HAS_NATIVE_NODE" = 1 ] || die "v$VERSION has neither sharp nor the native module"

# ----------------------------------------------------------------------------- runtimes
step "Jellyfin FFmpeg $FFMPEG_VERSION"
FFDIR=$WS/build/ffmpeg-$FFMPEG_VERSION
if ! cached "$FFDIR" "$FFMPEG_URL" "$FFMPEG_SHA256"; then
  rm -rf "$FFDIR"; mkdir -p "$FFDIR/bin"
  tar -xJf "$(fetch "$FFMPEG_URL" "$FFMPEG_SHA256")" -C "$FFDIR/bin"
  [ -x "$FFDIR/bin/ffmpeg" ] && [ -x "$FFDIR/bin/ffprobe" ] || die "ffmpeg/ffprobe missing in archive"
  echo "$FFMPEG_URL $FFMPEG_SHA256" > "$FFDIR/.done"
fi
"$FFDIR/bin/ffmpeg" -L 2>&1 | grep -q "GNU General Public License" || die "unexpected FFmpeg licence"

if [ "$HAS_FUTO" = 1 ]; then
  step "restic / restic-proxy"
  RSDIR=$WS/build/restic-${RESTIC_DIGEST:7:12}-proxy-${RESTIC_PROXY_DIGEST:7:12}
  if [ ! -e "$RSDIR/.done" ]; then
    rm -rf "$RSDIR"; mkdir -p "$RSDIR/bin"
    py "$KIT/lib/oci.py" extract "$RESTIC_IMAGE" "$RESTIC_DIGEST" "$RESTIC_PATH" "$RSDIR/bin/restic"
    py "$KIT/lib/oci.py" extract "$RESTIC_PROXY_IMAGE" "$RESTIC_PROXY_DIGEST" "$RESTIC_PROXY_PATH" "$RSDIR/bin/restic-proxy"
    chmod 0755 "$RSDIR"/bin/*
    py "$KIT/lib/oci.py" label "$RESTIC_IMAGE" "$RESTIC_DIGEST" org.opencontainers.image.revision > "$RSDIR/restic-revision"
    touch "$RSDIR/.done"
  fi
  RESTIC_VERSION=$("$RSDIR/bin/restic" version | awk '{print $2}')
  RESTIC_REVISION=$(cat "$RSDIR/restic-revision")
  RESTIC_PROXY_VERSION=${RESTIC_PROXY_TAG#v}
  echo "restic $RESTIC_VERSION (futo-org/restic ${RESTIC_REVISION:-unknown}), restic-proxy $RESTIC_PROXY_VERSION"
else
  RSDIR=""; RESTIC_VERSION=none; RESTIC_REVISION=""; RESTIC_PROXY_VERSION=none
fi

SHARPB=$STACK/sharp-$SHARP_VERSION-node$NODE_VERSION
if [ "$HAS_SHARP" = 1 ] && [ ! -e "$SHARPB/.done" ]; then
  rm -rf "$SHARPB"
  in_ns "$STACK/prefix" bash "$KIT/lib/build-image-stack.sh" sharp "$SHARP_PKG" "$NODE_DIR" "$SHARPB"
  touch "$SHARPB/.done"
fi

step "Reverse-geocoding data (as in base-images ${BASE_IMAGES_REV:0:7})"
GEO=$WS/build/geodata-${BASE_IMAGES_REV:0:12}
if [ ! -e "$GEO/.done" ]; then
  rm -rf "$GEO"; mkdir -p "$GEO/data"
  awk '/^FROM .* AS geodata/{g=1;next} /^FROM /{g=0} g && /^ADD /' "$BI/server/Dockerfile" \
    | grep -oE 'https://[^ ]+ /build/geodata/[^ ]+' > "$GEO/urls"
  [ "$(wc -l < "$GEO/urls")" -ge 4 ] || die "could not parse geodata URLs from base-images Dockerfile"
  while read -r url dest; do
    retry 3 curl -fsSL -o "$GEO/data/$(basename "$dest")" "$url"
  done < "$GEO/urls"
  ( cd "$GEO/data"
    for z in *.zip; do [ -e "$z" ] && unzip -q "$z" && rm "$z"; done
    date --iso-8601=seconds | tr -d '\n' > geodata-date.txt
    sha256sum -- * > ../SHA256SUMS )
  touch "$GEO/.done"
fi
NATURAL_EARTH_VERSION=$(grep -oE 'natural-earth-vector/[^/]+' "$GEO/urls" | head -1 | cut -d/ -f2)
echo "geodata from $(cat "$GEO/data/geodata-date.txt"), Natural Earth $NATURAL_EARTH_VERSION"

# ----------------------------------------------------------------------------- licence texts
step "Licence and notice texts"
if [ "$HAS_FUTO" = 1 ]; then
  DOCS=$WS/build/docs-ffmpeg$FFMPEG_VERSION-proxy$RESTIC_PROXY_VERSION-restic${RESTIC_REVISION:0:12}
else
  DOCS=$WS/build/docs-ffmpeg$FFMPEG_VERSION-nofuto
fi
if [ ! -e "$DOCS/.done" ]; then
  rm -rf "$DOCS"; mkdir -p "$DOCS/ffmpeg" "$DOCS/fdk-aac-stripped"
  FFC=$(tag_commit https://github.com/jellyfin/jellyfin-ffmpeg.git "v$FFMPEG_VERSION") \
    || die "cannot look up jellyfin-ffmpeg tag v$FFMPEG_VERSION (network?)"
  [ -n "$FFC" ] || die "jellyfin-ffmpeg tag v$FFMPEG_VERSION not found"
  echo "$FFC" > "$DOCS/ffmpeg-commit"
  J=https://raw.githubusercontent.com/jellyfin/jellyfin-ffmpeg/$FFC
  retry 3 curl -fsSL -o "$DOCS/ffmpeg/LICENSE.md" "$J/LICENSE.md"
  retry 3 curl -fsSL -o "$DOCS/ffmpeg/COPYING.GPLv3" "$J/COPYING.GPLv3"
  retry 3 curl -fsSL -o "$DOCS/fdk.sh" "$J/builder/scripts.d/50-fdk-aac-stripped.sh" \
    || die "jellyfin-ffmpeg no longer has 50-fdk-aac-stripped.sh; review the FDK sections of the packaging"
  FDK_REPO=$(sed -n 's/^SCRIPT_REPO="\(.*\)"/\1/p' "$DOCS/fdk.sh"); FDK_REPO=${FDK_REPO%.git}
  FDK_COMMIT=$(sed -n 's/^SCRIPT_COMMIT="\(.*\)"/\1/p' "$DOCS/fdk.sh")
  [[ $FDK_COMMIT =~ ^[0-9a-f]{40}$ && $FDK_REPO == https://gitlab.freedesktop.org/* ]] || die "cannot parse FDK pin"
  echo "$FDK_COMMIT" > "$DOCS/fdk-commit"
  retry 3 curl -fsSL -o "$DOCS/fdk-aac-stripped/NOTICE" "$FDK_REPO/-/raw/$FDK_COMMIT/NOTICE"
  retry 3 curl -fsSL -o "$DOCS/fdk-aac-stripped/README.fedora" "$FDK_REPO/-/raw/$FDK_COMMIT/README.fedora" || true
  if [ "$HAS_FUTO" = 1 ]; then
    retry 3 curl -fsSL -o "$DOCS/LICENSE-FUTO-Source-First-1.1" "https://raw.githubusercontent.com/futo-org/backups/$RESTIC_PROXY_TAG/LICENSE"
    grep -q "Source First License 1.1" "$DOCS/LICENSE-FUTO-Source-First-1.1" || die "restic-proxy licence is no longer Source First 1.1; review packaging"
    retry 3 curl -fsSL -o "$DOCS/LICENSE-restic" "https://raw.githubusercontent.com/futo-org/restic/${RESTIC_REVISION:-master}/LICENSE"
    grep -q "BSD 2-Clause" "$DOCS/LICENSE-restic" || die "restic licence changed; review packaging"
  fi
  touch "$DOCS/.done"
fi
# shellcheck disable=SC2034  # used indirectly by the template export loop
FFMPEG_COMMIT=$(cat "$DOCS/ffmpeg-commit"); FDK_COMMIT=$(cat "$DOCS/fdk-commit")
# FUTO's orchestrator library comes with FUTO Backups; the copyright file describes both together.
if [ "$HAS_FUTO" = 0 ] && grep -q '"@futo-org/' "$SRC/server/package.json"; then
  die "v$VERSION depends on a @futo-org package but has no restic images; review the FUTO packaging"
fi

# ----------------------------------------------------------------------------- revision & changelog
step "Version and changelog"
# Input fingerprint: only what can change the package. Publishing settings in config.env
# (REPO_KEY, MIRROR_*), kit files the package does not depend on (publishing, comparison,
# drift, smoke-test and workspace-pruning helpers) and comment lines of this script (help
# text) are left out, so changing them does not start a new revision.
FPR=$( { echo "$IMMICH_COMMIT"; py "$KIT/lib/pins.py" "$SRC" "$MISE_PLATFORM"; echo "$DEB_ARCH $BASE_IMAGES_REV $RESTIC_VERSION $SHARP_VERSION";
         printf '%s\n' "MAINTAINER=$MAINTAINER" "DIST=$DIST" "COPYRIGHT_YEARS=$COPYRIGHT_YEARS" "STATIC_DEPENDS=$STATIC_DEPENDS";
         cat "$GEO/SHA256SUMS"
         grep -v '^[[:space:]]*#' "$KIT/build-immich-deb.sh"
         cd "$KIT" && find packaging lib/pins.py lib/oci.py lib/build-image-stack.sh \
           lib/js-license-inventory.mjs -type f -print0 | sort -z | xargs -0 sha256sum; } | sha256sum | cut -c1-16)
# The last build of this architecture: state/<arch>/ (last.env, changelog, components).
STATE=$WS/state/$DEB_ARCH
# Older layout of this kit: the same files directly in state/, with LAST_VERSION. They describe
# this package, so they are moved over once, keeping the revision and changelog.
if [ -f "$WS/state/last.env" ] && [ ! -f "$STATE/last.env" ]; then
  sed 's/^LAST_VERSION=/LAST_UPSTREAM=/' "$WS/state/last.env" > "$STATE/last.env"
  for f in changelog components; do [ ! -f "$WS/state/$f" ] || mv -f "$WS/state/$f" "$STATE/$f"; done
  rm -f "$WS/state/last.env"
  echo "note: moved the last build's state from the older layout (state/) to $STATE"
fi
LAST_UPSTREAM=""; LAST_REVISION=""; LAST_FPR=""
# shellcheck source=/dev/null
[ -f "$STATE/last.env" ] && . "$STATE/last.env"
# The last build's package version (release candidates in Debian form: 4.0.0-rc.1 -> 4.0.0~rc.1).
LAST_DEB=""; [ -z "$LAST_UPSTREAM" ] || LAST_DEB=$(debver "$LAST_UPSTREAM")-$LAST_REVISION
if [ -n "$REVISION" ]; then :
elif [ -z "$LAST_UPSTREAM" ] || [ "$VERSION" != "$LAST_UPSTREAM" ]; then REVISION=1
elif [ "$FPR" = "$LAST_FPR" ]; then REVISION=$LAST_REVISION
else REVISION=$((LAST_REVISION + 1)); fi
DEB_VERSION=$DEB_UPSTREAM-$REVISION
if [ -n "$LAST_DEB" ] && dpkg --compare-versions "$DEB_VERSION" lt "$LAST_DEB"; then
  die "$DEB_VERSION is older than the last build $LAST_DEB in this workspace"
fi
if [ "$DEB_VERSION" = "$LAST_DEB" ] && [ "$FPR" != "$LAST_FPR" ]; then
  die "the inputs changed since $DEB_VERSION was built, so the package would differ under the same
  version (apt and the publish script reject that); use --revision $((LAST_REVISION + 1)) or leave --revision out"
fi
echo "package version $DEB_VERSION (inputs $FPR; last build ${LAST_DEB:-none})"
if [ ${#MESSAGES[@]} -gt 0 ] && [ "$DEB_VERSION" = "$LAST_DEB" ]; then
  die "--message needs a new changelog entry, but nothing changed since $DEB_VERSION; add --revision $((REVISION + 1))"
fi

# The new entry's date. It must be later than the entry before it (Lintian rejects an entry
# without a new date), also when SOURCE_DATE_EPOCH is older: then one second after it, still
# deterministic.
epoch=${ENTRY_EPOCH:-$(date +%s)}
if [ -f "$STATE/changelog" ]; then
  prev=$(dpkg-parsechangelog -l "$STATE/changelog" -S Timestamp)
  [ "$epoch" -gt "$prev" ] || epoch=$((prev + 1))
fi
if [ -n "$ENTRY_EPOCH" ]; then DATE=$(LC_ALL=C date -R -u -d "@$epoch"); else DATE=$(date -R -d "@$epoch"); fi
COMPONENTS="NODE_VERSION=$NODE_VERSION FFMPEG_VERSION=$FFMPEG_VERSION RESTIC_VERSION=$RESTIC_VERSION RESTIC_PROXY_VERSION=$RESTIC_PROXY_VERSION BASE_IMAGE_TAG=$BASE_IMAGE_TAG LIBVIPS_VERSION=$LIBVIPS_VERSION SHARP_VERSION=$SHARP_VERSION"
declare -A LABEL=([NODE_VERSION]="Node.js" [FFMPEG_VERSION]="Jellyfin FFmpeg" [RESTIC_VERSION]="restic"
  [RESTIC_PROXY_VERSION]="restic-proxy" [BASE_IMAGE_TAG]="Immich base image" [LIBVIPS_VERSION]="libvips"
  [SHARP_VERSION]="sharp")

subst() {  # template -> stdout, failing on unresolved @PLACEHOLDERS@
  py - "$1" <<'PYEOF'
import os, re, sys
s = open(sys.argv[1]).read()
# @IF_NAME@ ... @ENDIF_NAME@ line blocks are kept only when TPL_HAS_NAME=1.
s = re.sub(r"^@IF_([A-Z_]+)@\n(.*?)^@ENDIF_\1@\n",
           lambda m: m.group(2) if os.environ.get("TPL_HAS_" + m.group(1)) == "1" else "", s, flags=re.M | re.S)
s = re.sub(r"@([A-Z][A-Z0-9_]*)@", lambda m: os.environ.get("TPL_" + m.group(1), m.group(0)), s)
left = sorted(set(re.findall(r"@[A-Z][A-Z0-9_]*@", s)))
if left:
    sys.exit(f"{sys.argv[1]}: unresolved {left}")
sys.stdout.write(s)
PYEOF
}
for v in VERSION DEB_VERSION IMMICH_COMMIT NODE_VERSION NPM_VERSION FFMPEG_VERSION FFMPEG_COMMIT FFMPEG_SHA256 \
         FDK_COMMIT RESTIC_VERSION RESTIC_PROXY_VERSION RESTIC_PROXY_TAG BASE_IMAGE_TAG BASE_IMAGES_REV \
         LIBVIPS_VERSION LIBHEIF_VERSION LIBJXL_VERSION LIBRAW_VERSION IMAGEMAGICK_VERSION SHARP_VERSION \
         LIBULTRAHDR_VERSION RUST_VERSION \
         NATURAL_EARTH_VERSION DATE MAINTAINER DIST COPYRIGHT_YEARS DEB_ARCH DB_EXTENSIONS; do
  export "TPL_$v=${!v}"
done
# The image stack's licences (DEP-5 License field): libultrahdr adds Apache-2.0.
TPL_IMAGE_STACK_LICENSE="LGPL-2+ and LGPL-3+ and (LGPL-2.1 or CDDL-1.0) and BSD-3-clause and ImageMagick"
[ "$HAS_ULTRAHDR" = 1 ] && TPL_IMAGE_STACK_LICENSE="$TPL_IMAGE_STACK_LICENSE and Apache-2.0"
export TPL_IMAGE_STACK_LICENSE
export TPL_HAS_FUTO=$HAS_FUTO TPL_HAS_NATIVE_CORE=$HAS_NATIVE_CORE TPL_HAS_SHARP=$HAS_SHARP \
       TPL_HAS_NATIVE_NODE=$HAS_NATIVE_NODE TPL_HAS_ULTRAHDR=$HAS_ULTRAHDR
# Immich 4.0 takes saved settings from IMMICH_CONFIG_* variables (and locks them in the web
# interface); earlier releases had only a few dedicated variables.
if grep -q "^export const CONFIG_ENV_PREFIX = 'IMMICH_CONFIG_';" "$SRC/server/src/constants.ts"; then
  export TPL_HAS_CONFIG_ENV=1 TPL_HAS_LEGACY_ENV=0
else
  export TPL_HAS_CONFIG_ENV=0 TPL_HAS_LEGACY_ENV=1
fi
# Shared by preinst and the helpers in /usr/libexec/immich (preinst cannot source a file).
TPL_DUMP_FUNCTIONS=$(cat "$KIT/packaging/dump-functions.sh"); export TPL_DUMP_FUNCTIONS
export TPL_IMMICH_VERSION=$VERSION TPL_FDK_COMMIT_SHORT=${FDK_COMMIT:0:8} \
       TPL_RESTIC_PROXY_IMAGE=$RESTIC_PROXY_IMAGE:$RESTIC_PROXY_TAG

# One changelog bullet, wrapped to Debian's 80-column limit.
bullet() { printf '%s\n' "$*" | fold -s -w 74 | sed -e 's/ *$//' -e '1s/^/  * /' -e '2,$s/^/    /'; }
CHANGELOG=$(mktemp)
if [ -z "$LAST_UPSTREAM" ]; then
  subst "$KIT/packaging/doc/changelog-initial.in" > "$CHANGELOG"
  if [ ${#MESSAGES[@]} -gt 0 ]; then   # insert extra bullets before the trailer's blank line
    for m in "${MESSAGES[@]}"; do bullet "$m"; done > "$CHANGELOG.msg"
    py - "$CHANGELOG" "$CHANGELOG.msg" <<'PYEOF'
import sys
lines = open(sys.argv[1]).read().split("\n"); extra = open(sys.argv[2]).read().rstrip("\n").split("\n")
i = next(n for n, l in enumerate(lines) if l.startswith(" -- ")) - 1
open(sys.argv[1], "w").write("\n".join(lines[:i] + extra + lines[i:]))
PYEOF
    rm -f "$CHANGELOG.msg"
  fi
elif [ "$DEB_VERSION" = "$LAST_DEB" ]; then
  cp "$STATE/changelog" "$CHANGELOG"        # identical inputs: unchanged changelog
else
  {
    echo "immich ($DEB_VERSION) $DIST; urgency=medium"; echo
    if [ "$VERSION" != "$LAST_UPSTREAM" ]; then
      bullet "New upstream release $VERSION (commit $IMMICH_COMMIT)."
    else
      bullet "Rebuild of $VERSION with updated packaging or pins."
    fi
    LASTC=$(cat "$STATE/components" 2>/dev/null || true)
    for kv in $COMPONENTS; do
      k=${kv%%=*}; new=${kv#*=}; old=$(tr ' ' '\n' <<<"$LASTC" | sed -n "s/^$k=//p")
      [ -n "$old" ] && [ "$old" != "$new" ] && bullet "${LABEL[$k]}: $old -> $new."
    done
    for m in "${MESSAGES[@]}"; do bullet "$m"; done
    echo; echo " -- $MAINTAINER  $DATE"; echo
    cat "$STATE/changelog"
  } > "$CHANGELOG"
fi
dpkg-parsechangelog -l "$CHANGELOG" -S Version | grep -qx "$DEB_VERSION" || die "changelog does not parse"
# The " -- name <email>  date" trailer is exempt: Lintian checks only the entry's text, and
# a GitHub noreply address alone makes the trailer longer than 80 characters.
long=$(sed -n '1,/^ -- /p' "$CHANGELOG" | awk '!/^ -- / && length > 80 { print NR ": " $0 }')
[ -z "$long" ] || die "changelog lines longer than 80 characters (Lintian rejects them):
$long"
sed -n '1,/^ -- /p' "$CHANGELOG"

# ----------------------------------------------------------------------------- stage
step "Assembling staging tree"
ST=$WS/stage/immich-$VERSION
rm -rf "$ST"; mkdir -p "$ST/opt/immich/app" "$ST/opt/immich/build" "$ST/opt/immich/runtime"
O=$ST/opt/immich
cp -a "$APPB/server" "$O/app/server"
cp -a "$APPB/cli" "$O/app/cli"
install -m 0644 "$SRC/LICENSE" "$O/app/LICENSE"
ln -sfn ../../cli/bin/immich "$O/app/server/bin/immich"
rm -f "$O/app/server/bin/immich-dev" "$O"/app/{server,cli}/pnpm-lock.yaml "$O"/app/{server,cli}/pnpm-workspace.yaml "$O/app/cli/README.md"
cp -a "$APPB/www" "$O/build/www"
cp -a "$APPB/plugins" "$O/build/plugins"
mkdir -p "$O/build/geodata"
cp -a "$GEO/data/." "$O/build/geodata/"
install -m 0644 "$GEO/SHA256SUMS" "$O/build/geodata/SOURCE-SHA256SUMS"
# build-lock.json: where Immich's About dialog (server-info) looks up the versions of the image
# libraries when there is no command-line tool to ask (it runs "magick --version", which the
# package does not ship: ImageMagick is a libvips loader here). Same "sources" layout as the
# Docker image's file, from the same base-images recipe the stack is built from.
for n in libvips libheif libjxl libraw imagemagick libultrahdr; do
  [ -f "$BI/server/sources/$n.json" ] || continue
  jq -c --arg n "$n" '{name: $n, version: (.version // "")}' "$BI/server/sources/$n.json"
done | jq -s '{sources: .}' > "$O/build/build-lock.json"
chmod 0644 "$O/build/build-lock.json"

cp -a "$NODE_DIR" "$O/runtime/node"; rm -rf "$O/runtime/node/include" "$O/runtime/node/.done"
cp -a "$FFDIR" "$O/runtime/ffmpeg"; rm -f "$O/runtime/ffmpeg/.done"
if [ "$HAS_FUTO" = 1 ]; then mkdir -p "$O/runtime/restic/bin"; cp -a "$RSDIR/bin/." "$O/runtime/restic/bin/"; fi

cp -a "$STACK/prefix" "$O/runtime/vips"
( cd "$O/runtime/vips"
  rm -rf include lib/pkgconfig lib/cmake share/doc share/man share/gtk-doc share/locale share/licenses \
         "lib/$GNU_TRIPLET" REVISIONS
  find . \( -name '*.a' -o -name '*.la' \) -delete
  find bin -type f ! -name 'vips*' -delete 2>/dev/null || true
  find . -type l ! -exec test -e {} \; -delete )
# Immich's hardened ImageMagick policy (base-images server/policy.xml, which its Dockerfile
# copies to /etc/ImageMagick): libvips hands formats it cannot read itself to ImageMagick, and
# ImageMagick's default policy allows MVG, MSL, URL, TEXT, delegates, ... in uploaded files.
# The bundled ImageMagick reads its policy from its own prefix, so it replaces the default there.
[ -f "$BI/server/policy.xml" ] || die "base-images $BASE_IMAGES_REV has no server/policy.xml"
[ -f "$O/runtime/vips/etc/ImageMagick-7/policy.xml" ] || die "ImageMagick's policy.xml not found in the image stack"
install -m 0644 "$BI/server/policy.xml" "$O/runtime/vips/etc/ImageMagick-7/policy.xml"

if [ "$HAS_SHARP" = 1 ]; then
  # sharp: our binding; remove the prebuilt binding and its limited libvips
  SP=$O/app/server/node_modules/.pnpm/${SHARP_PKG#"$APPB"/server/node_modules/.pnpm/}
  [ -d "$SP" ] || die "sharp package not found in the staging tree ($SP)"
  install -d -m 0755 "$SP/src/build/Release"
  install -m 0644 "$SHARPB"/sharp-*.node "$SP/src/build/Release/"
  find "$O/app/server/node_modules" -path '*/@img/*' \( -name 'sharp-linux*' -o -name 'sharp-libvips-linux*' -o -name 'sharp-wasm32' \) -type l -delete
  rm -rf "$O"/app/server/node_modules/.pnpm/@img+sharp-linux* "$O"/app/server/node_modules/.pnpm/@img+sharp-libvips-linux*
fi

# prebuilds that can never load on this Debian architecture (glibc), build intermediates, bytecode
find "$O/app" -type d -path '*/prebuilds/*' -prune ! -name "$NODE_PLATFORM" -exec rm -rf {} +
find "$O/app" -type f -name '*.musl.node' -delete
# napi-rs packages that bundle every platform's binary as <name>.<os>-<arch>[-<abi>].node
# (Immich 4.0's @immich/walkrs): keep only this platform's glibc build.
find "$O/app" -type f -regextype posix-extended \
  -regex '.*\.(linux|darwin|win32|android|freebsd|openbsd|sunos)-[a-z0-9]+(-[a-z]+)?\.node' \
  ! -name "*.$NODE_PLATFORM-gnu.node" ! -name "*.$NODE_PLATFORM.node" -delete
find "$O/app" -type d -path '*/better-sqlite3/build/Release/obj.target' -prune -exec rm -rf {} +
find "$O/app" -type f -path '*/better-sqlite3/build/Release/test_extension.node' -delete
find "$O/app" -type d -name __pycache__ -prune -exec rm -rf {} +

# packaging files
install -d -m 0755 "$ST/DEBIAN" "$ST/usr/libexec/immich" "$ST/usr/lib/systemd/system" "$ST/usr/share/lintian/overrides"
install -m 0755 "$KIT"/packaging/DEBIAN/{postinst,prerm,postrm} "$ST/DEBIAN/"
subst "$KIT/packaging/DEBIAN/preinst.in" > "$ST/DEBIAN/preinst"
install -m 0644 "$KIT/packaging/DEBIAN/triggers" "$ST/DEBIAN/triggers"
# Every helper is a template (the database extensions postgresql-setup creates come from the
# release itself, pins.py: @Extensions in its schema; several share @DUMP_FUNCTIONS@).
for f in "$KIT"/packaging/usr/libexec/immich/*; do
  subst "$f" > "$ST/usr/libexec/immich/${f##*/}"
  chmod 0755 "$ST/usr/libexec/immich/${f##*/}"
done
subst "$KIT/packaging/immich.service.in" > "$ST/usr/lib/systemd/system/immich.service"
install -D -m 0755 "$KIT/packaging/usr/sbin/immich-admin" "$ST/usr/sbin/immich-admin"
install -d -m 0755 "$ST/usr/share/man/man8"
gzip -9n -c "$KIT/packaging/usr/share/man/man8/immich-admin.8" > "$ST/usr/share/man/man8/immich-admin.8.gz"
# HTTPS site: immich-nginx, its site template and default settings, the renewal timer
install -m 0755 "$KIT/packaging/usr/sbin/immich-nginx" "$ST/usr/sbin/immich-nginx"
bash -n "$ST/usr/sbin/immich-nginx" || die "immich-nginx has a syntax error"
gzip -9n -c "$KIT/packaging/usr/share/man/man8/immich-nginx.8" > "$ST/usr/share/man/man8/immich-nginx.8.gz"
# The manual pages are written by hand (fuller than --help); every subcommand and option a
# tool's help text names must appear in its page, so the two cannot drift apart unnoticed.
for tool in immich-nginx immich-admin; do
  help=$(awk 'NR > 2 { if (!/^#/) exit; print }' "$KIT/packaging/usr/sbin/$tool")
  page=$(sed 's/\\-/-/g' "$KIT/packaging/usr/share/man/man8/$tool.8")
  missing=()
  for w in $(sed -nE "s/^#[[:space:]]+(sudo )?$tool ([a-z][a-z-]*).*/\2/p" <<<"$help") \
           $(grep -oE -- '--[a-z][a-z-]*' <<<"$help" | sort -u); do
    grep -qwF -- "$w" <<<"$page" || missing+=("$w")
  done
  [ ${#missing[@]} -eq 0 ] || die "packaging/usr/share/man/man8/$tool.8 does not describe ${missing[*]} (named in $tool's help)"
done
install -d -m 0755 "$ST/usr/share/immich"
install -m 0644 "$KIT"/packaging/usr/share/immich/{nginx-site.conf.in,nginx.env} "$ST/usr/share/immich/"
install -m 0644 "$KIT"/packaging/immich-tls-renew.{service,timer} "$ST/usr/lib/systemd/system/"
# Settings this release knows, for check-settings: its environment schema (EnvSchema), the
# names its server reads directly (process.env.X: machine learning, ...) and those of its
# start scripts (DB_PASSWORD_FILE, CPU_CORES, ...).
ENVDTO=$O/app/server/dist/dtos/env.dto.js
[ -f "$ENVDTO" ] || die "$ENVDTO missing: Immich's environment schema moved (check-settings depends on it)"
sed -n '/^export const DEPRECATED_CONFIG_VARIABLES = {/,/^};/p' "$O/app/server/dist/constants.js" |
  sed -n "s/^ *\([A-Z][A-Z0-9_]*\): '\([A-Z][A-Z0-9_]*\)',\{0,1\}\$/\1 \2/p" > "$WS/renamed-settings"
{
  sed -n '/EnvSchema = /,/meta(/p' "$ENVDTO" | grep -oE '^[[:space:]]+[A-Z][A-Z0-9_]+:' | tr -d ' :'
  grep -rhoE 'process\.env\.[A-Z][A-Z0-9_]+' --include='*.js' "$O/app/server/dist" | sed 's/^process\.env\.//'
  grep -ohE '\$\{?[A-Z][A-Z0-9_]+' "$O/app/server/bin/start.sh" "$O/app/server/bin/get-cpus.sh" | tr -d '${'
  grep -oE 'read_file_and_export "[A-Z0-9_]+"' "$O/app/server/bin/start.sh" | cut -d'"' -f2
  # Immich 4.0: every saved setting can be given as IMMICH_CONFIG_<PATH> (Immich checks those
  # names itself at startup), and a few older names still work as deprecated aliases.
  if grep -q "^export const CONFIG_ENV_PREFIX = 'IMMICH_CONFIG_';" "$O/app/server/dist/constants.js"; then
    echo 'IMMICH_CONFIG_*'
  fi
  cut -d' ' -f1 "$WS/renamed-settings"
} | sort -u > "$ST/usr/share/immich/known-settings"
if grep -qx 'IMMICH_CONFIG_\*' "$ST/usr/share/immich/known-settings" && [ ! -s "$WS/renamed-settings" ]; then
  die "no deprecated setting names found in server/dist/constants.js; its format changed? (check-settings depends on it)"
fi
[ -s "$WS/renamed-settings" ] && install -m 0644 "$WS/renamed-settings" "$ST/usr/share/immich/renamed-settings"
nknown=$(grep -cE '^(IMMICH|DB|REDIS)_' "$ST/usr/share/immich/known-settings")
[ "$nknown" -ge 40 ] || die "only $nknown Immich settings found in $ENVDTO; its format changed? (check-settings depends on it)"
for k in IMMICH_MEDIA_LOCATION IMMICH_HOST IMMICH_PORT DB_HOSTNAME DB_PORT \
         DB_PASSWORD DB_PASSWORD_FILE DB_VECTOR_EXTENSION REDIS_HOSTNAME REDIS_PORT REDIS_DBINDEX; do
  grep -qx "$k" "$ST/usr/share/immich/known-settings" || die "known settings lack $k (check-settings would flag it)"
done
echo "known settings: $nknown Immich names"
install -m 0644 "$KIT/packaging/doc/lintian-overrides" "$ST/usr/share/lintian/overrides/immich"

DOC=$ST/usr/share/doc/immich
install -d -m 0755 "$DOC/ffmpeg" "$DOC/fdk-aac-stripped" "$DOC/image-stack"
subst "$KIT/packaging/doc/copyright.in" > "$DOC/copyright"
subst "$KIT/packaging/doc/README.Debian.in" > "$DOC/README.Debian"
gzip -9n -c "$CHANGELOG" > "$DOC/changelog.Debian.gz"
# Upgrade notes that apt-listchanges shows (Immich 4.0's breaking changes): 4.x packages only.
if [ "${VERSION%%.*}" -ge 4 ]; then subst "$KIT/packaging/doc/NEWS.Debian.in" | gzip -9n > "$DOC/NEWS.Debian.gz"; fi
cp "$DOCS/ffmpeg/"* "$DOC/ffmpeg/"
cp "$DOCS/fdk-aac-stripped/"* "$DOC/fdk-aac-stripped/"
if [ "$HAS_FUTO" = 1 ]; then cp "$DOCS/LICENSE-FUTO-Source-First-1.1" "$DOCS/LICENSE-restic" "$DOC/"; fi
if [ "$HAS_NATIVE_CORE" = 1 ]; then cp "$SRC/native/native_core/NOTICES" "$DOC/native_core-NOTICES"; fi
cp -a "$STACK/prefix/share/licenses/." "$DOC/image-stack/"
cp "$STACK/prefix/REVISIONS" "$DOC/image-stack/REVISIONS"
"$NODE_DIR/bin/node" "$KIT/lib/js-license-inventory.mjs" "$O/app" > "$DOC/third-party-js-licenses.tsv" 2>"$WS/logs/js-licenses-$DEB_VERSION.txt"
tail -1 "$WS/logs/js-licenses-$DEB_VERSION.txt"

# permissions: dirs 0755; executables (ELF programs or #! scripts that were +x) 0755; rest 0644
find "$ST" -type d -exec chmod 0755 {} +
find "$ST" -type f ! -perm -u+x -exec chmod 0644 {} +
find "$ST" -type f -perm -u+x -print0 | while IFS= read -r -d '' f; do
  if [ "$(head -c2 "$f")" = '#!' ] || file -b "$f" | grep -q '^ELF .* executable'; then
    chmod 0755 "$f"
  else
    chmod 0644 "$f"
  fi
done
chmod 0755 "$ST"/DEBIAN/{preinst,postinst,prerm,postrm} "$ST"/usr/libexec/immich/*
# DEBIAN/md5sums: checksums of every shipped file, for dpkg --verify and debsums.
(cd "$ST" && find . -path ./DEBIAN -prune -o -type f -printf '%P\0' | LC_ALL=C sort -z | xargs -0 md5sum) > "$ST/DEBIAN/md5sums"
chmod 0644 "$ST/DEBIAN/md5sums"
broken=$(find -L "$ST" -type l | wc -l); [ "$broken" = 0 ] || die "$broken broken symlinks in staging tree"

# Depends: shared-library dependencies of every ELF object + fixed runtime dependencies
step "Dependencies"
TD=$(mktemp -d); mkdir "$TD/debian"; printf 'Source: immich\n\nPackage: immich\nArchitecture: %s\n' "$DEB_ARCH" > "$TD/debian/control"
mapfile -t ELFS < <(find "$O" -type f -exec file {} + | grep -E ': +ELF' | cut -d: -f1)
SHLIBS=$(cd "$TD" && dpkg-shlibdeps -O -l"$O/runtime/vips/lib" -l"$O/runtime/vips/lib/vips-modules-${LIBVIPS_VERSION%.*}" "${ELFS[@]}" 2>"$WS/logs/shlibdeps-$DEB_VERSION.log" | sed -n 's/^shlibs:Depends=//p') || {
  grep -E 'error:' "$WS/logs/shlibdeps-$DEB_VERSION.log" | head -20 >&2
  die "dpkg-shlibdeps failed (full log: $WS/logs/shlibdeps-$DEB_VERSION.log)"; }
rm -rf "$TD"
[ -n "$SHLIBS" ] || die "dpkg-shlibdeps produced no dependencies"
# Vector extensions: the version ranges Immich accepts (server/src/constants.ts) replace any
# unversioned entry, so apt cannot install a VectorChord/pgvector that Immich would refuse.
# postgresql-17 is named explicitly: postgresql-setup, preinst and db-extensions use its
# cluster and tools directly (not only through the extension packages that depend on it).
# libmimalloc3: Immich's start.sh preloads /usr/lib/<arch>-linux-gnu/libmimalloc.so.3 when it
# exists, as Immich's Docker image does (mimalloc returns freed memory sooner than glibc).
DEPENDS=$(printf '%s, %s, %s, %s, %s, %s' "postgresql-17" "libmimalloc3" "$STATIC_DEPENDS" "$SHLIBS" "$VCHORD_DEPENDS" "$VECTOR_DEPENDS" | tr ',' '\n' \
  | sed 's/^ *//' | grep -vxE 'postgresql-17-(vchord|pgvector)' | sort -u | paste -sd, | sed 's/,/, /g')
echo "vector extensions: VectorChord $VCHORD_RANGE, pgvector $VECTOR_RANGE (from Immich's constants.ts)"
# Installed-Size as dpkg-gencontrol computes it (each file's size rounded up to KiB, 1 KiB per
# directory or symlink). du would count directory blocks, which vary between runs.
INSTALLED_SIZE=$(find "$ST" -path "$ST/DEBIAN" -prune -o \( -type f -printf '%s\n' -o -printf '1\n' \) \
  | awk '{ s += int(($1 + 1023) / 1024) } END { print s }')
export TPL_DEPENDS=$DEPENDS TPL_INSTALLED_SIZE=$INSTALLED_SIZE TPL_DEB_ARCH=$DEB_ARCH
subst "$KIT/packaging/control.in" > "$ST/DEBIAN/control"
grep -E '^(Version|Installed-Size):' "$ST/DEBIAN/control"; echo "Depends: $(echo "$DEPENDS" | tr ',' '\n' | wc -l) packages"

# ----------------------------------------------------------------------------- smoke test
step "Smoke test of the staged tree (mounted at /opt/immich in a private namespace)"
[ -f "$HEIC_SAMPLE" ] || die "sample $HEIC_SAMPLE missing (delete $STACK to rebuild the image stack)"
unshare -rm sh -c 'mount -t tmpfs tmpfs /opt && mkdir -p /opt/immich &&
  mount --bind "$0" /opt/immich && exec "$@"' "$O" \
  bash "$KIT/lib/smoke-test.sh" "$LIBVIPS_VERSION" "$HEIC_SAMPLE" "$HAS_FUTO" "$HAS_SHARP" || die "smoke test failed"

# ----------------------------------------------------------------------------- build
step "Building the package"
DEB=$WS/out/immich_${DEB_VERSION}_${DEB_ARCH}.deb
# The package is written and checked in out/.incoming/ and moved into out/ only after every
# check: an interrupted dpkg-deb leaves a truncated file that still passes "dpkg-deb --info",
# and nothing unchecked must ever sit in out/ where the publish script would take it.
INC=$WS/out/.incoming
rm -rf "$INC"; mkdir -p "$INC"
IDEB=$INC/$(basename "$DEB")
# Reproducible: every timestamp is the changelog entry's date, so rebuilding identical inputs
# (same version and revision) gives a byte-identical file that publishes as "identical".
SOURCE_DATE_EPOCH=$(dpkg-parsechangelog -l "$CHANGELOG" -S Timestamp); export SOURCE_DATE_EPOCH
find "$ST" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
dpkg-deb --root-owner-group -Zxz --build "$ST" "$IDEB" >/dev/null
dpkg-deb --fsys-tarfile "$IDEB" >/dev/null || die "the package just built does not read back completely"
{ echo "immich $DEB_VERSION"; echo "immich_commit $IMMICH_COMMIT"; echo "inputs $FPR"
  for kv in $COMPONENTS; do echo "${kv%%=*} ${kv#*=}"; done
  if [ "$HAS_FUTO" = 1 ]; then
    echo "restic_image $RESTIC_IMAGE:$RESTIC_TAG@$RESTIC_DIGEST"
    echo "restic_proxy_image $RESTIC_PROXY_IMAGE:$RESTIC_PROXY_TAG@$RESTIC_PROXY_DIGEST"
  fi
  echo "base_images $BASE_IMAGES_REV"
  sed 's/^/geodata /' "$GEO/SHA256SUMS"   # not pinned upstream: record what went in
  echo "built $(date -R)"; } > "$IDEB.buildinfo"

if [ "$LINTIAN" = 1 ]; then
  step "Lintian"
  # Info and pedantic tags are shown too; only errors and warnings fail the build.
  rc=0; lintian -I --pedantic --tag-display-limit 0 "$IDEB" > "$IDEB.lintian" 2>&1 || rc=$?
  # 1 = it reported tags (judged below); anything higher without tag lines = Lintian failed.
  if [ "$rc" -gt 1 ] && ! grep -qE '^[EWIPXCO]: ' "$IDEB.lintian"; then
    tail -5 "$IDEB.lintian"; die "Lintian did not run (exit $rc); the package stays in $INC"
  fi
  if grep -qE '^[EW]: ' "$IDEB.lintian"; then
    grep -E '^[EW]: ' "$IDEB.lintian" | awk '{print $1, $3}' | sort | uniq -c
    cp "$IDEB.lintian" "$DEB.lintian"
    rm -rf "$INC"   # so a rejected package cannot be published
    die "Lintian reported errors/warnings (see $DEB.lintian); package removed, state not updated"
  fi
  if grep -qE '^[IP]: ' "$IDEB.lintian"; then
    echo "Lintian: no errors or warnings; info/pedantic:"
    grep -E '^[IP]: ' "$IDEB.lintian" | awk '{print $1, $3}' | sort | uniq -c
  else
    echo "Lintian: clean (-I --pedantic)"
  fi
fi
# Every check passed: into out/, the package last (its .sha256 is what publish compares).
(cd "$INC" && sha256sum "$(basename "$IDEB")") > "$IDEB.sha256"
# Provenance manifest. The kit commit is "<commit>+dirty" when uncommitted changes went into
# the build, and empty when the kit is not a git checkout.
KIT_COMMIT=""
if command -v git >/dev/null && git -C "$KIT" -c safe.directory="$KIT" rev-parse HEAD >/dev/null 2>&1; then
  KIT_COMMIT=$(git -C "$KIT" -c safe.directory="$KIT" rev-parse HEAD)
  # untracked files too: one in packaging/ or lib/ goes into the build (ignored ones do not count)
  [ -z "$(git -C "$KIT" -c safe.directory="$KIT" status --porcelain)" ] || KIT_COMMIT+="+dirty"
fi
PROV_DEB=$(basename "$IDEB") PROV_DEB_SHA256=$(cut -d' ' -f1 "$IDEB.sha256") PROV_DEB_VERSION=$DEB_VERSION \
PROV_DEB_ARCH=$DEB_ARCH PROV_DIST=$DIST PROV_SOURCE_DATE_EPOCH=$SOURCE_DATE_EPOCH PROV_VERSION=$VERSION \
PROV_COMMIT=$IMMICH_COMMIT PROV_BASE_IMAGES_REV=$BASE_IMAGES_REV PROV_COMPONENTS=$COMPONENTS \
PROV_KIT_COMMIT=$KIT_COMMIT PROV_FPR=$FPR PROV_BUILDINFO=$IDEB.buildinfo \
  py "$KIT/lib/provenance.py" > "$IDEB.provenance.json" || die "could not write the provenance manifest"
for f in "$IDEB".*; do mv -f "$f" "$WS/out/"; done
mv -f "$IDEB" "$DEB"
rmdir "$INC"
cat "$DEB.sha256"

# ----------------------------------------------------------------------------- state
cp "$CHANGELOG" "$STATE/changelog"; rm -f "$CHANGELOG"
echo "$COMPONENTS" > "$STATE/components"
printf 'LAST_UPSTREAM=%s\nLAST_REVISION=%s\nLAST_FPR=%s\n' "$VERSION" "$REVISION" "$FPR" > "$STATE/last.env"
# The staging tree is only needed until the package is built and checked (~1 GB).
rm -rf "$ST"
# shellcheck source=lib/prune.sh
. "$KIT/lib/prune.sh"
record_uses
if [ "$PRUNE" -gt 0 ]; then
  step "Pruning to the $PRUNE newest versions"
  prune_workspace "$PRUNE"
fi
step "Done: $DEB"
