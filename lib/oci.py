#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Minimal anonymous OCI registry client for ghcr.io (no Docker needed).

  oci.py label   <registry/repo> <sha256:digest> <label>     print an image label
  oci.py extract <registry/repo> <sha256:digest> <path> <out> copy one file out of the image

Every manifest and layer blob is checked against its sha256 digest.
The platform is linux/$OCI_ARCH (Debian architecture name; default amd64).
"""
import gzip
import hashlib
import http.client
import io
import json
import os
import sys
import tarfile
import time
import urllib.error
import urllib.request

UA = "immich-deb-builder/1 (+python-urllib)"

INDEX_TYPES = ("application/vnd.oci.image.index.v1+json",
               "application/vnd.docker.distribution.manifest.list.v2+json")
ACCEPT = ", ".join(INDEX_TYPES + ("application/vnd.oci.image.manifest.v1+json",
                                  "application/vnd.docker.distribution.manifest.v2+json"))


def split(ref):
    registry, repo = ref.split("/", 1)
    return registry, repo


def fetch(req):
    """urlopen with retries: rate limiting (429), transient 5xx errors, and network
    failures (timeouts, resets, DNS, truncated transfers)."""
    for attempt in range(6):
        try:
            with urllib.request.urlopen(req, timeout=120) as r:
                return r.read()
        except urllib.error.HTTPError as e:
            if e.code not in (429, 500, 502, 503, 504) or attempt == 5:
                raise
            wait = int(e.headers.get("Retry-After") or 0) or 5 * 2 ** attempt
            print(f"oci: HTTP {e.code}, retrying in {wait}s", file=sys.stderr)
        except (OSError, http.client.HTTPException) as e:   # URLError, timeouts, resets
            if attempt == 5:
                raise
            wait = 5 * 2 ** attempt
            print(f"oci: {e}, retrying in {wait}s", file=sys.stderr)
        time.sleep(min(wait, 120))


def get(url, token, accept=None):
    req = urllib.request.Request(url, headers={"Authorization": f"Bearer {token}", "User-Agent": UA})
    if accept:
        req.add_header("Accept", accept)
    return fetch(req)


def verified(data, digest):
    algo, want = digest.split(":", 1)
    if algo != "sha256" or hashlib.sha256(data).hexdigest() != want:
        sys.exit(f"digest mismatch for {digest}")
    return data


def token_for(registry, repo):
    url = f"https://{registry}/token?scope=repository:{repo}:pull"
    return json.loads(fetch(urllib.request.Request(url, headers={"User-Agent": UA})))["token"]


ARCH = os.environ.get("OCI_ARCH", "amd64")


def arch_manifest(ref, digest):
    registry, repo = split(ref)
    token = token_for(registry, repo)
    base = f"https://{registry}/v2/{repo}"
    doc = json.loads(verified(get(f"{base}/manifests/{digest}", token, ACCEPT), digest))
    if doc.get("mediaType") in INDEX_TYPES or "manifests" in doc:
        picks = [m for m in doc["manifests"]
                 if m.get("platform", {}).get("os") == "linux"
                 and m.get("platform", {}).get("architecture") == ARCH]
        if not picks:
            sys.exit(f"{ref}@{digest}: no linux/{ARCH} manifest")
        d = picks[0]["digest"]
        doc = json.loads(verified(get(f"{base}/manifests/{d}", token, ACCEPT), d))
    return base, token, doc


def cmd_label(ref, digest, label):
    base, token, man = arch_manifest(ref, digest)
    cfg_d = man["config"]["digest"]
    cfg = json.loads(verified(get(f"{base}/blobs/{cfg_d}", token), cfg_d))
    print(cfg.get("config", {}).get("Labels", {}).get(label, ""))


def member_path(name):
    """Normalised path of a layer entry ("./usr/bin/x" and "/usr/bin/x" -> "usr/bin/x")."""
    name = name[2:] if name.startswith("./") else name
    return name.lstrip("/")


def deleted_by(names, want):
    """True if this layer's whiteouts hide `want` as it was in the lower layers: a
    ".wh.<name>" entry for it or one of its parent directories, or an opaque-directory
    marker in one of its parent directories."""
    parts = want.split("/")
    for i in range(len(parts)):
        parent = "/".join(parts[:i])
        if (parent + "/" if parent else "") + ".wh." + parts[i] in names:
            return True
        if i and parent + "/.wh..wh..opq" in names:
            return True
    return False


def cmd_extract(ref, digest, path, out):
    """Copy one regular file out of the image as the container would see it: layers are
    applied bottom to top, whiteouts remove the file, and hard links are followed."""
    base, token, man = arch_manifest(ref, digest)
    want = member_path(path)
    data = None
    for layer in man["layers"]:
        mt = layer.get("mediaType", "")
        if "zstd" in mt:
            sys.exit(f"zstd layers are not supported ({layer['digest']})")
        blob = verified(get(f"{base}/blobs/{layer['digest']}", token), layer["digest"])
        raw = gzip.decompress(blob) if blob[:2] == b"\x1f\x8b" else blob
        with tarfile.open(fileobj=io.BytesIO(raw)) as tf:
            members = tf.getmembers()
            if deleted_by({member_path(m.name) for m in members}, want):
                data = None
            for member in members:
                if member_path(member.name) != want:
                    continue
                if member.isfile() or member.islnk():   # extractfile() follows hard links
                    data = tf.extractfile(member).read()
                else:                                    # replaced by a directory, symlink...
                    data = None
    if data is None:
        sys.exit(f"{path} not found in {ref}@{digest}")
    with open(out, "wb") as f:
        f.write(data)


if __name__ == "__main__":
    if len(sys.argv) == 5 and sys.argv[1] == "label":
        cmd_label(*sys.argv[2:])
    elif len(sys.argv) == 6 and sys.argv[1] == "extract":
        cmd_extract(*sys.argv[2:])
    else:
        sys.exit(__doc__)
