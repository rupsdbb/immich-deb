# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Workspace bookkeeping for build-immich-deb.sh --prune (sourced by the build script).
# Kept out of the build script so that changing it does not change the package's input
# fingerprint: nothing here affects what goes into the package.

# Everything this version's package was built from: state/uses-<version>.
record_uses() {
  dl() { echo "$WS/cache/dl/$2-$(basename "${1%%\?*}")"; }
  { printf '%s\n' "$SRC" "$BI" "$APPB" "$NODE_DIR" "$WS/tools/pnpm-$PNPM_VERSION" "$WS/tools/extism-$EXTISM_VERSION" \
      "$WS/tools/extism-js-$EXTISM_JS_VERSION" "$WS/tools/binaryen-$BINARYEN_VERSION" "$WS/tools/bin-$VERSION" \
      "$FFDIR" "$RSDIR" "$STACK" "$SHARPB" "$GEO" "$DOCS"
    dl "$NODE_URL" "$NODE_SHA256"; dl "$PNPM_URL" "$PNPM_SHA256"; dl "$EXTISM_URL" "$EXTISM_SHA256"
    dl "$EXTISM_JS_URL" "$EXTISM_JS_SHA256"; dl "$BINARYEN_URL" "$BINARYEN_SHA256"; dl "$FFMPEG_URL" "$FFMPEG_SHA256"
  } > "$WS/state/uses-$VERSION"
}

# prune_workspace N: keep the N newest versions (always including $VERSION, just built).
prune_workspace() {
  local n=$1 v f d newest complete used rev
  local -a all keep old debs
  # Interrupted clones are never a version.
  for d in "$WS"/src/immich-*.part; do
    if [ -e "$d" ]; then echo "removing interrupted clone $(basename "$d")"; rm -rf "${d:?}"; fi
  done
  # Every version that left anything behind, not only those whose source is still there.
  mapfile -t all < <( {
      find "$WS/src" -maxdepth 1 -name 'immich-*' -printf '%f\n' | sed 's/^immich-//'
      find "$WS/build" -maxdepth 1 -name 'app-*' -printf '%f\n' | sed 's/^app-//'
      find "$WS/stage" -maxdepth 1 -name 'immich-*' -printf '%f\n' | sed 's/^immich-//'
      find "$WS/state" -maxdepth 1 -name 'uses-*' -printf '%f\n' | sed 's/^uses-//'
      find "$WS/out" -maxdepth 1 -name 'immich_*' -printf '%f\n' | sed -E 's/^immich_([^-_]+)-.*/\1/'
      find "$WS/logs" -maxdepth 1 \( -name 'build-*' -o -name 'js-licenses-*' -o -name 'shlibdeps-*' \) -printf '%f\n' \
        | sed -E 's/^(build|js-licenses|shlibdeps)-([0-9]+\.[0-9]+\.[0-9]+)-.*/\2/'
    } | grep -xE '[0-9]+\.[0-9]+\.[0-9]+' | sort -uV )
  keep=("$VERSION"); old=()
  for v in "${all[@]}"; do [ "$v" = "$VERSION" ] || old+=("$v"); done
  while [ ${#keep[@]} -lt "$n" ] && [ ${#old[@]} -gt 0 ]; do   # newest others first
    keep+=("${old[-1]}"); unset 'old[-1]'
  done
  for v in "${old[@]}"; do
    echo "removing $v: source, application build and packages in out/ (the repository keeps its copies)"
    rm -rf "${WS:?}/src/immich-$v" "${WS:?}/build/app-$v" "${WS:?}/stage/immich-$v" "${WS:?}/tools/bin-$v"
    rm -f "${WS:?}"/out/immich_"$(debver "$v")"-* "${WS:?}/state/uses-$v"
    rm -f "${WS:?}"/logs/build-"$v"-*.log "${WS:?}"/logs/js-licenses-"$v"-* "${WS:?}"/logs/shlibdeps-"$v"-*
  done
  # Older revisions of a kept version: only the newest stays in out/ (this build's for $VERSION).
  for v in "${keep[@]}"; do
    mapfile -t debs < <(find "$WS/out" -maxdepth 1 -name "immich_$(debver "$v")-*_${DEB_ARCH}.deb" -printf '%f\n' | sort -V)
    newest=""
    if [ "$v" = "$VERSION" ]; then newest=$(basename "$DEB"); elif [ ${#debs[@]} -gt 0 ]; then newest=${debs[-1]}; fi
    for f in "${debs[@]}"; do
      [ "$f" = "$newest" ] && continue
      echo "removing older revision $f"; rm -f "${WS:?}/out/$f" "${WS:?}/out/$f".*
    done
  done
  # Logs of versions that are no longer kept, including versions pruned before logs were
  # (their other files are gone, so the loop above does not see them).
  local log lv kept
  for log in "$WS"/logs/build-*.log "$WS"/logs/js-licenses-*.txt "$WS"/logs/shlibdeps-*.log; do
    [ -e "$log" ] || continue
    lv=$(basename "$log" | sed -nE 's/^(build|js-licenses|shlibdeps)-([0-9]+\.[0-9]+\.[0-9]+)-.*/\2/p')
    [ -n "$lv" ] || continue
    kept=0; for v in "${keep[@]}"; do [ "$v" = "$lv" ] && kept=1; done
    if [ "$kept" = 0 ]; then echo "removing old log $(basename "$log")"; rm -f "${log:?}"; fi
  done
  # Logs of kept versions: the newest 5 build logs, and the per-revision logs (dependencies,
  # licences) of the revision whose package is kept.
  for v in "${keep[@]}"; do
    find "$WS/logs" -maxdepth 1 -name "build-$v-*.log" -printf '%f\n' | sort -r | tail -n +6 \
      | while read -r f; do rm -f "${WS:?}/logs/$f"; done
    if [ "$v" = "$VERSION" ]; then rev=$DEB_VERSION
    else rev=$(find "$WS/out" -maxdepth 1 -name "immich_$(debver "$v")-*_${DEB_ARCH}.deb" -printf '%f\n' | sort -V | tail -1 \
                 | sed -E 's/^immich_([^_]+)_.*/\1/'); fi
    find "$WS/logs" -maxdepth 1 \( -name "js-licenses-$v-*" -o -name "shlibdeps-$v-*" \) -printf '%f\n' \
      | while read -r f; do
          case $f in js-licenses-"$rev".txt|shlibdeps-"$rev".log) ;; *) echo "removing old log $f"; rm -f "${WS:?}/logs/$f" ;; esac
        done
  done
  used=$WS/tmp/prune-used; : > "$used"; complete=1
  for v in "${keep[@]}"; do
    if [ -f "$WS/state/uses-$v" ]; then cat "$WS/state/uses-$v" >> "$used"
    else complete=0; echo "note: $v has no state/uses-$v (built before component tracking); rebuild it once to prune shared components"; fi
  done
  if [ "$complete" = 1 ]; then
    for d in "$WS"/tools/* "$WS"/build/* "$WS"/src/base-images-* "$WS"/src/image-stack \
             "$WS"/build/imagestack-*/sharp-* "$WS"/cache/dl/*; do
      [ -e "$d" ] || continue
      grep -qxF "$d" "$used" && continue
      case $d in "$WS"/build/imagestack-*/sharp-*) grep -qxF "$(dirname "$d")" "$used" || continue ;; esac
      echo "removing unused $(basename "$(dirname "$d")")/$(basename "$d")"; rm -rf "${d:?}"
    done
  fi
  rm -f "$used"
}
