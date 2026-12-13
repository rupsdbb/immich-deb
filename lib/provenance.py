# SPDX-License-Identifier: GPL-3.0-or-later
# Write the provenance manifest of a built package (JSON, on stdout) from PROV_* variables
# set by build-immich-deb.sh. The package traces back through it to the Immich release and
# commit, the base image and component versions it was built from, and the kit commit.
import json, os

e = os.environ.get

components = dict(kv.split("=", 1) for kv in (e("PROV_COMPONENTS") or "").split() if "=" in kv)

# The buildinfo lists the pinned images and the reverse-geocoding files ("<key> <value...>").
images, geodata = {}, {}
with open(e("PROV_BUILDINFO")) as f:
    for line in f:
        key, _, value = line.rstrip("\n").partition(" ")
        if key in ("restic_image", "restic_proxy_image"):
            images[key[:-len("_image")]] = value
        elif key == "geodata":
            digest, _, name = value.partition("  ")
            geodata[name.strip()] = digest

manifest = {
    "format": "immich-deb-provenance/1",
    "package": {
        "name": "immich",
        "version": e("PROV_DEB_VERSION"),
        "architecture": e("PROV_DEB_ARCH"),
        "distribution": e("PROV_DIST"),
        "file": e("PROV_DEB"),
        "sha256": e("PROV_DEB_SHA256"),
        "source_date_epoch": int(e("PROV_SOURCE_DATE_EPOCH")),
    },
    "upstream": {
        "release": e("PROV_VERSION"),
        "tag": "v" + e("PROV_VERSION"),
        "repository": "https://github.com/immich-app/immich",
        "commit": e("PROV_COMMIT"),
        "base_images_commit": e("PROV_BASE_IMAGES_REV"),
        "components": components,
        "images": images,
        "geodata_sha256": geodata,
        "checks": ["the clone's commit matches the release tag on GitHub",
                   "the release and its tag's commit are listed in upstream-reviewed/releases",
                   "every download matches the SHA-256 pinned by Immich's mise.lock or the base image"],
        "reviewed_in": "upstream-reviewed/releases",
    },
    "build": {
        "kit_commit": e("PROV_KIT_COMMIT") or None,
        "inputs_sha256": e("PROV_FPR"),
    },
}
print(json.dumps(manifest, indent=2))
