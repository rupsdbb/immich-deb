#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Functional smoke test of a staged /opt/immich tree, run by build-immich-deb.sh inside a
# private mount namespace where the staging tree's opt/immich is bind-mounted at /opt/immich
# (so absolute RUNPATHs resolve exactly as they will after installation).
#
#   smoke-test.sh <expected-libvips-version> <sample.heic> [<has-futo-backups: 1|0>]
set -uo pipefail
O=/opt/immich
VIPS_EXPECTED=$1 HEIC=$2 HAS_FUTO=${3:-1}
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

echo "--- image stack through sharp"
cd "$O/app/server" || exit 1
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
