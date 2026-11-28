#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Detect changes in upstream build recipes that this kit re-implements by hand.

build-image-stack.sh mirrors immich-app/base-images' server build scripts, and
build-immich-deb.sh mirrors Immich's server/Dockerfile and workspace layout. The files the
build takes from base-images as they are (the library patches, server/policy.xml) are
included too, so a change to them is reviewed before it is built. If upstream
changes those recipes (new library, new flag, renamed package...), the kit must be
reviewed instead of silently building something different from upstream's images.

  drift.py snapshot <base-images-dir> <immich-src> <out-dir>    write a normalised snapshot
  drift.py compare  <reviewed-dir> <base-images-dir> <immich-src>
        exit 0 if identical to the reviewed snapshot, else print a diff and exit 3

Normalisation removes what legitimately changes every release and is consumed
automatically (image tags/digests, component revisions in sources/*.json).
"""
import difflib
import json
import re
import shutil
import sys
import tempfile
import tomllib
from pathlib import Path

WORKSPACE_PACKAGES = ["server", "web", "packages/cli", "packages/sdk",
                      "packages/plugin-sdk", "packages/plugin-core"]


def norm_dockerfile(text):
    text = re.sub(r"@sha256:[0-9a-f]{64}", "@<digest>", text)
    # image references: keep the repository, drop the tag
    text = re.sub(r"((?:ghcr\.io|docker\.io)?[a-z0-9./_-]+/[a-z0-9._-]+|node):[A-Za-z0-9._-]+@<digest>",
                  r"\1:<tag>@<digest>", text)
    return text


def snapshot(base, src, out):
    out = Path(out)
    # Only the two snapshot subdirectories are managed here; NOTICE/LICENSE files beside
    # them are left alone.
    for sub in ("base-images", "immich"):
        shutil.rmtree(out / sub, ignore_errors=True)
    (out / "base-images" / "sources").mkdir(parents=True)
    (out / "immich").mkdir(parents=True)
    bs = Path(base) / "server"
    (out / "base-images" / "server-Dockerfile").write_text(norm_dockerfile((bs / "Dockerfile").read_text()))
    for sh in sorted((bs / "sources").glob("*.sh")):
        shutil.copy(sh, out / "base-images" / "sources" / sh.name)
    # Used as they are (applied, or installed into the package), so their contents are part
    # of the review too: a changed patch or a loosened ImageMagick policy must not slip in.
    for patch in sorted((bs / "sources").glob("*-patches/*")):
        dest = out / "base-images" / "sources" / patch.parent.name / patch.name
        dest.parent.mkdir(exist_ok=True)
        shutil.copy(patch, dest)
    policy = bs / "policy.xml"
    (out / "base-images" / "server-policy.xml").write_text(
        policy.read_text() if policy.exists() else "MISSING\n")
    comps = sorted(p.stem for p in (bs / "sources").glob("*.json"))
    patches = sorted(str(p.relative_to(bs / "sources")) for p in (bs / "sources").glob("*-patches/*"))
    (out / "base-images" / "components").write_text("\n".join(comps + patches) + "\n")
    src = Path(src)
    (out / "immich" / "server-Dockerfile").write_text(norm_dockerfile((src / "server" / "Dockerfile").read_text()))
    names, scripts, wsdeps = [], [], []
    for rel in WORKSPACE_PACKAGES:
        pj = src / rel / "package.json"
        if not pj.exists():
            names.append(f"{rel}: MISSING")
            continue
        d = json.loads(pj.read_text())
        names.append(f"{rel}: {d.get('name')}")
        for k, v in sorted(d.get("scripts", {}).items()):
            if k == "build" or k.startswith("build:") or k in ("postinstall", "prepare", "install"):
                scripts.append(f"{rel}: {k} = {v}")
        for section in ("dependencies", "optionalDependencies", "peerDependencies"):
            for dep, spec in sorted(d.get(section, {}).items()):
                if str(spec).startswith("workspace:"):
                    wsdeps.append(f"{rel}: {section} {dep} {spec}")
    (out / "immich" / "workspace-packages").write_text("\n".join(names) + "\n")
    (out / "immich" / "build-scripts").write_text("\n".join(scripts) + "\n")
    (out / "immich" / "workspace-deps").write_text("\n".join(wsdeps) + "\n")

    # mise: which tools exist (versions are read from mise.lock on every build, so only the
    # set of tool names matters here) and the install/build tasks the build re-implements.
    tools, tasks = [], {}
    for rel in ["."] + WORKSPACE_PACKAGES:
        mt = src / rel / "mise.toml"
        if not mt.exists():
            continue
        cfg = tomllib.loads(mt.read_text())
        tools += [f"{rel}: {name}" for name in sorted(cfg.get("tools", {}))]
        for tname, tdef in sorted(cfg.get("tasks", {}).items()):
            if tname in ("install", "build", "plugins") or tname.startswith(("sdk", "plugin")):
                tasks[f"{rel}:{tname}"] = tdef
    (out / "immich" / "mise-tools").write_text("\n".join(tools) + "\n")
    (out / "immich" / "mise-tasks").write_text(json.dumps(tasks, indent=2, sort_keys=True) + "\n")


def files(root):
    root = Path(root)
    return {str(p.relative_to(root)): p.read_text() for sub in ("base-images", "immich")
            for p in sorted((root / sub).rglob("*")) if p.is_file()}


def compare(reviewed, base, src):
    with tempfile.TemporaryDirectory() as tmp:
        snapshot(base, src, tmp)
        a, b = files(reviewed), files(tmp)
    changed = False
    for name in sorted(set(a) | set(b)):
        if a.get(name) != b.get(name):
            changed = True
            sys.stdout.writelines(difflib.unified_diff(
                a.get(name, "").splitlines(True), b.get(name, "").splitlines(True),
                f"reviewed/{name}", f"upstream/{name}"))
    sys.exit(3 if changed else 0)


if __name__ == "__main__":
    if len(sys.argv) == 5 and sys.argv[1] == "snapshot":
        snapshot(*sys.argv[2:])
    elif len(sys.argv) == 5 and sys.argv[1] == "compare":
        compare(*sys.argv[2:])
    else:
        sys.exit(__doc__)
