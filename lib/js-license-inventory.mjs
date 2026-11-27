#!/usr/bin/env node
// SPDX-License-Identifier: GPL-3.0-or-later
// Emit a TSV inventory of every real npm package under the given roots.
// One row per unique name@version: name, version, declared licence, licence file(s), first path seen.
// "Real" = a package.json with name+version whose directory sits directly in a
// node_modules dir (node_modules/<name> or node_modules/@scope/<name>), which
// skips the nested sub-build/fixture manifests that inherit their owner's licence.
import fs from 'node:fs';
import path from 'node:path';

const roots = process.argv.slice(2);
if (!roots.length) {
  console.error('usage: js-license-inventory.mjs <dir> [<dir>...]');
  process.exit(2);
}

const seen = new Map();
const LICENSE_RE = /^(licen[cs]e|copying|notice|unlicense)(\.|-|$)/i;

function isPackageDir(dir) {
  const parent = path.basename(path.dirname(dir));
  if (parent === 'node_modules') return true;
  return parent.startsWith('@') && path.basename(path.dirname(path.dirname(dir))) === 'node_modules';
}

function declared(pkg) {
  if (typeof pkg.license === 'string') return pkg.license;
  if (pkg.license && typeof pkg.license.type === 'string') return pkg.license.type;
  if (Array.isArray(pkg.licenses)) {
    const t = pkg.licenses.map((l) => (typeof l === 'string' ? l : l && l.type)).filter(Boolean);
    if (t.length) return t.length > 1 ? `(${t.join(' OR ')})` : t[0];
  }
  return 'UNSPECIFIED';
}

function walk(dir, root) {
  let entries;
  try {
    entries = fs.readdirSync(dir, { withFileTypes: true });
  } catch {
    return;
  }
  if (entries.some((e) => e.name === 'package.json' && e.isFile()) && isPackageDir(dir)) {
    try {
      const pkg = JSON.parse(fs.readFileSync(path.join(dir, 'package.json'), 'utf8'));
      if (pkg.name && pkg.version) {
        const key = `${pkg.name}@${pkg.version}`;
        if (!seen.has(key)) {
          const files = entries.filter((e) => e.isFile() && LICENSE_RE.test(e.name)).map((e) => e.name);
          seen.set(key, [pkg.name, pkg.version, declared(pkg), files.join(',') || '-', path.relative(root, dir)]);
        }
      }
    } catch {
      /* unreadable manifest: ignore */
    }
  }
  for (const e of entries) {
    if (e.isDirectory() && !e.isSymbolicLink()) walk(path.join(dir, e.name), root);
  }
}

for (const r of roots) walk(path.resolve(r), path.resolve(r, '..'));

const rows = [...seen.values()].sort((a, b) => a[0].localeCompare(b[0]) || a[1].localeCompare(b[1]));
const clean = (s) => String(s).replace(/[\t\n]/g, ' ');
process.stdout.write('# name\tversion\tdeclared-license\tlicense-files\tpath\n');
for (const r of rows) process.stdout.write(r.map(clean).join('\t') + '\n');

const counts = new Map();
for (const r of rows) counts.set(r[2], (counts.get(r[2]) || 0) + 1);
console.error(`${rows.length} unique packages`);
for (const [k, v] of [...counts].sort((a, b) => b[1] - a[1])) console.error(`${String(v).padStart(5)}  ${k}`);
const noFile = rows.filter((r) => r[3] === '-').length;
console.error(`${noFile} packages without a licence file in their directory`);
