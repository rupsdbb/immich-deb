#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Build Immich's image-processing stack, or sharp's native binding against it.
# Must run inside build-immich-deb.sh's private mount namespace, where
# /opt/immich/runtime/vips is a bind mount of a cache directory in the workspace.
#
#   build-image-stack.sh libs  <base-images-server-sources-dir> <src-cache-dir>
#       libultrahdr (when the base image has it), jpegli, libheif (+libde265), libjxl, libraw,
#       ImageMagick, libvips; revisions, flags and patches as in immich-app/base-images
#       server/Dockerfile.
#   build-image-stack.sh sharp <sharp-package-dir> <node-dir> <out-dir>
#       compile sharp against the libvips in the prefix (SHARP_FORCE_GLOBAL_LIBVIPS).
set -euo pipefail
PREFIX=/opt/immich/runtime/vips
J=$(nproc)
[ -w "$PREFIX" ] || { echo "build-image-stack: $PREFIX is not a writable bind mount" >&2; exit 1; }

export PKG_CONFIG_PATH=$PREFIX/lib/pkgconfig
export CPPFLAGS="-I$PREFIX/include"
export LDFLAGS="-L$PREFIX/lib -Wl,-rpath,$PREFIX/lib"
export CMAKE_PREFIX_PATH=$PREFIX
CMAKE_COMMON=(-DCMAKE_INSTALL_PREFIX="$PREFIX" -DCMAKE_INSTALL_LIBDIR=lib
              -DCMAKE_INSTALL_RPATH="$PREFIX/lib" -DCMAKE_BUILD_RPATH="$PREFIX/lib")

libs() {
  local base=$1 src=$2
  mkdir -p "$src"
  rev() { jq -r .revision "$base/$1.json"; }
  fetch() {  # name repo revision
    local d=$src/$1
    [ -d "$d/.git" ] || { git init -q "$d"; git -C "$d" remote add origin "https://github.com/$2.git"; }
    local i
    for i in 1 2 3; do git -C "$d" fetch -q --depth 1 origin "$3" && break; [ "$i" = 3 ] && return 1; sleep $((i * 10)); done
    git -C "$d" reset -q --hard FETCH_HEAD
    git -C "$d" clean -qfdx
    printf '%s %s %s\n' "$1" "$(git -C "$d" rev-parse HEAD)" "$(jq -r '.version // .branch // ""' "$base/$1.json")" >> "$PREFIX/REVISIONS"
  }
  : > "$PREFIX/REVISIONS"
  # Patches in the order, and with the flags (-3), of upstream's own source script: later ones
  # may depend on earlier ones, so the alphabetical order of the directory is not enough.
  patches() {  # name -> apply <name>-patches/* in the checkout in the current directory
    local line flags f n=0
    while read -r line; do
      flags=$(sed -E 's/^git apply (.*)\.\.\/'"$1"'-patches\/.*/\1/' <<<"$line")
      f=$(sed -E 's/.*\.\.\/'"$1"'-patches\/([^ #]+).*/\1/' <<<"$line")
      [ -f "$base/$1-patches/$f" ] || { echo "$1.sh applies $f, which is missing" >&2; return 1; }
      # shellcheck disable=SC2086  # flags are separate words (-3)
      git apply $flags "$base/$1-patches/$f"; n=$((n + 1))
    done < <(grep -E '^git apply .*\.\./'"$1"'-patches/' "$base/$1.sh")
    [ "$n" = "$(find "$base/$1-patches" -name '*.patch' 2>/dev/null | wc -l)" ] \
      || { echo "$1.sh does not apply every patch in $1-patches/" >&2; return 1; }
  }

  # Ultra HDR (Immich 4.0 on). Built first, like upstream's own stage from the plain base image:
  # against Debian's libjpeg-turbo headers; at run time its libjpeg.so.62 is jpegli's.
  if [ -f "$base/libultrahdr.json" ]; then
    echo "=== libultrahdr"
    fetch libultrahdr google/libultrahdr "$(rev libultrahdr)"
    ( cd "$src/libultrahdr"
      cmake -S . -B build "${CMAKE_COMMON[@]}" -DCMAKE_BUILD_TYPE=Release -DUHDR_BUILD_EXAMPLES=OFF \
        -DUHDR_BUILD_TESTS=OFF -DUHDR_BUILD_BENCHMARK=OFF -DUHDR_BUILD_FUZZERS=OFF \
        -DUHDR_BUILD_JAVA=OFF -DUHDR_ENABLE_HEIF=OFF >/dev/null
      cmake --build build -j"$J" >/dev/null && cmake --install build >/dev/null )
  fi

  echo "=== jpegli"
  fetch jpegli google/jpegli "$(rev jpegli)"
  ( cd "$src/jpegli"
    git submodule -q update --init --depth 1 --recommend-shallow third_party/libjpeg-turbo
    patches jpegli
    cmake -S . -B build "${CMAKE_COMMON[@]}" -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=OFF \
      -DJPEGLI_ENABLE_DOXYGEN=OFF -DJPEGLI_ENABLE_MANPAGES=OFF -DJPEGLI_ENABLE_BENCHMARK=OFF \
      -DJPEGLI_ENABLE_TOOLS=OFF -DJPEGLI_ENABLE_DEVTOOLS=OFF -DJPEGLI_ENABLE_FUZZERS=OFF \
      -DJPEGLI_ENABLE_JNI=OFF -DJPEGLI_ENABLE_OPENEXR=OFF -DJPEGLI_ENABLE_SJPEG=OFF \
      -DJPEGLI_ENABLE_SKCMS=OFF -DJPEGLI_FORCE_SYSTEM_HWY=ON -DJPEGLI_FORCE_SYSTEM_LCMS2=ON \
      -DJPEGLI_ENABLE_JPEGLI_LIBJPEG=ON -DJPEGLI_INSTALL_JPEGLI_LIBJPEG=ON \
      -DJPEGLI_ENABLE_HWY_AVX3=ON -DJPEGLI_ENABLE_HWY_AVX3_ZEN4=ON -DJPEGLI_ENABLE_HWY_SVE=OFF \
      -DJPEGLI_ENABLE_HWY_SVE2=OFF -DJPEGLI_ENABLE_HWY_SVE2_128=ON \
      -DJPEGLI_LIBJPEG_LIBRARY_SOVERSION=62 -DJPEGLI_LIBJPEG_LIBRARY_VERSION=62.3.0 \
      -DLIBJPEG_TURBO_VERSION_NUMBER=2001005 >/dev/null
    cmake --build build -j"$J" >/dev/null && cmake --install build >/dev/null )

  echo "=== libheif"
  fetch libheif strukturag/libheif "$(rev libheif)"
  ( cd "$src/libheif"
    cmake -S . -B build --preset=release-noplugins "${CMAKE_COMMON[@]}" -DWITH_DAV1D=ON \
      -DENABLE_PARALLEL_TILE_DECODING=ON -DWITH_LIBSHARPYUV=ON -DWITH_LIBDE265=ON \
      -DWITH_AOM_DECODER=OFF -DWITH_AOM_ENCODER=ON -DWITH_X265=OFF -DWITH_EXAMPLES=OFF \
      -DWITH_GDK_PIXBUF=OFF >/dev/null
    cmake --build build -j"$J" >/dev/null && cmake --install build >/dev/null )

  echo "=== libjxl"
  fetch libjxl libjxl/libjxl "$(rev libjxl)"
  ( cd "$src/libjxl"
    # As upstream (all submodules), except testdata: 110 MB of test images that CMake reads
    # only with BUILD_TESTING=ON (off below), and the slowest, most failure-prone download.
    git -c submodule.third_party/testdata.update=none \
      submodule -q update --init --recursive --depth 1 --recommend-shallow
    cmake -S . -B build "${CMAKE_COMMON[@]}" -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=OFF \
      -DJPEGXL_ENABLE_DOXYGEN=OFF -DJPEGXL_ENABLE_MANPAGES=OFF -DJPEGXL_ENABLE_BENCHMARK=OFF \
      -DJPEGXL_ENABLE_EXAMPLES=OFF -DJPEGXL_ENABLE_TOOLS=OFF -DJPEGXL_FORCE_SYSTEM_BROTLI=ON \
      -DJPEGXL_FORCE_SYSTEM_HWY=ON -DJPEGXL_ENABLE_HWY_AVX3=ON -DJPEGXL_ENABLE_HWY_AVX3_ZEN4=ON \
      -DJPEGXL_ENABLE_HWY_SVE=OFF -DJPEGXL_ENABLE_HWY_SVE2=OFF -DJPEGXL_ENABLE_HWY_SVE2_128=ON \
      -DJPEGXL_ENABLE_PLUGINS=OFF -DJPEGXL_ENABLE_JNI=OFF -DJPEGXL_ENABLE_OPENEXR=OFF \
      -DJPEGXL_ENABLE_SJPEG=OFF >/dev/null
    cmake --build build -j"$J" >/dev/null && cmake --install build >/dev/null )

  echo "=== libraw"
  fetch libraw LibRaw/LibRaw "$(rev libraw)"
  ( cd "$src/libraw"
    autoreconf --install >/dev/null 2>&1
    ./configure -q --prefix="$PREFIX" --disable-examples --disable-static
    make -j"$J" >/dev/null && make install >/dev/null )

  echo "=== imagemagick"
  fetch imagemagick ImageMagick/ImageMagick "$(rev imagemagick)"
  ( cd "$src/imagemagick"
    tail=$(sed -n 's/.*MAGICK_LIBRAW_VERSION_TAIL=\([0-9]*\).*/\1/p' "$base/imagemagick.sh" | head -1)
    ./configure -q --prefix="$PREFIX" --with-modules --disable-static --disable-docs \
      --without-perl --without-x --without-magick-plus-plus \
      CPPFLAGS="$CPPFLAGS${tail:+ -DMAGICK_LIBRAW_VERSION_TAIL=$tail}"
    make -j"$J" >/dev/null && make install >/dev/null )

  echo "=== libvips"
  fetch libvips libvips/libvips "$(rev libvips)"
  ( cd "$src/libvips"
    patches libvips
    meson setup build --prefix="$PREFIX" --buildtype=release --libdir=lib \
      -Dintrospection=disabled -Dtiff=disabled >/dev/null
    meson compile -C build >/dev/null && meson install -C build >/dev/null )

  # licence texts, kept with the prefix so staging can copy them
  for d in libultrahdr jpegli libheif libjxl libraw imagemagick libvips; do
    for f in LICENSE LICENSE.txt COPYING COPYING.txt LICENSE.CDDL LICENSE.LGPL PATENTS; do
      [ -f "$src/$d/$f" ] && install -D -m 0644 "$src/$d/$f" "$PREFIX/share/licenses/$d/$f"
    done
  done
  for m in "$PREFIX"/lib/vips-modules-*/*.so; do
    ! ldd "$m" | grep -q "not found" || { echo "unresolved libraries in $m" >&2; exit 1; }
  done
  echo "image stack OK: $(pkg-config --modversion vips) in $PREFIX"
}

sharp() {
  local pkg=$1 node=$2 out=$3
  local sb nm pnpm
  sb=$(mktemp -d); nm=$sb/node_modules
  pnpm=$(dirname "$(dirname "$(dirname "$pkg")")")    # .../node_modules/.pnpm
  mkdir -p "$nm" "$sb/bin"
  # Recreate pnpm's layout: sharp's sibling dependencies plus the build-only
  # node-addon-api and node-gyp, so require() resolves as it does in place.
  for dep in "$(dirname "$pkg")"/* "$(dirname "$pkg")"/@*/*; do
    [ -e "$dep" ] || continue
    rel=${dep#"$(dirname "$pkg")"/}; [ "$rel" = sharp ] && continue
    mkdir -p "$nm/$(dirname "$rel")"; ln -sfn "$(readlink -f "$dep")" "$nm/$rel"
  done
  ln -sfn "$(ls -d "$pnpm"/node-addon-api@*/node_modules/node-addon-api | sort -V | tail -1)" "$nm/node-addon-api"
  ln -sfn "$(ls -d "$pnpm"/node-gyp@*/node_modules/node-gyp | sort -V | tail -1)" "$nm/node-gyp"
  cp -a "$pkg/." "$nm/sharp/"
  printf '#!/bin/sh\nexec node "%s/node-gyp/bin/node-gyp.js" "$@"\n' "$nm" > "$sb/bin/node-gyp"
  chmod +x "$sb/bin/node-gyp"
  ( cd "$nm/sharp"
    export PATH=$sb/bin:$node/bin:$PATH SHARP_FORCE_GLOBAL_LIBVIPS=true npm_config_nodedir=$node
    export PYTHONDONTWRITEBYTECODE=1
    node install/build.js )
  mkdir -p "$out"
  cp "$nm"/sharp/src/build/Release/sharp-*.node "$out/"
  ldd "$out"/sharp-*.node | grep -E "not found" && { echo "sharp binding has unresolved libraries" >&2; exit 1; }
  rm -rf "$sb"
  echo "sharp binding OK: $(ls "$out")"
}

case "${1:-}" in
  libs)  shift; libs "$@" ;;
  sharp) shift; sharp "$@" ;;
  *) echo "usage: $0 libs <base-sources> <src-cache> | sharp <pkg> <node> <out>" >&2; exit 2 ;;
esac
