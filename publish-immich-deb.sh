#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Add .deb files to the local APT repository, then rebuild, sign and publish its indexes.
#
#   publish-immich-deb.sh [options] [file.deb ...]
#
# With no .deb arguments it only regenerates and re-signs the indexes.
#
# Options (defaults in config.env / below):
#   --repo DIR        repository root            (default /srv/apt/immich)
#   --dist NAME       distribution               (default: DIST in config.env, else this machine's release)
#   --component NAME  component                  (default main)
#   --arches LIST     architectures to index     (default "amd64 arm64")
#   --key FPR         signing key fingerprint    (default $REPO_KEY in config.env)
#   --replace         allow replacing a pool file that has the same name but different content
#   --prune-pool N    keep only the N newest versions of each package and architecture in the
#                     pool (N >= 2, so the previous version stays available for a rollback);
#                     removed files are deleted only after the new indexes are published
#   --keyring FILE    apt keyring of this repository (default /etc/apt/keyrings/immich-archive-keyring.gpg)
#   --unchecked       also accept a .deb without its .sha256 file. build-immich-deb.sh writes
#                     that file only after its checks passed (smoke test, and Lintian unless
#                     built with --no-lintian), so by default only packages that passed them
#                     (copied together with that file) are published
#
#   --init            set up the repository first (idempotent):
#                       - create the pool/ and dists/ layout
#                       - use the key REPO_KEY from config.env, or generate a passphrase-less
#                         signing key and record its fingerprint in config.env
#                       - install the public key as --keyring on this machine (refuses if a
#                         different key is already there)
#                       - put the public key and an immich.sources file in the repository
#                         root, for clients to download
#   --url URL         repository URL written into immich.sources (default http://<hostname>/<repo dir name>)
#   --key-name NAME   user ID for a generated key (default "Immich Debian Repository")
#   --mirror          (also implied by --init) copy the packages in MIRROR_PACKAGES from
#                     MIRROR_URL into this repository, verified against MIRROR_KEY_FPR.
#                     immich depends on postgresql-17-vchord, which Debian does not ship;
#                     mirroring it lets clients install from this repository alone.
#
# Missing tools (dpkg-dev, apt-utils, gpg, gpg-agent, gpgv, curl, python3) are installed
# with apt-get first.
#
# Safety: nothing under the repository changes unless every .deb is valid (reads back
# completely, architecture indexed, matching the .sha256 file its passing build wrote) and the
# new Release file has been signed and verified against apt's keyring for this repository.
# Only one publish runs at a time per repository. A warning is printed when the signing key
# (or the subkey that signs) expires within 180 days.
set -euo pipefail

KIT=$(cd "$(dirname "$0")" && pwd)
for arg in "$@"; do
  case $arg in -h|--help) awk 'NR > 2 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit 0 ;; esac
done
[ -f "$KIT/config.env" ] || { echo "missing $KIT/config.env: copy config.env.example to config.env and edit it" >&2; exit 2; }
# shellcheck source=config.env.example
. "$KIT/config.env"

REPO=/srv/apt/immich; DIST=${DIST:-}; [ -n "$DIST" ] || DIST=$(. /etc/os-release && echo "${VERSION_CODENAME:-}"); COMPONENT=main; ARCHES="amd64 arm64"
KEY_ID=${REPO_KEY:-}; APT_KEYRING=${APT_KEYRING:-/etc/apt/keyrings/immich-archive-keyring.gpg}
REPLACE=0; UNCHECKED=0; DEBS=(); MIRRORED=(); MIRROR_STATE=(); INIT=0; MIRROR=0; URL=""; KEY_NAME="Immich Debian Repository"; PRUNE_POOL=0
while [ $# -gt 0 ]; do
  case $1 in
    --repo) REPO=$2; shift 2 ;;
    --dist) DIST=$2; shift 2 ;;
    --component) COMPONENT=$2; shift 2 ;;
    --arches) ARCHES=$2; shift 2 ;;
    --key) KEY_ID=$2; shift 2 ;;
    --replace) REPLACE=1; shift ;;
    --unchecked) UNCHECKED=1; shift ;;
    --prune-pool) PRUNE_POOL=$2; shift 2 ;;
    --keyring) APT_KEYRING=$2; shift 2 ;;
    --init) INIT=1; MIRROR=1; shift ;;
    --mirror) MIRROR=1; shift ;;
    --url) URL=${2%/}; shift 2 ;;
    --key-name) KEY_NAME=$2; shift 2 ;;
    -h|--help) awk 'NR > 2 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    -*) echo "unknown option $1" >&2; exit 2 ;;
    *) DEBS+=("$(readlink -f "$1")"); shift ;;
  esac
done
die() { echo "ERROR: $*" >&2; exit 1; }
# Install a file into the repository atomically (a client never reads a half-written file).
put() { sudo install -o root -g root -m 0644 "$1" "$2.new" && stage partial-file && sudo mv -f "$2.new" "$2"; }
# Test hook (tests/publish-test.sh): IMMICH_DEB_PUBLISH_STOP_AFTER=<stage> makes the publish
# stop there, as a crash or power loss would, to check that clients still see a complete
# repository and that the next publish finishes the job.
stage() {
  [ "${IMMICH_DEB_PUBLISH_STOP_AFTER:-}" = "$1" ] || return 0
  echo "STOPPED after stage '$1' (IMMICH_DEB_PUBLISH_STOP_AFTER)" >&2; exit 99
}
# Names that become directories under the repository (written as root) must each be one plain
# path component: no '/', no '..', nothing that could reach outside it.
one_component() {
  [[ $2 =~ ^[A-Za-z0-9][A-Za-z0-9.+_~-]*$ ]] \
    || die "$1 '$2' is not a plain name (letters, digits and . + _ ~ - only, starting with a letter or digit)"
}
one_component "distribution (--dist / DIST)" "$DIST"
one_component "component (--component)" "$COMPONENT"
[ -n "${ARCHES// /}" ] || die "no architectures (--arches)"
for a in $ARCHES ${MIRROR_ARCHES:-}; do one_component "architecture" "$a"; done
[ -z "${MIRROR_SUITE:-}" ] || one_component "MIRROR_SUITE" "$MIRROR_SUITE"
[[ $PRUNE_POOL =~ ^[0-9]+$ ]] && { [ "$PRUNE_POOL" = 0 ] || [ "$PRUNE_POOL" -ge 2 ]; } \
  || die "--prune-pool takes a number of at least 2 (the previous version must stay for rollbacks)"
REPO=$(realpath -m "$REPO")
# One publish at a time per repository, from any copy of the kit or any user (two would
# interleave their index and pool updates). The lock lives in the repository root, which
# only root can write to: not in a shared, world-writable directory such as /run/lock,
# where another user could put a link in its place.
[ "$INIT" = 1 ] || [ -d "$REPO" ] || die "$REPO does not look like a repository root (run with --init to create one)"
[ -d "$REPO" ] || sudo install -d -m 0755 "$REPO"
[ ! -L "$REPO" ] && [ "$(stat -c %u "$REPO")" = 0 ] && (( (8#$(stat -c %a "$REPO") & 8#022) == 0 )) \
  || die "$REPO must be a directory owned by root that only root can write to"
LOCK=$REPO/.publish.lock
[ ! -L "$LOCK" ] || die "$LOCK is a symbolic link"   # also a dangling one: checked before creating
[ -e "$LOCK" ] || sudo install -o root -g root -m 0644 /dev/null "$LOCK"
[ -f "$LOCK" ] && [ ! -L "$LOCK" ] || die "$LOCK is not a regular file"
exec 8<"$LOCK" || die "cannot open the publish lock $LOCK"
flock -n 8 || die "another publish to $REPO is running"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT

# ---------------------------------------------------------------- prerequisites
declare -A PROVIDES=([dpkg-scanpackages]=dpkg-dev [apt-ftparchive]=apt-utils [gpg]=gpg
  [gpg-agent]=gpg-agent [gpgv]=gpgv [curl]=curl [python3]=python3)
missing=()
for cmd in "${!PROVIDES[@]}"; do
  command -v "$cmd" >/dev/null 2>&1 || [ -x "/usr/bin/$cmd" ] || missing+=("${PROVIDES[$cmd]}")
done
if [ ${#missing[@]} -gt 0 ]; then
  echo "installing missing tools: ${missing[*]}"
  sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing[@]}" \
    || die "could not install ${missing[*]} (stale package lists? run: sudo apt-get update)"
fi

# ---------------------------------------------------------------- mirrored dependencies
if [ "$MIRROR" = 1 ] && [ -n "${MIRROR_PACKAGES:-}" ]; then
  : "${MIRROR_URL:?set MIRROR_URL in config.env}" "${MIRROR_KEY_URL:?set MIRROR_KEY_URL}" "${MIRROR_KEY_FPR:?set MIRROR_KEY_FPR}"
  echo "=== mirroring ${MIRROR_PACKAGES} from $MIRROR_URL"
  curl -fsSL --retry 3 -m 120 -o "$WORK/mirror-key" "$MIRROR_KEY_URL"
  # Trust only the pinned key: the downloaded file may hold other keys too, and every key in
  # the keyring handed to gpgv would be accepted.
  mkdir -m 0700 "$WORK/mirror-gnupg"
  gpg --homedir "$WORK/mirror-gnupg" --batch --quiet --import "$WORK/mirror-key" 2>/dev/null || true
  gpg --homedir "$WORK/mirror-gnupg" --batch --export "$MIRROR_KEY_FPR" > "$WORK/mirror-keyring.gpg"
  gpg --batch --show-keys --with-colons "$WORK/mirror-keyring.gpg" 2>/dev/null | grep -q "^fpr:.*:$MIRROR_KEY_FPR:" \
    || die "the key at $MIRROR_KEY_URL is not $MIRROR_KEY_FPR (pinned in config.env); refusing to mirror"
  [ "$(gpg --batch --show-keys --with-colons "$WORK/mirror-keyring.gpg" 2>/dev/null | grep -c '^pub:')" = 1 ] \
    || die "could not isolate the pinned key $MIRROR_KEY_FPR"
  read -r -a specs <<<"$MIRROR_PACKAGES"
  # The date of the last mirrored index per architecture, kept in the repository (refuses an
  # older, replayed index); updated after a successful publish.
  MIRROR_STATE=()
  for arch in ${MIRROR_ARCHES:-amd64 arm64}; do
    state=$REPO/.mirror-state/$arch
    if [ -f "$state" ]; then cp "$state" "$WORK/mirror-date-$arch"; fi
    got=$(python3 -I "$KIT/lib/mirror.py" --url "$MIRROR_URL" --suite "${MIRROR_SUITE:-$DIST}" \
          --arch "$arch" --keyring "$WORK/mirror-keyring.gpg" --out "$WORK/mirror" \
          --date-file "$WORK/mirror-date-$arch" "${specs[@]}") \
      || die "mirroring from $MIRROR_URL failed"
    MIRROR_STATE+=("$arch")
    while IFS= read -r f; do DEBS+=("$f"); MIRRORED+=("$f"); echo "verified: $(basename "$f")"; done <<<"$got"
  done
fi

# ---------------------------------------------------------------- --init
if [ "$INIT" = 1 ]; then
  echo "=== initialising repository $REPO ($DIST/$COMPONENT: $ARCHES)"
  sudo install -d -m 0755 "$REPO/pool/$COMPONENT"
  for arch in $ARCHES; do sudo install -d -m 0755 "$REPO/dists/$DIST/$COMPONENT/binary-$arch"; done

  if [ -n "$KEY_ID" ] && gpg --batch --list-secret-keys "$KEY_ID" >/dev/null 2>&1; then
    echo "signing key: existing $KEY_ID"
  elif [ -n "$KEY_ID" ]; then
    die "REPO_KEY=$KEY_ID is set but its secret key is not in this user's GPG keyring.
  Import it, or remove REPO_KEY from config.env to generate a new key."
  else
    uid="$KEY_NAME ($(date +%F))"
    gpg --batch --pinentry-mode loopback --passphrase '' --quick-generate-key "$uid" rsa4096 sign 5y 2>/dev/null
    KEY_ID=$(gpg --batch --with-colons --list-secret-keys "=$uid" | awk -F: '/^fpr/{print $10; exit}')
    [[ $KEY_ID =~ ^[0-9A-F]{40}$ ]] || die "key generation failed"
    if grep -q '^REPO_KEY=' "$KIT/config.env"; then
      sed -i "s/^REPO_KEY=.*/REPO_KEY=$KEY_ID/" "$KIT/config.env"
    else
      printf '\n# Repository signing key (written by publish-immich-deb.sh --init)\nREPO_KEY=%s\n' "$KEY_ID" >> "$KIT/config.env"
    fi
    echo "signing key: generated $KEY_ID \"$uid\" (no passphrase, expires in 5 years); saved as REPO_KEY in config.env"
  fi

  gpg --batch --export "$KEY_ID" > "$WORK/keyring.gpg"
  if [ -f "$APT_KEYRING" ]; then
    gpg --batch --show-keys --with-colons "$APT_KEYRING" 2>/dev/null | grep -q "^fpr:.*:$KEY_ID:" \
      || die "$APT_KEYRING already exists and does not contain $KEY_ID; it may be another repository's key.
  Choose a different file with --keyring, or remove it yourself if it is stale."
    if cmp -s "$WORK/keyring.gpg" "$APT_KEYRING"; then
      echo "apt keyring: $APT_KEYRING already trusts $KEY_ID"
    elif [ "$(gpg --batch --show-keys --with-colons "$APT_KEYRING" 2>/dev/null | grep -c '^pub:')" = 1 ]; then
      # Same key, changed since it was installed (an extended expiry, new subkey or user ID):
      # apt judges expiry by this copy, so it must be the current one.
      sudo install -m 0644 "$WORK/keyring.gpg" "$APT_KEYRING.new" && sudo mv -f "$APT_KEYRING.new" "$APT_KEYRING"
      echo "apt keyring: refreshed $APT_KEYRING (the key $KEY_ID changed, e.g. a new expiry date);"
      echo "  give clients the new copy too (README: \"Signing key\")"
    else
      echo "WARNING: $APT_KEYRING holds $KEY_ID among other keys and differs from the current key; not changed" >&2
    fi
  else
    sudo install -D -m 0644 "$WORK/keyring.gpg" "$APT_KEYRING"
    echo "apt keyring: installed $APT_KEYRING"
  fi

  # Re-running --init without --url keeps the URL clients were already given.
  [ -n "$URL" ] || URL=$(sed -n 's/^URIs: *//p' "$REPO/immich.sources" 2>/dev/null | head -1)
  [ -n "$URL" ] || URL="http://$(hostname -f 2>/dev/null || hostname)/$(basename "$REPO")"
  KEYFILE=$(basename "$APT_KEYRING")
  printf 'Types: deb\nURIs: %s\nSuites: %s\nComponents: %s\nSigned-By: %s\n' \
    "$URL" "$DIST" "$COMPONENT" "$APT_KEYRING" > "$WORK/immich.sources"
  echo "client files (published below with the indexes): $REPO/$KEYFILE and $REPO/immich.sources (URIs: $URL)"
fi

[ -n "$KEY_ID" ] || die "no signing key: set REPO_KEY in config.env, pass --key, or run with --init"
[ -d "$REPO/pool" ] && [ -d "$REPO/dists" ] || die "$REPO does not look like a repository root (run with --init to create one)"
[ -f "$APT_KEYRING" ] || die "apt keyring $APT_KEYRING not found (run with --init to install it)"
gpg --batch --list-secret-keys "$KEY_ID" >/dev/null 2>&1 || die "secret key $KEY_ID not in this user's keyring"
# Key expiry: an expired key cannot sign, and clients reject it (README: "Signing key").
# gpg signs with the newest valid signing-capable key (primary or subkey), and nothing
# outlives the primary key, so the effective date is min(primary, newest signing key).
expires=$(gpg --batch --with-colons --list-keys "$KEY_ID" | awk -F: '
  $1 == "pub" && !seen { seen = 1; primary = ($7 == "" ? "never" : $7) }
  ($1 == "pub" || $1 == "sub") && $12 ~ /s/ && $2 !~ /[erd]/ {
    n++; if ($7 == "") never = 1; else if ($7 > best) best = $7 }
  END {
    if (!n) { print "none"; exit }
    e = never ? "never" : best
    if (primary != "never" && (e == "never" || primary < e)) e = primary
    print (e == "never" ? "" : e) }')
[ "$expires" != none ] || die "signing key $KEY_ID has no usable signing key (expired or revoked?); extend it (README: \"Signing key\")"
if [ -n "$expires" ]; then
  days=$(( (expires - $(date +%s)) / 86400 ))
  [ "$days" -gt 0 ] || die "signing key $KEY_ID has expired; extend it (README: \"Signing key\")"
  [ "$days" -gt 180 ] || echo "WARNING: signing key $KEY_ID expires in $days days ($(date -d "@$expires" +%F)); extend it and give clients the new public key (README: \"Signing key\")" >&2
fi

# ---------------------------------------------------------------- validate packages
ADD=()
for deb in "${DEBS[@]}"; do
  [ -f "$deb" ] || die "$deb: not found"
  dpkg-deb --info "$deb" >/dev/null || die "$deb: not a valid .deb"
  # --info reads only the start of the file: a truncated package (interrupted build or copy)
  # passes it. Reading the whole data archive does not.
  dpkg-deb --fsys-tarfile "$deb" >/dev/null 2>&1 || die "$deb is truncated or damaged (its contents do not read back)"
  pkg=$(dpkg-deb -f "$deb" Package); ver=$(dpkg-deb -f "$deb" Version); arch=$(dpkg-deb -f "$deb" Architecture)
  # (they name the file in the pool: Debian's syntax for them has no '/')
  [[ $pkg =~ ^[a-z0-9][a-z0-9.+-]+$ ]] || die "$deb: invalid package name '$pkg'"
  [[ $ver =~ ^([0-9]+:)?[A-Za-z0-9][A-Za-z0-9.+~-]*$ ]] || die "$deb: invalid version '$ver'"
  [ "$arch" = all ] || [[ " $ARCHES " == *" $arch "* ]] \
    || die "$deb: architecture $arch is not indexed by this repository (--arches \"$ARCHES\")"
  # The build writes <deb>.sha256 only once every check passed: a package without it never
  # passed them (left in out/.incoming by a failed build, or copied without it). Mirrored
  # packages have no .sha256: mirror.py verified them against the pinned key's signed index.
  mirrored=0
  for m in "${MIRRORED[@]}"; do [ "$m" = "$deb" ] && mirrored=1; done
  if [ "$mirrored" = 1 ]; then
    :
  elif [ -f "$deb.sha256" ]; then
    [ "$(cut -d' ' -f1 "$deb.sha256")" = "$(sha256sum < "$deb" | cut -d' ' -f1)" ] \
      || die "$deb does not match $deb.sha256 (incomplete copy?)"
  elif [ "$UNCHECKED" = 1 ]; then
    echo "warning: $deb has no .sha256 file: publishing it unchecked (--unchecked)" >&2
  else
    die "$deb has no $(basename "$deb").sha256 next to it. build-immich-deb.sh writes that file
  only after its checks passed (smoke test, Lintian unless --no-lintian), so this package has
  not passed them (out/.incoming holds the packages of failed builds) or was copied without
  it: copy the .sha256 along, or pass --unchecked to publish it anyway."
  fi
  name=${pkg}_${ver#*:}_$arch.deb
  [ "$(basename "$deb")" = "$name" ] || echo "note: $(basename "$deb") will be stored as $name"
  pooldir=pool/$COMPONENT/${pkg:0:1}
  target=$REPO/$pooldir/$name
  if [ -f "$target" ]; then
    if cmp -s "$deb" "$target"; then
      echo "already in pool (identical): $name"; continue
    fi
    [ "$REPLACE" = 1 ] || die "$name is already in the pool with different content.
  Bump the Debian revision (build-immich-deb.sh --revision N), or pass --replace if no client
  has installed the old file yet (apt rejects a changed file under an unchanged version)."
    echo "replacing in pool: $name"
  else
    echo "adding to pool: $name"
  fi
  ADD+=("$deb|$pooldir|$name")
done

# ---------------------------------------------------------------- --prune-pool
REMOVE=()
if [ "$PRUNE_POOL" -gt 0 ]; then
  {
    ( cd "$REPO" && find pool -type f -name '*.deb' ) | while read -r f; do
      printf '%s|%s|%s|%s|0\n' "$f" "$(dpkg-deb -f "$REPO/$f" Package)" "$(dpkg-deb -f "$REPO/$f" Version)" \
        "$(dpkg-deb -f "$REPO/$f" Architecture)"
    done
    for entry in "${ADD[@]}"; do
      IFS='|' read -r deb pooldir name <<<"$entry"
      printf '%s|%s|%s|%s|1\n' "$pooldir/$name" "$(dpkg-deb -f "$deb" Package)" "$(dpkg-deb -f "$deb" Version)" \
        "$(dpkg-deb -f "$deb" Architecture)"
    done
  } > "$WORK/pool-list"
  # newest N per package and architecture stay; files added by this run always stay
  mapfile -t REMOVE < <(python3 -I - "$PRUNE_POOL" "$WORK/pool-list" <<'PYEOF'
import functools, subprocess, sys
keep = int(sys.argv[1]); groups = {}
for line in open(sys.argv[2]):
    rel, pkg, ver, arch, new = line.rstrip("\n").split("|")
    groups.setdefault((pkg, arch), {})[rel] = (ver, new == "1")
def cmp(a, b):
    if a == b: return 0
    return -1 if subprocess.run(["dpkg", "--compare-versions", a, "lt", b]).returncode == 0 else 1
for files in groups.values():
    versions = sorted({v for v, _ in files.values()}, key=functools.cmp_to_key(cmp), reverse=True)
    for rel, (ver, new) in sorted(files.items()):
        if ver not in versions[:keep] and not new:
            print(rel)
PYEOF
  )
  for f in "${REMOVE[@]}"; do echo "pruning from pool: $f"; done
  [ ${#REMOVE[@]} -gt 0 ] || echo "pool: nothing to prune (keeping $PRUNE_POOL versions)"
fi

# ---------------------------------------------------------------- build indexes off-line
D=$WORK/dists/$DIST
mkdir -p "$WORK/pool-view/pool/$COMPONENT"   # exists even for an empty repository
# index the pool as it will look after adding the new packages
for entry in "${ADD[@]}"; do
  IFS='|' read -r deb pooldir name <<<"$entry"
  mkdir -p "$WORK/pool-view/$pooldir"; ln -sf "$deb" "$WORK/pool-view/$pooldir/$name"
done
printf '%s\n' "${REMOVE[@]}" > "$WORK/remove-list"
( cd "$REPO" && find pool -type f -name '*.deb' ) | while read -r f; do
  grep -qxF "$f" "$WORK/remove-list" && continue
  [ -e "$WORK/pool-view/$f" ] || { mkdir -p "$WORK/pool-view/$(dirname "$f")"; ln -s "$REPO/$f" "$WORK/pool-view/$f"; }
done
for arch in $ARCHES; do
  mkdir -p "$D/$COMPONENT/binary-$arch"
  ( cd "$WORK/pool-view" && dpkg-scanpackages --multiversion --arch "$arch" pool/"$COMPONENT" /dev/null 2>/dev/null ) \
    > "$D/$COMPONENT/binary-$arch/Packages"
  gzip -9nc "$D/$COMPONENT/binary-$arch/Packages" > "$D/$COMPONENT/binary-$arch/Packages.gz"
  printf '%-6s %s\n' "$arch" "$(awk '/^Package:/{p=$2} /^Version:/{print p"="$2}' "$D/$COMPONENT/binary-$arch/Packages" | paste -sd' ')"
done
# The newest version of every package must find each package of this repository it depends
# on or recommends in a version that satisfies it: immich's VectorChord range (mirrored) must
# still be met after mirroring a newer VectorChord, or after --prune-pool.
for arch in $ARCHES; do
  python3 -I - "$D/$COMPONENT/binary-$arch/Packages" "$arch" <<'PYEOF' || die "refusing to publish (see above)"
import functools, re, subprocess, sys
text = open(sys.argv[1]).read()
pkgs = {}
for block in text.split("\n\n"):
    f = dict(re.findall(r"^([A-Za-z-]+): *(.*)$", block, re.M))
    if "Package" in f:
        pkgs.setdefault(f["Package"], []).append(f)
def dpkg(a, op, b):
    return subprocess.run(["dpkg", "--compare-versions", a, op, b]).returncode == 0
def newest(lst):
    return max(lst, key=functools.cmp_to_key(
        lambda x, y: 0 if x["Version"] == y["Version"] else (-1 if dpkg(x["Version"], "lt", y["Version"]) else 1)))
OPS = {">=": "ge", "<=": "le", ">>": "gt", "<<": "lt", "=": "eq"}
bad = False
for name, versions in sorted(pkgs.items()):
    top = newest(versions)
    for field in ("Depends", "Recommends"):
        # Plain clauses on the same package ("foo (>= 1), foo (<< 2)") must be met by one
        # version together, so they are collected per package and checked at the end.
        plain = {}
        for clause in top.get(field, "").split(","):
            # "a | b": either alternative is enough. An alternative from outside this
            # repository (e.g. Debian's) cannot be judged here, so it counts as available.
            alts = []
            for alt in clause.split("|"):
                m = re.fullmatch(r"\s*([a-z0-9.+-]+)(?::\S+)?\s*(?:\((\S+)\s+(\S+)\))?\s*", alt)
                if not m or m.group(1) == name:
                    alts = None; break
                alts.append(m.groups())
            if not alts or any(dep not in pkgs for dep, _, _ in alts):
                continue
            if len(alts) == 1:
                plain.setdefault(alts[0][0], []).append(alts[0][1:])
                continue
            if any(any(op is None or dpkg(p["Version"], OPS[op], v) for p in pkgs[dep]) for dep, op, v in alts):
                continue
            bad = True
            want = " | ".join(f"{dep}" + (f" ({op} {v})" if op else "") for dep, op, v in alts)
            have = "; ".join(f"{dep} " + ", ".join(sorted(p["Version"] for p in pkgs[dep])) for dep, _, _ in alts)
            print(f"ERROR: {sys.argv[2]}: {name} {top['Version']} {field.lower()} {want}, "
                  f"but this repository would only have {have}. Publish a matching package "
                  f"too (MIRROR_PACKAGES pattern, or a larger --prune-pool).", file=sys.stderr)
        for dep, cons in sorted(plain.items()):
            if any(all(op is None or dpkg(p["Version"], OPS[op], v) for op, v in cons) for p in pkgs[dep]):
                continue
            bad = True
            want = ", ".join(f"{dep}" + (f" ({op} {v})" if op else "") for op, v in cons)
            have = ", ".join(sorted(p["Version"] for p in pkgs[dep]))
            print(f"ERROR: {sys.argv[2]}: {name} {top['Version']} {field.lower()} {want}, "
                  f"but no version of {dep} this repository would have ({have}) satisfies all of it. "
                  f"Keep a matching version (MIRROR_PACKAGES pattern, or a larger --prune-pool).", file=sys.stderr)
sys.exit(1 if bad else 0)
PYEOF
done
apt-ftparchive \
  -o APT::FTPArchive::Release::Origin="Immich" \
  -o APT::FTPArchive::Release::Label="Immich Debian Repository" \
  -o APT::FTPArchive::Release::Suite="$DIST" \
  -o APT::FTPArchive::Release::Codename="$DIST" \
  -o APT::FTPArchive::Release::Architectures="$ARCHES" \
  -o APT::FTPArchive::Release::Components="$COMPONENT" \
  -o APT::FTPArchive::Release::Description="Immich packages for Debian" \
  -o APT::FTPArchive::Release::Acquire-By-Hash=yes \
  release "$D" > "$WORK/Release"
mv "$WORK/Release" "$D/Release"
gpg --batch --yes --local-user "$KEY_ID" --clearsign --output "$D/InRelease" "$D/Release"
gpg --batch --yes --local-user "$KEY_ID" --armor --detach-sign --output "$D/Release.gpg" "$D/Release"
gpgv --keyring "$APT_KEYRING" "$D/InRelease" 2>&1 | grep -E "Good signature" \
  || die "InRelease does not verify against $APT_KEYRING (is $KEY_ID the key apt trusts?)"
gpgv --keyring "$APT_KEYRING" "$D/Release.gpg" "$D/Release" >/dev/null 2>&1 || die "Release.gpg does not verify"

# ---------------------------------------------------------------- publish
# Temporary files of an interrupted earlier publish (put() writes <file>.new, then renames).
sudo find "$REPO/pool" "$REPO/dists" -type f -name '*.new' -delete
for entry in "${ADD[@]}"; do
  IFS='|' read -r deb pooldir name <<<"$entry"
  sudo install -d -o root -g root -m 0755 "$REPO/$pooldir"
  put "$deb" "$REPO/$pooldir/$name"
  cmp -s "$deb" "$REPO/$pooldir/$name" || die "copy of $name into the pool failed"
done
stage pool
# Indexes first, each also under by-hash/SHA256/<sum> and by-hash/SHA512/<sum> (Acquire-By-Hash;
# Release lists both and apt asks for the strongest, SHA512): a client that already
# fetched the old InRelease keeps finding the old indexes by hash, one that fetches the new
# InRelease finds the new ones, so nobody sees a mix while files are being replaced.
for arch in $ARCHES; do
  dst=$REPO/dists/$DIST/$COMPONENT/binary-$arch
  for h in SHA256 SHA512; do
    sudo install -d -o root -g root -m 0755 "$dst/by-hash/$h"
    for f in Packages Packages.gz; do
      sum=$("${h,,}sum" "$D/$COMPONENT/binary-$arch/$f" | cut -d' ' -f1)
      put "$D/$COMPONENT/binary-$arch/$f" "$dst/by-hash/$h/$sum"
    done
  done
  stage by-hash
  for f in Packages Packages.gz; do put "$D/$COMPONENT/binary-$arch/$f" "$dst/$f"; done
done
stage indexes
# The signed Release files last: from this moment clients see the new state.
# InRelease (what apt reads first) goes last of the three.
for f in Release Release.gpg InRelease; do put "$D/$f" "$REPO/dists/$DIST/$f"; stage "$f"; done

# Client files from --init: only now, so a failed run leaves the old ones in place.
if [ "$INIT" = 1 ]; then
  put "$WORK/keyring.gpg" "$REPO/$KEYFILE"
  put "$WORK/immich.sources" "$REPO/immich.sources"
fi

for arch in "${MIRROR_STATE[@]}"; do
  sudo install -d -o root -g root -m 0755 "$REPO/.mirror-state"
  put "$WORK/mirror-date-$arch" "$REPO/.mirror-state/$arch"
done

# Pruned packages go only now that no published index refers to them.
for f in "${REMOVE[@]}"; do sudo rm -f "$REPO/$f"; done
stage "done"

# Keep the by-hash files of the newest few index generations (old clients may still need them).
for arch in $ARCHES; do for h in SHA256 SHA512; do
  bh=$REPO/dists/$DIST/$COMPONENT/binary-$arch/by-hash/$h
  [ -d "$bh" ] || continue
  find "$bh" -maxdepth 1 -type f -printf '%T@ %p\n' | sort -rn | tail -n +7 | cut -d' ' -f2- \
    | while read -r old; do sudo find "$old" -maxdepth 0 -type f -delete; done
done; done
echo "Published $REPO ($DIST/$COMPONENT), signed by $KEY_ID."
if [ "$INIT" = 1 ]; then
  if [[ $URL == file://* ]]; then
    # Only this machine can use a file:// repository, and it already trusts the key.
    cat <<EOM

Repository ready (local file:// repository: no web server needed). To install on this machine:
  sudo cp $REPO/immich.sources /etc/apt/sources.list.d/
  sudo apt update && sudo apt install immich
For other machines, serve $(dirname "$REPO") over HTTP and run --init again with an http:// --url.
EOM
    exit 0
  fi
  echo; echo "Repository ready. Serve $(dirname "$REPO") over HTTP so that $URL/ is this directory"
  echo "(nginx example: \"location /$(basename "$REPO")/ { alias $REPO/; }\")."
  cat <<EOM

On each client:
  sudo install -d /etc/apt/keyrings
  curl -fsSL $URL/$KEYFILE | sudo tee $APT_KEYRING >/dev/null
  echo "$(sha256sum < "$REPO/$KEYFILE" | cut -d' ' -f1)  $APT_KEYRING" | sha256sum -c || sudo rm $APT_KEYRING
  curl -fsSL $URL/immich.sources | sudo tee /etc/apt/sources.list.d/immich.sources >/dev/null
  sudo apt update && sudo apt install immich
EOM
fi
