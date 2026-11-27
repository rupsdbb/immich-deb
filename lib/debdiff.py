#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Compare the contents of two .deb packages without unpacking them to disk.

  debdiff.py old.deb new.deb

Streams each package's data archive (dpkg-deb --fsys-tarfile) and hashes every member,
then reports files only in one package, files whose content or mode differ (grouped by
directory), and control-field differences.
"""
import collections
import hashlib
import re
import subprocess
import sys
import tarfile


def clean(name):
    """"./opt/x" -> "opt/x" (only the leading "./", so top-level dot-files keep their name)."""
    return (name[2:] if name.startswith("./") else name).lstrip("/")


def index(deb):
    p = subprocess.Popen(["dpkg-deb", "--fsys-tarfile", deb], stdout=subprocess.PIPE)
    out = {}
    with tarfile.open(fileobj=p.stdout, mode="r|") as tf:
        for m in tf:
            name = clean(m.name)
            if m.isfile():
                h = hashlib.sha256()
                f = tf.extractfile(m)
                for chunk in iter(lambda: f.read(1 << 20), b""):
                    h.update(chunk)
                out[name] = ("f", h.hexdigest(), m.mode & 0o7777)
            elif m.issym():
                out[name] = ("l", m.linkname, 0)
            elif m.islnk():
                out[name] = ("h", clean(m.linkname), m.mode & 0o7777)
    if p.wait() != 0:
        sys.exit(f"dpkg-deb --fsys-tarfile {deb} failed; the comparison would be incomplete")
    return out


def group(paths, depth=5):
    c = collections.Counter("/".join(re.sub(r"@[^/]+", "@*", x).split("/")[:depth]) for x in paths)
    return c.most_common(15)


def control(deb):
    txt = subprocess.run(["dpkg-deb", "-f", deb], capture_output=True, text=True, check=True).stdout
    fields, key = {}, None
    for line in txt.splitlines():
        if line[:1] in (" ", "\t") and key:
            fields[key] += "\n" + line
        elif ":" in line:
            key, val = line.split(":", 1)
            fields[key] = val.strip()
    return fields


old, new = sys.argv[1], sys.argv[2]
a, b = index(old), index(new)
only_old = sorted(set(a) - set(b))
only_new = sorted(set(b) - set(a))
content = [k for k in set(a) & set(b) if a[k][:2] != b[k][:2]]
mode = [k for k in set(a) & set(b) if a[k][:2] == b[k][:2] and a[k][2] != b[k][2]]
print(f"entries: old={len(a)} new={len(b)}  only-old={len(only_old)} only-new={len(only_new)} "
      f"content-differs={len(content)} mode-differs={len(mode)}")
for title, items in (("only in old", only_old), ("only in new", only_new),
                     ("content differs", content), ("mode differs", mode)):
    if items:
        print(f"--- {title}")
        for path, n in group(items):
            print(f"  {n:6d}  {path}")
ca, cb = control(old), control(new)
print("--- control fields that differ")
for k in sorted(set(ca) | set(cb)):
    if ca.get(k) != cb.get(k):
        va, vb = ca.get(k, "(absent)"), cb.get(k, "(absent)")
        if k == "Depends":
            sa = {x.strip() for x in va.split(",")}; sb = {x.strip() for x in vb.split(",")}
            print(f"  Depends: removed {sorted(sa - sb)} added {sorted(sb - sa)}")
        else:
            print(f"  {k}: {va[:80]!r} -> {vb[:80]!r}")
