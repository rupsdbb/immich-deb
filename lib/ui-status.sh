#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# State of the kit, its workspace, the repository and this machine, as one JSON object
# for the Cockpit page (cockpit/). Reads only; changes nothing; needs no privileges.
#
#   lib/ui-status.sh [repository-dir]      (default /srv/apt/immich)
set -uo pipefail

KIT=$(cd "$(dirname "$0")/.." && pwd)
CONFIG=0
if [ -f "$KIT/config.env" ]; then
  CONFIG=1
  # shellcheck source=config.env.example
  . "$KIT/config.env"
fi
export KIT CONFIG
export WS=${IMMICH_DEB_WORKSPACE:-${WORKSPACE:-$HOME/immich-deb-build}}
export REPO=${1:-/srv/apt/immich} DIST=${DIST:-trixie} REPO_KEY=${REPO_KEY:-} MAINTAINER=${MAINTAINER:-}
export ARCH; ARCH=$(dpkg --print-architecture)

# Facts that need a command; Python below only reads files.
export KIT_COMMIT="" KIT_DIRTY=0
if git -C "$KIT" rev-parse --git-dir >/dev/null 2>&1; then
  KIT_COMMIT=$(git -C "$KIT" log -1 --format='%h %cs %s' 2>/dev/null)
  [ -z "$(git -C "$KIT" status --porcelain 2>/dev/null)" ] || KIT_DIRTY=1
fi
export WS_LOCKED=0; [ -d "$WS" ] && ! flock -n "$WS/.lock" true 2>/dev/null && WS_LOCKED=1
export UI_BUILD; UI_BUILD=$(systemctl --user is-active immich-deb-build.service 2>/dev/null)
export TIMER_ENABLED; TIMER_ENABLED=$(systemctl --user is-enabled immich-deb-watch.timer 2>/dev/null)
export TIMER_NEXT; TIMER_NEXT=$(systemctl --user show immich-deb-watch.timer -p NextElapseUSecRealtime --value 2>/dev/null)
export TIMER_LAST; TIMER_LAST=$(systemctl --user show immich-deb-watch.timer -p LastTriggerUSec --value 2>/dev/null)
export LINGER; LINGER=$(loginctl show-user "$USER" -p Linger --value 2>/dev/null)
export SUDO_NOPASS=0; sudo -n true 2>/dev/null && SUDO_NOPASS=1
export HOST_IMMICH; HOST_IMMICH=$(dpkg-query -W -f='${Version}' immich 2>/dev/null)
export HOST_SERVICE; HOST_SERVICE=$(systemctl is-active immich.service 2>/dev/null)
export HOST_NAME; HOST_NAME=$(hostname)
export WS_FREE; WS_FREE=$(df -B1 --output=avail "$( [ -d "$WS" ] && echo "$WS" || echo "$HOME")" 2>/dev/null | tail -1 | tr -d ' ')

exec python3 -I - <<'PYEOF'
import functools, json, os, re, subprocess
from pathlib import Path

E = os.environ
ws, repo, arch = Path(E["WS"]), Path(E["REPO"]), E["ARCH"]

def kv(path):
    d = {}
    try:
        for line in path.read_text().splitlines():
            if "=" in line and not line.startswith("#"):
                k, v = line.split("=", 1)
                d[k] = v
    except OSError:
        pass
    return d

def deb_fields(name):
    m = re.match(r"^([a-z0-9.+-]+)_([^_]+)_([a-z0-9]+)\.deb$", name)
    return (m.group(1), m.group(2), m.group(3)) if m else (None, None, None)

def packages(directory):
    out = []
    if not directory.is_dir():
        return out
    for p in sorted(directory.glob("*.deb"), key=lambda p: p.stat().st_mtime, reverse=True):
        pkg, ver, a = deb_fields(p.name)
        st = p.stat()
        sha = Path(str(p) + ".sha256")
        lint = Path(str(p) + ".lintian")
        out.append({
            "file": str(p), "name": p.name, "package": pkg, "version": ver, "arch": a,
            "size": st.st_size, "mtime": int(st.st_mtime),
            "checked": sha.is_file(),
            "lintian": (lint.read_text().strip()[:2000] if lint.is_file() else None),
        })
    return out

def vcmp(a, b):  # Debian version order, as apt sees it
    if a == b:
        return 0
    return 1 if subprocess.run(["dpkg", "--compare-versions", a, "gt", b]).returncode == 0 else -1

def newest(versions):
    versions = [v for v in versions if v]
    return max(versions, key=functools.cmp_to_key(vcmp)) if versions else None

# The last build of this machine's architecture (state/<arch>/last.env); a workspace still in
# the older layout (state/last.env, LAST_VERSION) is read too, until its next build moves it.
last_env = ws / "state" / arch / "last.env"
if last_env.is_file():
    last = kv(last_env)
else:
    last_env = ws / "state" / "last.env"
    last = kv(last_env)
    if "LAST_VERSION" in last:
        last["LAST_UPSTREAM"] = last["LAST_VERSION"]
watch = kv(ws / "state" / "watch.env")

logs = []
if (ws / "logs").is_dir():
    for p in sorted((ws / "logs").glob("*.log"), key=lambda p: p.stat().st_mtime, reverse=True)[:12]:
        st = p.stat()
        logs.append({"file": str(p), "name": p.name, "size": st.st_size, "mtime": int(st.st_mtime)})
# The build leaves the diff of its last drift stop behind; a later successful build (which
# rewrites last.env) means it was dealt with.
drift = ws / "logs" / "upstream-drift.diff"
drift_open = (drift.is_file() and drift.stat().st_size > 0
              and not (last_env.is_file() and last_env.stat().st_mtime > drift.stat().st_mtime))

published = {}
release_date = None
dists = repo / "dists" / E["DIST"]
for a in ("amd64", "arm64"):
    pk = dists / "main" / f"binary-{a}" / "Packages"
    entries = []
    try:
        for block in pk.read_text().split("\n\n"):
            f = dict(re.findall(r"^([A-Za-z-]+): (.*)$", block, re.M))
            if f.get("Package"):
                entries.append({"package": f["Package"], "version": f.get("Version"),
                                "size": int(f.get("Size", 0) or 0)})
    except OSError:
        pass
    published[a] = entries
for a, entries in published.items():
    entries.sort(key=functools.cmp_to_key(lambda x, y: vcmp(x["version"], y["version"])), reverse=True)
newest_immich = {a: newest([e["version"] for e in entries if e["package"] == "immich"])
                 for a, entries in published.items()}
out_pkgs = packages(ws / "out")
for p in out_pkgs:
    p["published"] = any(e["package"] == p["package"] and e["version"] == p["version"]
                         for e in published.get(p["arch"], []))
    n = newest_immich.get(p["arch"])
    p["older_than_published"] = bool(n) and vcmp(p["version"], n) < 0
out_pkgs.sort(key=functools.cmp_to_key(lambda x, y: vcmp(x["version"], y["version"])), reverse=True)
host_immich = E["HOST_IMMICH"] or None
host_behind = bool(host_immich and newest_immich.get(arch)) and vcmp(newest_immich[arch], host_immich) > 0
try:
    m = re.search(r"^Date: (.*)$", (dists / "Release").read_text(), re.M)
    release_date = m.group(1) if m else None
except OSError:
    pass

print(json.dumps({
    "kit": {"path": E["KIT"], "commit": E["KIT_COMMIT"], "dirty": E["KIT_DIRTY"] == "1",
            "config": E["CONFIG"] == "1",
            "maintainer_set": bool(E["MAINTAINER"]) and "@example.org" not in E["MAINTAINER"]},
    "host": {"name": E["HOST_NAME"], "arch": arch, "immich": host_immich, "behind": host_behind,
             "service": E["HOST_SERVICE"] or None, "linger": E["LINGER"] == "yes",
             "sudo_nopass": E["SUDO_NOPASS"] == "1"},
    "workspace": {"path": str(ws), "exists": ws.is_dir(), "free": int(E["WS_FREE"] or 0),
                  "last_version": last.get("LAST_UPSTREAM"), "last_revision": last.get("LAST_REVISION"),
                  "locked": E["WS_LOCKED"] == "1", "ui_build": E["UI_BUILD"] or None,
                  "out": out_pkgs, "incoming": packages(ws / "out" / ".incoming"),
                  "logs": logs, "drift": str(drift) if drift_open else None},
    "watcher": {"tried": watch.get("TRIED"), "result": watch.get("TRIED_RESULT"),
                "timer": E["TIMER_ENABLED"] or None, "next": E["TIMER_NEXT"] or None,
                "last": E["TIMER_LAST"] or None},
    "repo": {"path": str(repo), "exists": (repo / "dists").is_dir(), "dist": E["DIST"],
             "key": E["REPO_KEY"] or None, "release_date": release_date, "published": published,
             "newest": newest_immich},
}))
PYEOF
