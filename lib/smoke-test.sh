#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Functional smoke test of a staged /opt/immich tree, run by build-immich-deb.sh inside a
# private mount namespace where the staging tree's opt/immich is bind-mounted at /opt/immich
# (so absolute RUNPATHs resolve exactly as they will after installation).
#
#   smoke-test.sh <expected-libvips-version> <sample.heic> [<has-futo-backups: 1|0>] [<sharp: 1|0>]
# The image stack is tested through sharp (Immich 3.x) or through Immich's native module
# (@immich/native-core, Immich 4.0 on), whichever the server uses.
set -uo pipefail
O=/opt/immich
VIPS_EXPECTED=$1 HEIC=$2 HAS_FUTO=${3:-1} HAS_SHARP=${4:-1}
FAIL=0
ok()   { printf '  ok    %s\n' "$*"; }
bad()  { printf '  FAIL  %s\n' "$*"; FAIL=1; }
check() { local what=$1; shift; if out=$("$@" 2>&1); then ok "$what${out:+: $(head -1 <<<"$out" | cut -c1-90)}"; else bad "$what"; sed 's/^/        /' <<<"$out" | tail -5; fi; }

echo "--- shared libraries"
missing=$(find "$O" -type f \( -name '*.so*' -o -name '*.node' -o -perm -u+x \) -print0 \
  | xargs -0 file | grep -E ': +ELF .*dynamically linked' | cut -d: -f1 \
  | while read -r f; do ldd "$f" 2>/dev/null | grep -q 'not found' && echo "$f: $(ldd "$f" | grep 'not found' | awk '{print $1}' | paste -sd' ')"; done)
if [ -n "$missing" ]; then bad "unresolved libraries:"; sed 's/^/        /' <<<"$missing" | head -20; else ok "every dynamic ELF object resolves its libraries"; fi

echo "--- runtimes"
export PATH=$O/runtime/node/bin:$O/runtime/ffmpeg/bin:$O/runtime/restic/bin:/usr/bin:/bin
check "node"        node --version
check "ffmpeg"      ffmpeg -hide_banner -version
check "ffprobe"     ffprobe -hide_banner -version
if [ "$HAS_FUTO" = 1 ]; then
  check "restic"      restic version
  check "restic-proxy is a static executable" sh -c "file -b '$O/runtime/restic/bin/restic-proxy' | grep -q 'statically linked'"
else
  ok "no FUTO Backups in this release (restic not bundled)"
fi
check "vips CLI"    "$O/runtime/vips/bin/vips" --version

cd "$O/app/server" || exit 1
if [ "$HAS_SHARP" = 1 ]; then
echo "--- image stack through sharp"
check "sharp loads the bundled libvips $VIPS_EXPECTED" node -e "
const s = require('sharp');
if (s.versions.vips !== '$VIPS_EXPECTED') throw new Error('libvips ' + s.versions.vips);
for (const f of ['heif', 'jxl', 'jpeg', 'png', 'webp', 'magick'])
  if (!s.format[f] || !s.format[f].input.file) throw new Error(f + ' input missing');
console.log('libvips', s.versions.vips, 'heif jxl magick ok');"
check "HEVC HEIC decodes (libheif + libde265)" node -e "
require('sharp')('$HEIC').raw().toBuffer({resolveWithObject: true})
  .then(r => console.log(r.info.width + 'x' + r.info.height))
  .catch(e => { console.error(e.message); process.exit(1); });"
check "AVIF and JPEG XL encode/decode round trip" node -e "
const sharp = require('sharp');
(async () => {
  const img = sharp({create: {width: 64, height: 48, channels: 3, background: '#c33'}});
  for (const fmt of ['avif', 'jxl', 'jpeg', 'webp']) {
    const buf = await img.clone().toFormat(fmt).toBuffer();
    const m = await sharp(buf).metadata();
    if (m.width !== 64 || m.height !== 48) throw new Error(fmt + ' round trip ' + m.width + 'x' + m.height);
  }
  console.log('avif jxl jpeg webp ok');
})().catch(e => { console.error(e.message); process.exit(1); });"

else
echo "--- image stack through the native module (@immich/native-core)"
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
# Samples in AVIF, JPEG XL, WebP and JPEG, written by the bundled vips (libheif/aom, libjxl, ...).
"$O/runtime/vips/bin/vips" gaussnoise "$t/n.png" 64 48 >/dev/null 2>&1
for f in avif jxl webp jpg; do "$O/runtime/vips/bin/vips" copy "$t/n.png" "$t/n.$f" >/dev/null 2>&1; done
check "native module loads the bundled libvips $VIPS_EXPECTED" node --input-type=module -e "
const n = await import('@immich/native-core');
const v = n.vipsVersion();
if (v !== '${VIPS_EXPECTED%%-*}') throw new Error('libvips ' + v);  // libvips reports 8.19.0 for 8.19.0-rc3
console.log('native-core', n.version(), 'libvips', v);"
check "HEVC HEIC decodes (libheif + libde265)" node --input-type=module -e "
const n = await import('@immich/native-core');
const d = await n.imageDimensions('$HEIC');
const b = await n.decodeImage('$HEIC', {profile: 'srgb', strict: false});
if (!d.width || b.width !== d.width) throw new Error('HEIC ' + d.width + ' / ' + b.width);
console.log(d.width + 'x' + d.height);"
check "AVIF, JPEG XL, WebP and JPEG decode; thumbnails encode as JPEG, WebP, JPEG XL" node --input-type=module -e "
const n = await import('@immich/native-core');
for (const src of ['avif', 'jxl', 'webp', 'jpg']) {
  const b = await n.decodeImage('$t/n.' + src, {profile: 'srgb', strict: true});
  if (b.width !== 64 || b.height !== 48) throw new Error(src + ' ' + b.width + 'x' + b.height);
  for (const format of ['jpeg', 'webp', 'jxl']) {
    const out = '$t/thumb-' + src + '.' + format;
    await b.save(out, {format, quality: 80, progressive: false, effort: 'low', decodingTier: 0},
                 {steps: [], size: 32, fit: 'inside'});
    const d = await n.imageDimensions(out);
    if (d.width !== 32 || d.height !== 24) throw new Error(src + ' -> ' + format + ' ' + d.width + 'x' + d.height);
  }
  b.close();
}
console.log('avif jxl webp jpeg in; jpeg webp jxl out');"
fi
if ls "$O"/runtime/vips/lib/libuhdr.so* >/dev/null 2>&1; then
  check "libvips has Ultra HDR (libultrahdr)" sh -c "'$O/runtime/vips/bin/vips' -l foreign | grep -q uhdrload && echo uhdrload uhdrsave"
fi

check "ImageMagick policy refuses MVG (hardened policy in effect)" bash -c "
t=\$(mktemp -d); trap 'rm -rf \"\$t\"' EXIT
printf 'viewbox 0 0 8 8\nfill red\nrectangle 0 0 8 8\n' > \"\$t/x.mvg\"
out=\$(env -u MAGICK_CONFIGURE_PATH -u MAGICK_HOME '$O/runtime/vips/bin/vips' magickload \"mvg:\$t/x.mvg\" \"\$t/x.png\" 2>&1)
if [ -e \"\$t/x.png\" ]; then echo 'MVG was rendered: the default policy is in effect' >&2; exit 1; fi
grep -q 'not authorized by the security policy' <<<\"\$out\" || { echo \"\$out\" >&2; exit 1; }
echo 'MVG refused'"

echo "--- application"
EXIFTOOL=$(ls -d "$O"/app/server/node_modules/.pnpm/exiftool-vendored.pl@*/node_modules/exiftool-vendored.pl/bin/exiftool | head -1)
check "exiftool script is executable" test -x "$EXIFTOOL"
check "exiftool reads the HEIC" sh -c "perl '$EXIFTOOL' -s3 -FileType '$HEIC' | grep -qxE 'HEIC|HEIF' && perl '$EXIFTOOL' -ver"
check "exiftool through exiftool-vendored" node -e "
const {exiftool} = require('exiftool-vendored');
exiftool.version().then(v => { console.log(v); return exiftool.end(); }).catch(e => { console.error(e.message); process.exit(1); });"
check "server module graph imports" timeout 180 env NODE_ENV=production node --input-type=module -e "
const m = await import('$O/app/server/dist/app.module.js');
const names = Object.keys(m).filter((k) => typeof m[k] === 'function');
if (!names.length) throw new Error('app.module exports nothing');
console.log(names.join(', ')); process.exit(0);"
check "CLI runs" node "$O/app/cli/bin/immich" --version
check "web UI and geodata present" sh -c "test -s '$O/build/www/index.html' && test -s '$O/build/geodata/cities500.txt' && test -s '$O/build/geodata/geodata-date.txt'"
check "core plugin present" test -s "$O/build/plugins/immich-plugin-core/dist/plugin.wasm"
check "build-lock.json names the ImageMagick version (About dialog)" jq -er \
  '[.sources[] | select(.name == "imagemagick" and .version != "")] | first | "imagemagick " + .version' \
  "$O/build/build-lock.json"

[ "$FAIL" = 0 ] && echo "smoke test: PASSED" || { echo "smoke test: FAILED"; exit 1; }
