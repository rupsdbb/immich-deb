#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Fetch packages from another signed APT repository, verifying the whole chain.

  mirror.py --url URL --suite SUITE [--component main] --arch ARCH --keyring KEYRING \
            --out DIR SPEC [SPEC ...]

SPEC is NAME or NAME=VERSION-GLOB (e.g. postgresql-17-vchord=1.3.*); the highest version
matching the glob is taken. Trust chain: InRelease must verify with gpgv against KEYRING
(which the caller built from a pinned fingerprint), Packages.gz must match the SHA256 in
the signed InRelease, and each .deb must match the SHA256 and size in Packages. The signed
Release must also be for SUITE (Suite or Codename), not past its Valid-Until, and, with
--date-file, not older than the one mirrored last time (so an old signed index cannot be
replayed); the file is updated with the new Release date.
Prints the path of every downloaded .deb.
"""
import argparse
import email.utils
import fnmatch
import functools
import gzip
import hashlib
import os
import subprocess
import sys
import time
import urllib.request

UA = "immich-deb-mirror/1"


def fetch(url):
    req = urllib.request.Request(url, headers={"User-Agent": UA})
    for attempt in range(4):
        try:
            with urllib.request.urlopen(req, timeout=120) as r:
                return r.read()
        except OSError as e:
            if attempt == 3:
                raise
            print(f"mirror: {e}; retrying in {10 * (attempt + 1)}s", file=sys.stderr)
            time.sleep(10 * (attempt + 1))


def stanzas(text):
    for block in text.split("\n\n"):
        fields, key = {}, None
        for line in block.splitlines():
            if line[:1] in (" ", "\t") and key:
                fields[key] += "\n" + line.strip()
            elif ":" in line:
                key, val = line.split(":", 1)
                fields[key] = val.strip()
        if fields:
            yield fields


def vercmp(a, b):
    if a == b:
        return 0
    lt = subprocess.run(["dpkg", "--compare-versions", a, "lt", b]).returncode == 0
    return -1 if lt else 1


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", required=True)
    ap.add_argument("--suite", required=True)
    ap.add_argument("--component", default="main")
    ap.add_argument("--arch", required=True)
    ap.add_argument("--keyring", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--date-file")
    ap.add_argument("specs", nargs="+")
    a = ap.parse_args()
    base = a.url.rstrip("/")

    inrelease = fetch(f"{base}/dists/{a.suite}/InRelease")
    v = subprocess.run(["gpgv", "--keyring", a.keyring, "--output", "-"],
                       input=inrelease, capture_output=True)
    if v.returncode != 0:
        sys.exit(f"InRelease of {base} does not verify with the pinned key:\n{v.stderr.decode()}")
    release = v.stdout.decode()        # only the signed content is used from here on

    head = {}
    for line in release.splitlines():
        if not line or line.startswith(" "):
            continue
        k, _, val = line.partition(":")
        head.setdefault(k, val.strip())
    if a.suite not in (head.get("Suite"), head.get("Codename")):
        sys.exit(f"signed Release of {base} is for {head.get('Suite')}/{head.get('Codename')}, not {a.suite}")
    if "Valid-Until" in head and email.utils.parsedate_to_datetime(head["Valid-Until"]).timestamp() < time.time():
        sys.exit(f"signed Release of {base} expired on {head['Valid-Until']}")
    if "Date" not in head:
        sys.exit(f"signed Release of {base} has no Date")
    date = int(email.utils.parsedate_to_datetime(head["Date"]).timestamp())
    if a.date_file and os.path.exists(a.date_file):
        last = int(open(a.date_file).read().split()[0])
        if date < last:
            sys.exit(f"signed Release of {base} is dated {head['Date']}, older than the one mirrored "
                     f"before ({time.strftime('%Y-%m-%d %H:%M UTC', time.gmtime(last))}); refusing a replayed index")

    want = f"{a.component}/binary-{a.arch}/Packages.gz"
    sums, in_sha256 = {}, False
    for line in release.splitlines():
        if line and not line.startswith(" "):
            in_sha256 = line.startswith("SHA256:")
        elif in_sha256:
            h, size, name = line.split()
            sums[name] = (h, int(size))
    if want not in sums:
        sys.exit(f"{want} not listed in the signed InRelease")
    pk = fetch(f"{base}/dists/{a.suite}/{want}")
    if (hashlib.sha256(pk).hexdigest(), len(pk)) != sums[want]:
        sys.exit(f"{want}: checksum mismatch")
    entries = list(stanzas(gzip.decompress(pk).decode()))

    os.makedirs(a.out, exist_ok=True)
    for spec in a.specs:
        name, _, glob = spec.partition("=")
        cands = [e for e in entries if e.get("Package") == name
                 and e.get("Architecture") in (a.arch, "all")
                 and fnmatch.fnmatch(e.get("Version", ""), glob or "*")]
        if not cands:
            sys.exit(f"{spec}: no matching package for {a.arch} in {base}")
        best = max(cands, key=functools.cmp_to_key(lambda x, y: vercmp(x["Version"], y["Version"])))
        deb = fetch(f"{base}/{best['Filename']}")
        if hashlib.sha256(deb).hexdigest() != best["SHA256"] or len(deb) != int(best["Size"]):
            sys.exit(f"{best['Filename']}: checksum mismatch")
        path = os.path.join(a.out, os.path.basename(best["Filename"]))
        with open(path, "wb") as f:
            f.write(deb)
        print(path)
    if a.date_file:
        with open(a.date_file, "w") as f:
            f.write(f"{date}\n")


if __name__ == "__main__":
    main()
