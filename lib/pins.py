#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Print the build pins of an Immich source checkout as shell assignments.

Reads mise.lock (tool versions, per-platform URLs and SHA-256 checksums), the server
Dockerfile (base image, restic and restic-proxy images) and server/package.json.
Usage: pins.py <immich-source-dir> [mise-platform]   (default linux-x64; linux-arm64 for arm64)
"""
import json
import re
import shlex
import sys
import tomllib
from pathlib import Path

src = Path(sys.argv[1])
PLATFORM = sys.argv[2] if len(sys.argv) > 2 else "linux-x64"
out = {}


def emit(key, value):
    out[key] = str(value)


lock = tomllib.loads((src / "mise.lock").read_text())
tools = lock["tools"]

WANT = {
    "NODE": "node",
    "PNPM": "pnpm",
    "EXTISM": "github:extism/cli",
    "EXTISM_JS": "github:extism/js-pdk",
    "BINARYEN": "github:webassembly/binaryen",
    "FFMPEG": "github:jellyfin/jellyfin-ffmpeg",
}
for key, name in WANT.items():
    entries = tools.get(name)
    if not entries:
        sys.exit(f"mise.lock: tool {name!r} not found")
    found = None
    for entry in entries:
        plat = entry.get(f"platforms.{PLATFORM}")
        if plat:
            found = (entry, plat)
            break
    if found is None:
        sys.exit(f"mise.lock: no {PLATFORM} entry for {name!r}")
    entry, plat = found
    version = entry.get("version") or entries[0]["version"]
    checksum = plat["checksum"]
    if not checksum.startswith("sha256:"):
        sys.exit(f"mise.lock: {name!r} checksum is not sha256: {checksum}")
    emit(f"{key}_VERSION", version)
    emit(f"{key}_URL", plat["url"])
    emit(f"{key}_SHA256", checksum.split(":", 1)[1])

dockerfile = (src / "server" / "Dockerfile").read_text()
m = re.search(r"^FROM\s+(ghcr\.io/immich-app/base-server-prod):([^@\s]+)@(sha256:[0-9a-f]{64})",
              dockerfile, re.M)
if not m:
    sys.exit("Dockerfile: base-server-prod FROM line not found")
emit("BASE_IMAGE", m.group(1))
emit("BASE_IMAGE_TAG", m.group(2))
emit("BASE_IMAGE_DIGEST", m.group(3))

# FUTO Backups (restic + restic-proxy) exists from Immich 3.4.0 on: both images or neither.
found = {}
for key, pattern in (("RESTIC_PROXY", r"restic-proxy"), ("RESTIC", r"futo-org/restic")):
    m = re.search(r"^COPY\s+--from=(ghcr\.io/[^:\s]*" + pattern + r"):([^@\s]+)@(sha256:[0-9a-f]{64})\s+(\S+)\s+(\S+)",
                  dockerfile, re.M)
    found[key] = m
    for i, field in enumerate(("IMAGE", "TAG", "DIGEST", "PATH"), 1):
        emit(f"{key}_{field}", m.group(i) if m else "")
if bool(found["RESTIC"]) != bool(found["RESTIC_PROXY"]):
    sys.exit("Dockerfile: only one of restic / restic-proxy is copied; review the FUTO Backups packaging")
emit("HAS_FUTO", 1 if found["RESTIC"] else 0)
emit("HAS_NATIVE_CORE", 1 if (src / "native" / "native_core" / "NOTICES").is_file() else 0)
# The server's Rust image module (@immich/native-core, Immich 4.0 on; replaces sharp). It is built
# with the Rust release mise.lock names (installed through rustup there, so no URL or checksum).
NATIVE_NODE = src / "native" / "crates" / "native_core_node" / "package.json"
emit("HAS_NATIVE_NODE", 1 if NATIVE_NODE.is_file() else 0)
rust = tools.get("rust") or [{}]
emit("RUST_VERSION", rust[0].get("version", ""))
if NATIVE_NODE.is_file() and not re.fullmatch(r"\d+\.\d+\.\d+", out["RUST_VERSION"]):
    sys.exit(f"mise.lock: native/ needs Rust, but the rust version is {out['RUST_VERSION']!r}")

pkg = json.loads((src / "server" / "package.json").read_text())
emit("IMMICH_PKG_VERSION", pkg["version"])
emit("IMMICH_LICENSE_FIELD", pkg.get("license", ""))
emit("SHARP_RANGE", pkg.get("dependencies", {}).get("sharp", ""))

# PostgreSQL vector extensions: Immich refuses to start outside these version ranges, so
# they become versioned Debian dependencies (apt then refuses incompatible versions).
# The ranges are node-semver; Debian versions carry a revision (1.3.0-1), so each operator is
# translated for the whole upstream version: ">1.3" means ">= 1.4", "<=1.3" means "<< 1.4",
# a bare or "=1.3" means ">= 1.3, << 1.4" (a partial version covers everything below it).
def bump(v):
    parts = v.split(".")
    return ".".join(parts[:-1] + [str(int(parts[-1]) + 1)])


def debian_clauses(pkgname, rng):
    clauses = []
    for term in rng.split():
        t = re.fullmatch(r"(>=|<=|>|<|=)?(\d+(?:\.\d+){0,2})", term)
        if not t:
            sys.exit(f"{pkgname}: cannot translate version range '{rng}' into Debian dependencies")
        op, v = t.group(1) or "=", t.group(2)
        if op == ">=":
            clauses.append(f"{pkgname} (>= {v})")
        elif op == ">":
            clauses.append(f"{pkgname} (>= {bump(v)})")
        elif op == "<":
            clauses.append(f"{pkgname} (<< {v})")
        elif op == "<=":
            clauses.append(f"{pkgname} (<< {bump(v)})")
        else:
            clauses += [f"{pkgname} (>= {v})", f"{pkgname} (<< {bump(v)})"]
    return clauses


constants = (src / "server" / "src" / "constants.ts").read_text()
for key, const, pkgname in (("VCHORD", "VECTORCHORD_VERSION_RANGE", "postgresql-17-vchord"),
                            ("VECTOR", "VECTOR_VERSION_RANGE", "postgresql-17-pgvector")):
    m = re.search(rf"export const {const}\s*=\s*'([^']+)'", constants)
    if not m:
        sys.exit(f"server/src/constants.ts: {const} not found")
    emit(f"{key}_RANGE", m.group(1))
    emit(f"{key}_DEPENDS", ", ".join(debian_clauses(pkgname, m.group(1))))

# Extensions Immich's schema declares (its migrations create them; postgresql-setup must
# create them first, as several are not trusted extensions).
schema = (src / "server" / "src" / "schema" / "index.ts").read_text()
m = re.search(r"@Extensions\(\[([^\]]*)\]\)", schema)
if not m:
    sys.exit("server/src/schema/index.ts: @Extensions([...]) not found")
exts = sorted(re.findall(r"""['"]([^'"]+)['"]""", m.group(1)))
bad = [e for e in exts if not re.fullmatch(r"[a-z0-9_-]+", e)]
if not exts or bad:
    sys.exit(f"server/src/schema/index.ts: unexpected @Extensions list {exts}")
emit("DB_EXTENSIONS", " ".join(exts))

for k, v in out.items():
    print(f"{k}={shlex.quote(v)}")
