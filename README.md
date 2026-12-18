# immich-deb

[![CI](https://github.com/rupsdbb/immich-deb/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/rupsdbb/immich-deb/actions/workflows/ci.yml)
[![Immich](https://img.shields.io/badge/dynamic/yaml?url=https%3A%2F%2Fraw.githubusercontent.com%2Frupsdbb%2Fimmich-deb%2Fmain%2F.github%2Fworkflows%2Fci.yml&query=%24.env.IMMICH_VERSION&label=Immich&color=4250af&logo=immich&logoColor=white)](https://github.com/immich-app/immich/releases)

Build and publish a native (Docker-free) Debian 13 package of [Immich](https://immich.app)
from any upstream release tag, for your own APT repository.

```sh
cp config.env.example config.env && $EDITOR config.env    # once: set MAINTAINER
./build-immich-deb.sh 3.4.2 --check                         # preflight (first run installs build tools)
./build-immich-deb.sh 3.4.2                                 # build (from scratch or as an upgrade)
./publish-immich-deb.sh --init --url file:///srv/apt/immich \
    ~/immich-deb-build/out/immich_3.4.2-1_amd64.deb         # first time: creates the repository
sudo cp /srv/apt/immich/immich.sources /etc/apt/sources.list.d/   # this machine as a client
sudo apt update && sudo apt install immich
```

Later releases: build the new version, publish it without `--init`, then `sudo apt upgrade`
on the clients (see [Releasing a new version](#releasing-a-new-version)). The same can be
done from a browser with the [Cockpit page](#web-interface-cockpit).
`watch-immich-releases.sh` can do the building daily, leaving the publishing to you (see
[Watching for new releases](#watching-for-new-releases)).

The package installs Immich under `/opt/immich` with its own Node.js, Jellyfin FFmpeg, a
libvips image stack (HEIC/HEVC, JPEG XL, camera RAW) and, from Immich 3.4.0, restic for FUTO
Backups. It runs Immich as the `immich` system user via `immich.service` and uses Debian's
PostgreSQL 17 with VectorChord and Valkey. Machine learning (faces, smart search, OCR) is off
by default because the ML service is not packaged; `README.Debian` in the installed package
explains how to enable it.

> **Read [Licensing](#licensing) before sharing packages you build.** The build scripts are
> free software; the packages they produce contain components whose licences restrict
> redistribution.

## Requirements

- Debian 13 (trixie) on **amd64 or arm64** (builds are native: build each architecture on
  a machine of that architecture), 2+ CPUs and 4 GB RAM.
- Disk: about 10 GB free for the workspace. After a first build it holds about 4.5 GB, and
  4–5 GB after `--prune 1` (the pnpm download store is kept and grows a little with each
  release). Each build adds a ~235 MB package to `out/` and each published version ~235 MB
  to the repository; neither is pruned automatically (see `--prune` and `--prune-pool`).
  Nothing in the workspace is unique: deleting it only makes the next build start from scratch.
- Time, measured on 2-vCPU, 4 GB VMs: a first build took 36–45 minutes (image stack 18–22,
  application 3–7, packaging 4, Lintian 6–7). Building a new Immich version reuses the
  cached components: about 13 minutes when only the application changed, about 35 when the
  release also moved to a new base image (the image stack is recompiled; 3.3.6 → 3.4.0 did).
  Rebuilding with changed packaging only takes about 11 minutes. An arm64 first build in a
  QEMU-emulated VM (TCG, 4 vCPUs, on an amd64 host) took about 8 hours before Lintian (image
  stack 5.5 h, application 45 min), and Lintian alone ran for more than 8 hours there without
  finishing; on such a VM, build with `--no-lintian` and run Lintian on an amd64 machine
  instead (it reads arm64 packages too: 7.5 minutes for the same package). Real arm64
  hardware (a Raspberry Pi 4/5) has not been timed yet.
- Unprivileged user namespaces (`unshare -rm`), enabled by default on Debian.
- A user with working `sudo` (both scripts install missing tools with `apt-get`;
  publishing writes the repository with `sudo install`). On Debian, `sudo` is not set up if
  a root password was given during installation.
- Network access to a Debian mirror, GitHub (github.com, codeload.github.com,
  raw.githubusercontent.com and its release downloads), ghcr.io, nodejs.org,
  registry.npmjs.org, gitlab.freedesktop.org, download.geonames.org and (for publishing)
  repo.pigsty.io.
- To serve the repository to other machines: a web server for `/srv/apt` (not set up by
  this kit). A single machine can use `--url file:///srv/apt/immich` instead.

Clients need nothing beyond Debian and this repository: the package's dependencies come
from Debian (PostgreSQL 17, pgvector, Valkey, …) except VectorChord
(`postgresql-17-vchord`), which Debian does not ship. `publish-immich-deb.sh --init` (and
`--mirror`) copies it into the repository from the Pigsty repository, after verifying
Pigsty's signed index against the key fingerprint pinned in `config.env`
(`MIRROR_*` settings); only that key is trusted, even if Pigsty's key file holds others.
The signed index must also be for the right suite, unexpired, and not older than the one
mirrored last time (its date is kept in the repository's `.mirror-state/`), so an old
signed index cannot be replayed.

## build-immich-deb.sh

`build-immich-deb.sh <version> [--check] [--revision N] [--message TEXT] [--workspace DIR]
[--no-lintian] [--clean] [--accept-upstream] [--prune N]`

Releases from 3.3.x on are supported. Components a release does not have are left out
of its package and its documentation: FUTO Backups (restic, restic-proxy and
`@futo-org/backups-orchestrator-api`) and the `native_core` notices first appear in 3.4.0.

Everything the package contains is derived from the Immich source at tag `v<version>`:

| Pinned by Immich | Read from | Used for |
|---|---|---|
| Node.js, pnpm | `mise.lock` (URL + SHA-256) | build and bundled runtime |
| extism, extism-js, binaryen | `mise.lock` | building the core plugin (WASM) |
| Jellyfin FFmpeg | `mise.lock` | bundled `/opt/immich/runtime/ffmpeg` |
| restic, restic-proxy (3.4.0+) | `server/Dockerfile` image digests (pulled from ghcr.io) | bundled `/opt/immich/runtime/restic` |
| base-server-prod image | `server/Dockerfile` → image label → `immich-app/base-images` commit | libvips/libheif/libjxl/LibRaw/ImageMagick/jpegli revisions and patches, reverse-geocoding data |

Node.js, pnpm, extism, binaryen and FFmpeg are verified against the SHA-256 in `mise.lock`,
the restic images against their registry digests, the image-stack sources by their git
commit, and npm packages against `pnpm-lock.yaml`. Not pinned: the reverse-geocoding data,
which base-images itself downloads unversioned from geonames.org (it changes daily; the
copy is cached per base-images revision and its checksums are stored in the package as
`/opt/immich/build/geodata/SOURCE-SHA256SUMS` and in the `.buildinfo` file), and the licence
texts copied into the package documentation.

**From scratch or upgrade.** The workspace (`WORKSPACE` in `config.env`) caches each
component by its pin:

```
cache/      downloads (by sha256) and the pnpm store
tools/      node-<v>, pnpm-<v>, extism-<v>, extism-js-<v>, binaryen-<v>
src/        immich-<v> checkouts, base-images-<rev>, image-stack sources
build/      app-<v>, ffmpeg-<v>, restic-<digest>, imagestack-<rev> (+ sharp bindings),
            geodata-<rev>, docs-...
stage/      staging tree (assembled for each build, deleted once the package is built)
out/        immich_<v>-<rev>_<arch>.deb (+ .sha256, .buildinfo, .lintian, .provenance.json);
            a package is built and checked in out/.incoming/ and moved here only after
            every check
state/      per architecture (state/<arch>/): changelog, component list and last build
            (version, revision, input fingerprint); a workspace in the older layout
            (state/last.env) is moved on its next build
xdg/, tmp/  private HOME, config, caches and temporary files of the build
logs/
```

An empty workspace builds everything; the image stack alone took 18 minutes on 2 vCPUs.
Building a newer version in the same workspace reuses every component whose pin did not
change, typically leaving only the application build, and continues the Debian changelog
with an entry listing the component changes.

**Debian revision** (unless `--revision` is given): `1` for a new upstream version; the same
revision again if nothing that goes into the package changed; previous + 1 when the same
upstream version is rebuilt with different inputs (upstream pins, `packaging/`, the build
script and the `lib/` files it uses, and the package settings in `config.env`: `MAINTAINER`,
`DIST`, `COPYRIGHT_YEARS`, `STATIC_DEPENDS`). Publishing settings (`REPO_KEY`, `MIRROR_*`),
the publishing, comparison, drift, smoke-test and workspace-pruning helpers, and comment lines
of the build script (its help text) do not count. Builds are
reproducible: every timestamp is the changelog date, so rebuilding identical inputs gives a
byte-identical package, which the publish script accepts as already published. A new
changelog entry is dated now, or from `SOURCE_DATE_EPOCH` if it is set (CI sets the kit
commit's date); an entry is never dated before the one it follows (then one second after
it). The package's changelog holds every earlier entry of its workspace, so builds of the
same kit commit in different workspaces give the same package when they also share the
build history: the same releases built in the same order with the same `SOURCE_DATE_EPOCH`,
as in CI's two workspaces, or both from empty workspaces. A workspace with a different
history gives a different (equally valid) package.

Each package gets `<deb>.provenance.json` next to it: the package's checksum and date, the
upstream release, tag, commit and base-images commit it was built from, the bundled
component versions and image digests, the geodata checksums, and the kit commit (marked
`-dirty` for uncommitted changes) with a checksum of the build inputs.

The cached application build and image stack also record the recipe that built them (the
application-build commands in the build script, comment lines aside, and
`lib/build-image-stack.sh`); when that recipe changes they are rebuilt, not reused.

Other options: `--clean` deletes this version's application build and its packages in
`out/` before building. `--prune N` keeps the N newest versions: their sources, application
builds, the newest package of each in `out/` (older revisions are deleted), and the tools,
FFmpeg, restic, image-stack, geodata builds and downloads they use. Everything else in the
workspace is deleted, including interrupted clones and the image-library sources in
`src/image-stack`, which are fetched again only if the image stack is rebuilt (the pnpm store
is left alone). `--message` adds a changelog line and therefore needs a new revision.
A version older than the last one built in a workspace is refused (older packages stay
available from the repository pool). Only fully built and checked packages ever appear in
`out/`: an interrupted build leaves at most a partial file in `out/.incoming/` (cleared by
the next build), and a build that fails Lintian leaves only its `.lintian` report.

The image stack is compiled with prefix `/opt/immich/runtime/vips` inside an unprivileged
mount namespace, so building never touches `/opt`, even where Immich is installed.

Over SSH, start long builds with `nohup` or in tmux: a dropped connection otherwise kills
them. A killed build is simply run again with the same command; it builds the same revision.

## publish-immich-deb.sh

`publish-immich-deb.sh [--init] [--url URL] [--key-name NAME] [--mirror] [--repo DIR]
[--dist NAME] [--component NAME] [--arches LIST] [--key FPR] [--keyring FILE] [--replace]
[--unchecked] [--prune-pool N] [file.deb ...]`

Copies packages into `pool/`, regenerates `Packages` for each architecture, writes `Release`
and signs it (`InRelease`, `Release.gpg`). Nothing in the repository changes until the
signature verifies against apt's keyring for the repository. Indexes are also published by
hash (`Acquire-By-Hash`, under both `by-hash/SHA256` and `by-hash/SHA512`: `Release` lists
both and apt asks for the strongest) and the signed `Release` goes last, so clients never see a mix of
old and new files, and every file is written under a temporary name and renamed into place,
so nobody reads a half-written one. It refuses to overwrite a pool file with different
content unless `--replace` is given: clients that already downloaded a version reject a
changed file under the same version, so bump the revision instead. It also refuses a `.deb`
that does not read back completely (a truncated copy passes `dpkg-deb --info`, so the whole
archive is read), whose architecture the repository does not index, or that does not match
the `.sha256` file next to it. That file is also required: the build writes it only after
its checks passed (the smoke test, and Lintian unless built with `--no-lintian`), so a `.deb`
without it (the package of a failed build, left in `out/.incoming/`, or one copied without its
`.sha256`) is refused unless `--unchecked` is given. Packages mirrored by `--init` or
`--mirror` (VectorChord) need none: they are verified against the mirror's pinned signing
key instead. It refuses to publish a repository in
which no version of a package it provides (VectorChord) satisfies the newest `immich`'s dependency on it, as
mirroring a VectorChord outside Immich's range or `--prune-pool` could otherwise leave.
Only one publish per repository runs at a time (from any user or copy of the kit), and it
warns when the signing key, or the subkey that signs, expires within 180 days. With no
`.deb` arguments it only re-signs.

## Setting up a repository

On the machine that will serve the repository, once:

```sh
./publish-immich-deb.sh --init --url http://<repository-host>/immich
```

`--init` is idempotent: run again without `--url`, it keeps the URL clients were given; run
again with a new `--url` (the server moved to another address), it rewrites the client file
`immich.sources` and keeps the same signing key, and clients fetch that file again. It:

1. creates `/srv/apt/immich/{pool,dists}` (change with `--repo`);
2. uses the key in `REPO_KEY` (`config.env`), or generates a **passphrase-less** signing key
   (so publishing can run unattended; protect that account) and writes its fingerprint to
   `config.env`;
3. installs the public key as `/etc/apt/keyrings/immich-archive-keyring.gpg` on this
   machine (the publisher verifies every signature against it). It refuses if that file
   already holds a different key;
4. puts the public key and a ready `immich.sources` into the repository root, so clients
   can fetch both;
5. mirrors VectorChord (see [Requirements](#requirements)) into the pool;
6. signs the indexes and prints the client commands.

Run `./publish-immich-deb.sh --mirror` later to pick up a newer VectorChord within the
`MIRROR_PACKAGES` version pattern.

It does not configure a web server: serve `/srv/apt` over HTTP so that the `--url` points
at the repository directory (nginx: `location /immich/ { alias /srv/apt/immich/; }`).

On each client:

```sh
sudo install -d /etc/apt/keyrings
curl -fsSL http://<repository-host>/immich/immich-archive-keyring.gpg | sudo tee /etc/apt/keyrings/immich-archive-keyring.gpg >/dev/null
echo "<checksum>  /etc/apt/keyrings/immich-archive-keyring.gpg" | sha256sum -c || sudo rm /etc/apt/keyrings/immich-archive-keyring.gpg
curl -fsSL http://<repository-host>/immich/immich.sources | sudo tee /etc/apt/sources.list.d/immich.sources >/dev/null
sudo apt update && sudo apt install immich
```

The client trusts the repository because the key it fetched matches the signatures, and
plain HTTP does not authenticate the key itself. So `--init` prints these commands with the
key's SHA-256 checksum filled in: copy them from the publisher's terminal (not from a web
page served by the repository host), and the `sha256sum -c` line removes a key that was
swapped on the way. The checksum changes when the key's expiry is extended; run `--init`
again for the current one.

## Both architectures (amd64 and arm64)

The build script builds for the machine it runs on (`dpkg --print-architecture`), taking the
matching Node.js, pnpm, FFmpeg, restic and native modules from the same upstream pins. To serve
both architectures from one repository:

1. build on an amd64 machine and on an arm64 machine (e.g. a Raspberry Pi 4/5 with Debian 13).
   Each workspace numbers its own revisions, so a first build on the Pi is `-1` even when
   amd64 is already at `-5`. Pass the amd64 revision explicitly (`--revision 5`) so both
   architectures carry the same package version and mixed clients upgrade together;
2. copy the arm64 `.deb` to the repository host and publish both there:

   ```sh
   scp pi:immich-deb-build/out/immich_3.4.2-5_arm64.deb{,.sha256} .
   ./publish-immich-deb.sh ~/immich-deb-build/out/immich_3.4.2-5_amd64.deb immich_3.4.2-5_arm64.deb
   ```

The repository indexes amd64 and arm64, VectorChord is mirrored for both (`MIRROR_ARCHES`), and
the client `immich.sources` does not pin an architecture, so every client installs its own.

Status: an arm64 package (3.4.2-1, built before the service sandbox and the ImageMagick
policy were added) was built in a QEMU-emulated Debian 13 arm64 VM. It passed the smoke test and
Lintian (run on amd64), installed from the VM's own repository in 39 minutes, and ran Immich as
an aarch64 binary. JPEG and HEIC uploads got thumbnails and previews, and Immich came back on
its own after a reboot. The first start under emulation spent about 25 minutes importing the
reverse-geocoding data before the job queue ran. No arm64 package has been built or run on
real arm64 hardware yet.

## Releasing a new version

```sh
./build-immich-deb.sh 3.5.0 --check      # preflight: spots upstream changes early
./build-immich-deb.sh 3.5.0              # ~13 min when only the application changed
./publish-immich-deb.sh ~/immich-deb-build/out/immich_3.5.0-1_amd64.deb
```

Clients then run `sudo apt update && sudo apt upgrade`. If the build stops on an upstream
recipe change, see the drift guard under [Safeguards](#safeguards). To change only the
packaging of the version already published, rebuild it: it gets the next revision, which
apt treats as an upgrade.

## Watching for new releases

`watch-immich-releases.sh` asks GitHub for the latest Immich release and, when it is newer
than the last package built in the workspace, runs `build-immich-deb.sh` for it. It never
publishes: a successful build waits in `out/` until you have tested it and published it
yourself, so a release reaches your clients only when you decide.

```sh
./watch-immich-releases.sh --check        # report only (exit 4 if a newer release exists)
./watch-immich-releases.sh                # build it if there is one (with --prune 2)
./watch-immich-releases.sh -- --prune 3   # options after -- go to build-immich-deb.sh
```

It builds only when a release newer than the last build appears, about one build per Immich
release; on other days it only asks GitHub and stops. Its builds run with `--prune 2` by
default (keep the two newest versions in the workspace, each with its newest package in
`out/`; older ones stay in the repository's pool once published), so unattended builds do not
fill the disk; options after `--` replace that default, and a bare `--` passes none. Give
`--workspace` before `--` (it is refused after it), so that the watcher's lock and state
are in the workspace the build uses.

Each release is tried once. A build that fails, or stops because upstream recipes changed
or is a release not yet reviewed (exit 3: read the release notes and any diff, then
`build-immich-deb.sh <version> --accept-upstream`), is not
repeated every day; `--retry` tries it again, and building it yourself or a newer release
supersedes it. A run that finds another build going on in the workspace leaves it and
tries next time. `--min-age HOURS` waits until a release has been out that long, so that a
quick follow-up fix release can replace it. The build log is in
`logs/watch-<version>-<date>.log`; set `WATCH_NOTIFY` in `config.env` (or `--notify CMD`) to
receive the report of each build on a command's standard input, for example
`mail -s immich-deb you@example.org`.

To run it daily as a systemd user service of the build account (`systemd/` holds the units;
they expect the kit in `~/immich-deb`, so edit `ExecStart=` if it is elsewhere):

```sh
mkdir -p ~/.config/systemd/user
cp systemd/immich-deb-watch.service systemd/immich-deb-watch.timer ~/.config/systemd/user/
systemctl --user daemon-reload && systemctl --user enable --now immich-deb-watch.timer
sudo loginctl enable-linger "$USER"     # run the timer also while you are not logged in
journalctl --user -u immich-deb-watch   # reports
```

`tests/watch-test.sh` checks the watcher's decisions without network access or a real build:
it feeds it a simulated GitHub answer and replaces the build and publish scripts with
stand-ins (successful, failed and drift-stopped builds, retries, locks, option handling, and
that it never publishes).

The build installs missing build tools with `sudo apt-get`, which an unattended run cannot
do if `sudo` needs a password: run one build by hand first (or after a kit update that adds
build dependencies). A build uses the machine's CPUs for 15–45 minutes on amd64 (the timer
runs it at low CPU and I/O priority) and needs the workspace's free disk space.

## Web interface (Cockpit)

`cockpit/` is a page for [Cockpit](https://cockpit-project.org), Debian's web console, so the
whole cycle can be run from a browser without the commands above: see whether a new Immich
release is out, build it and follow the build, publish a package, update VectorChord, remove
old versions from the repository, turn the daily automatic builds on or off, and update
Immich on the build machine itself. Every step that changes something asks first and says
what it will do; publishing shows the version clients will be offered.

Install it once on the build machine, as the user who builds:

```sh
sudo apt install cockpit
mkdir -p ~/.local/share/cockpit
ln -s ~/immich-deb/cockpit ~/.local/share/cockpit/immich-deb    # a link, so it finds the kit
```

Then open `https://<build-machine>:9090`, log in with that user's account and choose
**Immich packages**. Cockpit is reachable from the whole network on port 9090; limit that
with a firewall if needed.

The page runs everything as the logged-in user, through the kit's own scripts (it adds no
logic of its own). Where a script uses `sudo` (installing build tools, writing the
repository, `loginctl`, `apt-get`), sudo's password prompt appears as a dialog and the
password goes to sudo only. Builds run as the systemd user unit `immich-deb-build.service`
and log to `logs/ui-build-<version>-<date>.log`, so they continue when the page is closed,
but stop when your last session ends unless "Keep running when logged out" (`loginctl
enable-linger`) is on; the page offers to turn that on. Before a build starts, a preflight
(`--check`) runs; for a release not yet reviewed, the page links its release notes (and shows
the recipe diff, if any), and if upstream recipes changed, it shows the diff; either is
accepted (`--accept-upstream`) only after a warning that this is a review of the kit. The repository
folder defaults to `/srv/apt/immich` and can be changed on the page (stored in the browser).
`lib/ui-status.sh` collects what the page shows, as JSON. The page follows Cockpit's look
(PatternFly's colours, Cockpit's Red Hat fonts, its light/dark setting) with a small style
sheet of its own, without bundling PatternFly.

## On the client

`apt install immich` creates the `immich` system user, an `immich` database (with its
extensions, VectorChord added to `shared_preload_libraries` in `conf.d/immich-vchord.conf`,
merged with any libraries already listed, and PostgreSQL restarted once) in Debian's
PostgreSQL 17 `main` cluster, and starts `immich.service` on port 2283. Photos and videos go
to `/var/lib/immich/media` (`IMMICH_MEDIA_LOCATION` in `immich.env`; created on the first
installation only; later upgrades never change its owner, permissions or mount; an
installation from an early revision keeps `/data/immich`, which its `immich.env` names, and
gets a sandbox drop-in for it), settings to `/etc/immich/immich.env` (older revisions used
`/opt/immich/config`; the upgrade moves the folder there), logs to the
journal (`journalctl -u immich`). `pigz` is recommended (installed by default): Immich's own
nightly database backups use it for faster compression when it is present. When PostgreSQL
or Valkey restarts, including during their own package updates and unattended security
updates, Immich follows: it stops with them and starts again with them. `apt remove` stops
Immich and keeps everything else; `apt purge` also keeps the media directory, the configuration
and the database, which hold your library (installing again later checks and dumps that
database like an upgrade, using the release Immich recorded in it). The package always uses
the PostgreSQL 17 `main` cluster, also when an older cluster from a Debian 12 upgrade is
still present, and writes that cluster's port into `immich.env`. Immich runs in a systemd
sandbox (read-only filesystem except the media directory, no capabilities,
system-call filter; a media directory outside `/var/lib/immich/media` gets a `ReadWritePaths` drop-in
from postinst), and the bundled ImageMagick uses Immich's hardened `policy.xml`, so an uploaded
file cannot make it run programs or fetch URLs. Machine learning, the sandbox, upgrades and
rollback: `/usr/share/doc/immich/README.Debian`.

Immich's administration commands (forgotten admin password, list users, password or OAuth
login on or off, maintenance mode) run with `sudo immich-admin <command>`; `sudo immich-admin
--help` lists them, `man immich-admin` explains them. The `immich` user is added to the
`render` and `video` groups at installation, so hardware transcoding (VAAPI, Quick Sync) needs
no manual `adduser`. As in Immich's Docker image, the server runs on the mimalloc allocator
(`libmimalloc3`, a dependency) and sizes Node's thread pool to the CPU count.

HTTPS: Immich listens on port 2283 without TLS. With nginx installed (`Suggests`, so it is
never pulled in by an upgrade), one command issues a certificate from a CA your devices
already trust, such as mkcert's, and enables an nginx site for it:

```sh
sudo apt install nginx
sudo immich-nginx setup-tls --name photos.home \
    --ca "$(mkcert -CAROOT)/rootCA.pem" --ca-key "$(mkcert -CAROOT)/rootCA-key.pem"
```

`--name` is the host name or IPv4 address you open Immich with. Renewal is manual
(`sudo immich-nginx renew`, before the 397 days run out) unless you add `--timer` for a daily
timer. Or bring your own certificate: `TLS_CERT`/`TLS_KEY` in `/etc/immich/nginx.env`,
then `sudo immich-nginx enable`. The site proxies websockets, passes uploads of any size
straight through, redirects HTTP to HTTPS and sends HSTS; `enable` refuses a missing,
expired or mismatched certificate (and refuses without `openssl`, rather than skip those
checks) and never overwrites a site file it did not write, nor an `immich` link in
`sites-enabled` that points elsewhere (it restores the previous link if nginx rejects the
site). `status` shows the days left and
the pair in use.

Better: keep your root CA key off the server. Make an intermediate CA for it (signed by your
root, `pathlen:0`), and give that to `setup-tls --ca` / `--ca-key`, with the root certificate
as `--root` (required; each new certificate is checked up to it as devices check it, path
length and name constraints included, before anything changes, and the root is recorded for
renewals). The site then serves the certificate plus the intermediate (`--chain` adds more),
and your devices still trust only the root. mkcert's root can't do this: it is made with
`pathlen:0`, so devices reject anything below an intermediate of it (`setup-tls` refuses with
"path length constraint exceeded"). A stolen server then gives away only the intermediate,
which you can stop using.

Each issued pair goes into its own directory under `/etc/immich/tls/versions/`, taken into use
by switching one `current` symlink (`fullchain.pem` and `privkey.pem` stay where `nginx.env`
names them, as links into it): a crash never pairs a new key with an old certificate, a pair
nginx rejects is switched back and deleted, only the pair in use is kept, and the timer and a
manual run never interleave (a lock). Certificates from older package versions are moved into
this layout by the next `renew` or `setup-tls`, never by the upgrade itself; until then they
keep working.

Before `setup-tls`, check `/etc/immich/nginx.env` (written once, never changed by upgrades):

| Setting | Default | Change it when |
|---|---|---|
| `SERVER_NAME` | empty | always, or pass `--name` to `setup-tls`, which sets it to that one name (the certificate covers only it) |
| `LISTEN_HTTPS`, `LISTEN_HTTP` | `443`, `80` (every address) | the machine has more than one network (a router above all): use the LAN address, e.g. `192.168.1.2:443`; empty `LISTEN_HTTP` means no redirect |
| `TLS_CERT`, `TLS_KEY` | `/etc/immich/tls/…` | you bring your own certificate (then `enable` instead of `setup-tls`) |
| `HSTS_MAX_AGE`, `MAX_BODY` | one year, `50000M` | rarely |

A site named `immich` that you wrote yourself is never overwritten: move
`/etc/nginx/sites-available/immich` and its link in `sites-enabled` aside first. Running
`setup-tls` again without `--timer` does not turn an enabled timer off:
`sudo systemctl disable --now immich-tls-renew.timer`. Set Administration → Settings → Server →
External domain to the HTTPS address so shared links use it.

Settings: `immich.env` is written once and never changed by upgrades (not a conffile, so
an upgrade never stops to ask about it). Each upgrade warns about `IMMICH_*`, `DB_*` and
`REDIS_*` settings in it that the new release does not know (renamed, retired or misspelt;
Immich ignores them silently); `sudo /usr/libexec/immich/check-settings` checks by hand. The
build takes the known names from the release itself (its environment schema, the variables
its server and start script read) and stops if that schema moves.

## Signing key

`--init` generates the key in the publishing user's `~/.gnupg` with no passphrase and a
5-year expiry, and records its fingerprint as `REPO_KEY` in `config.env`. **Back up
`~/.gnupg` and `config.env`**: with the key lost, every client has to be given a new one.

Before the key expires (`gpg --list-keys "$REPO_KEY"` shows the date), extend it. An expired
key can no longer sign, so publishing stops. Clients check signatures against their own copy
of the public key, which still carries the old date, so they need the updated copy too:

```sh
. ./config.env
gpg --quick-set-expire "$REPO_KEY" 5y
gpg --export "$REPO_KEY" | sudo tee /etc/apt/keyrings/immich-archive-keyring.gpg \
    /srv/apt/immich/immich-archive-keyring.gpg >/dev/null
./publish-immich-deb.sh                  # re-sign the indexes
```

Then on each client, re-run the first `curl` line of the client commands above.

## Repository size

Every published package stays in `pool/` (~235 MB per version and architecture); that is
what makes a rollback to an older version possible. To keep only the newest versions of
each package and architecture:

```sh
./publish-immich-deb.sh --prune-pool 3
```

At least 2 are always kept, so the version before the current one stays available for a
rollback. The files are deleted only after the new indexes no longer list them. Note that
packaging rebuilds count as versions too (3.4.2-5 and 3.4.2-6 are two).

## Safeguards

| Stage | What it guards against |
|---|---|
| **Preflight** (every build; `--check` runs only this) | Resolves every pin, confirms the checkout matches the tag, checks assumed paths and that the tool downloads (Node.js, pnpm, extism, extism-js, binaryen, FFmpeg) answer; the first run on a machine also installs the build dependencies. The database extensions `postgresql-setup` creates are read from the release's own schema declaration (`server/src/schema/index.ts`), so a release that adds one needs no kit change. |
| **Release review** (`upstream-reviewed/releases`) | Lists each Immich release that was reviewed for the kit, with the commit its tag named at the time. A release not on the list stops the build (exit 3) with a link to its release notes and the recipe diff, if any; `--accept-upstream` records it once read. A listed release whose tag now names another commit (re-pointed upstream) is refused. |
| **Upstream drift guard** (`lib/drift.py`, `upstream-reviewed/`) | This kit re-implements upstream recipes, so it compares them with a reviewed snapshot: base-images' `server/Dockerfile`, `sources/*.sh`, the library patches, `server/policy.xml` (installed as the ImageMagick policy) and component list; Immich's `server/Dockerfile`, mise tool names and install/build tasks, `package.json` build scripts and `workspace:` dependencies. Versions and digests are normalised out (they are read automatically). Any other change stops the build with a diff (exit 3): update the kit, then re-run with `--accept-upstream` to record the review. The comparison is made for the newest reviewed release; older reviewed releases (such as the starting point of an upgrade test) build without it. |
| **Isolation** | The build re-executes itself under `env -i` in its own process group (an interrupt stops every child). `HOME`, XDG directories, `TMPDIR` and the pnpm store live in the workspace, so user configuration cannot leak in and nothing is written outside it. `/tmp` is not used (it is a small tmpfs on Debian 13). |
| **Network** | Connect and stall timeouts for every download; downloads, git and `pnpm install` are retried. Every completed component has a `.done` marker, so a re-run resumes; unpacked tools and FFmpeg record the URL and checksum they came from and are unpacked again if a pin changes them under the same version. |
| **Smoke test** (`lib/smoke-test.sh`) | The staged tree is mounted at `/opt/immich` in a private namespace and checked: every ELF object resolves its libraries; node, ffmpeg, ffprobe, vips and (when bundled) restic run; sharp uses the bundled libvips with HEIF, JPEG XL and ImageMagick; a real HEVC HEIC decodes; AVIF/JXL/JPEG/WebP round-trip; ImageMagick refuses an MVG file (Immich's hardened `policy.xml` is in effect); exiftool runs; `build/build-lock.json` names the ImageMagick version (Immich's About dialog reads the image library versions from it, as the package has no `magick` command); the server's module graph imports; the CLI runs; web UI, geodata and core plugin are present. |
| **Lintian** | Runs with info and pedantic tags (`-I --pedantic`), which are summarised in the log; any error or warning fails the build (changelog lines over 80 characters are caught right after the changelog is written, before the slow Lintian run). `state/` is only updated after every check passes. |
| **Upgrades (in the package)** | Immich migrates its schema in one transaction at start. Before every upgrade to a different Immich release (also when installing over a removed, not purged, older version) the package dumps the database to `<media>/backups/pre-upgrade/` (`/var/lib/immich/media` by default) (under `IMMICH_MEDIA_LOCATION` if the media directory was moved; newest 5 kept; revision-only upgrades and reinstalls take none) and refuses to install an older Immich release; reinstalling after `apt purge` (which keeps the database) is checked the same way, against the release Immich recorded in the database. No dump is written into a missing or empty media directory (a disk that is not mounted): the upgrade stops instead, and the media directory itself is only ever created on the first installation. If PostgreSQL is down at that moment (upgraded in the same apt run), the dump is deferred to the package's configuration, still before Immich starts; from the unpacking of the new version until it is configured, Immich is runtime-masked, so a PostgreSQL start in between cannot run the new release early. `Depends` pins VectorChord/pgvector to the ranges Immich accepts (each semver operator translated for Debian revisions; anything else, such as `^`, stops the build); when an extension package changes, a dpkg trigger dumps the database (rotated separately, so extension dumps never push out the release-upgrade dump a rollback needs) and updates the extension as the postgres superuser (stopping and masking Immich while it restarts PostgreSQL, and starting Immich again even if the update fails). `immich.service` requires PostgreSQL and Valkey and is wanted by both, so it stops and starts with them. If an upgrade or removal is refused or fails, the installed version starts Immich again, unless its own deferred dump is still pending. A persistently failing service stops after 10 attempts in 10 minutes instead of restarting forever (`systemctl reset-failed immich && systemctl start immich` once the cause is fixed). `postgresql-17` is a direct dependency. Rollback: `/usr/libexec/immich/restore-dump <dump>` takes a safety dump of the current database (if that fails, nothing changes and Immich is put back as it was), then drops and recreates the database from a dump (a plain `pg_restore --clean` would leave the newer release's tables behind and break the next upgrade) and leaves Immich masked, so a PostgreSQL restart cannot start the newer release on the restored database; then install the older version and unmask; steps in `README.Debian`. |
| **Licence checks** | Stops if the Immich licence field, the restic/restic-proxy licences (when FUTO Backups is present), or Jellyfin's fdk-aac pin change, if a release depends on a `@futo-org` package without shipping the restic images (or ships only one of them), or if a template placeholder cannot be filled. `native_core/NOTICES` is copied into the package when the release has it. |
| **Publishing** (`publish-immich-deb.sh`) | Publishes only packages that passed the build's checks: the build writes `<deb>.sha256` after the smoke test and Lintian, and a `.deb` without it (a failed build's leftover in `out/.incoming/`, or one copied alone) is refused unless `--unchecked` is given; one whose checksum does not match is always refused. Mirrored packages (VectorChord) are exempt, as they are verified against the mirror's pinned key. Every `.deb` must read back completely and have an indexed architecture; a pool file is never silently replaced (`--replace`). New indexes are built and signed in a work directory and verified against apt's keyring before anything in the repository changes, nothing changes if a check fails; files are then put in place with the signed `Release` last, so an interrupted publish leaves clients seeing the previous state. It also refuses a repository in which the newest version of a package depends on or recommends a package of this repository in no version it has: version ranges on the same package must be met by one version together, and of alternatives (`a | b`) one is enough. Packages from elsewhere (Debian's) cannot be judged and count as available. `--init` refreshes the key in apt's keyring when the same key changed (an extended expiry). `tests/publish-test.sh` also interrupts publishing at each step (`IMMICH_DEB_PUBLISH_STOP_AFTER`, a test hook) and checks that clients still see a consistent repository. |
| **Automatic builds** (`watch-immich-releases.sh`) | Never publishes. Builds a new release once (a failure or a drift stop is not repeated daily), leaves a workspace that another build is using alone, refuses build options that need a person (`--revision`, `--accept-upstream`, `--clean`, `--check`) and `--workspace` after `--`, and keeps unattended builds from filling the disk (`--prune 2`). `tests/watch-test.sh` checks these rules offline. |
| **Continuous integration** (`.github/workflows/ci.yml`) | On every push to `main`, every pull request and weekly, for amd64 and arm64 on GitHub's native runners, in Debian 13 containers: shell syntax and shellcheck of every script; `watch-test.sh` and `publish-test.sh`; the builds of the release named in the workflow (`IMMICH_VERSION`, which must be the newest in `upstream-reviewed/releases`) and of the reviewed release before it, dated from the kit commit (`SOURCE_DATE_EPOCH`), so a changed upstream recipe or a broken download shows up there first; the same builds in a second workspace (sharing only the compiled components), which must give the same package byte for byte; then the package published to a signed repository with `--init` and installed by apt on a Debian 13 container with systemd, where Immich must answer and `nginx-test.sh` runs, and `upgrade-test.sh` upgrades the previous release to this one. The packages themselves are never uploaded (see [Licensing](#licensing)): only logs, checksums and the Lintian report. |

`lib/debdiff.py old.deb new.deb` compares two packages (files, contents, modes, control
fields) by streaming them, without unpacking to disk.

## Layout

```
build-immich-deb.sh       main build
publish-immich-deb.sh     repository publishing
watch-immich-releases.sh  builds new upstream releases (never publishes)
systemd/                  user service and daily timer for the watcher
tests/watch-test.sh       self-test of the watcher (simulated release, stand-in build; offline)
tests/publish-test.sh     publishes a dummy package to a throw-away repository and reads it
                          with apt over HTTP (by-hash indexes; needs sudo)
tests/debian13-systemd.Dockerfile  Debian 13 container with systemd, for install tests (CI)
.github/workflows/ci.yml  CI: lint, tests, build, rebuild, install, upgrade (amd64 and arm64)
cockpit/                  web interface: a Cockpit page, styled like Cockpit (PatternFly)
lib/ui-status.sh          state of kit, workspace, repository and machine as JSON, for the page
config.env.example        settings template (copy to config.env, which git ignores)
lib/pins.py               reads pins from mise.lock, Dockerfile and package.json
lib/oci.py                anonymous ghcr.io client (labels, file extraction), digest-verified
lib/build-image-stack.sh  image stack and sharp binding builder (runs in the namespace)
lib/drift.py              upstream recipe snapshots and comparison
lib/smoke-test.sh         functional checks of the staged tree
lib/debdiff.py            package comparison
lib/mirror.py             verified copy of packages from another signed APT repository
lib/prune.sh              workspace bookkeeping for --prune
lib/js-license-inventory.mjs  per-package JavaScript licence list
packaging/                DEBIAN scripts, systemd units, helpers, immich-admin, immich-nginx
                          (with its site template and settings), man pages, doc templates
tests/nginx-test.sh       HTTPS site, setup-tls, renewal (also from intermediate CAs, and
                          renewals that fail and must keep the pair in use), the move from the
                          older certificate layout, the settings check, remove and install
                          again, purge, on an installed package (test machine only)
tests/upgrade-test.sh     upgrade from the previous release through a signed repository:
                          version, login, settings, drop-in, pre-upgrade dump and an HTTPS site
                          issued by the old package (test machine only)
lib/provenance.py         writes <deb>.provenance.json
upstream-reviewed/        reviewed upstream recipes (AGPL-3.0, see its NOTICE)
upstream-reviewed/releases  reviewed Immich releases and the commit of each tag
```

## Licensing

**This kit** (scripts, packaging templates, helpers) is licensed under the GNU General Public
License, version 3 or later; see [LICENSE](LICENSE). The reviewed copies of upstream build
recipes in [`upstream-reviewed/`](upstream-reviewed/NOTICE) remain under Immich's and
base-images' AGPL-3.0.

The kit contains no third-party binaries; it downloads them from their upstream projects at
build time. **The packages it builds do contain them**, under different licences. The
package's `/usr/share/doc/immich/copyright` and `README.Debian` document every component.
Before sharing a built package with anyone, note:

| Component | Licence | Consequence |
|---|---|---|
| Immich | AGPL-3.0 | Distribution requires offering the corresponding source; the package records the exact upstream commit. |
| Jellyfin FFmpeg (bundled binary) | GPL-3.0-or-later, **with fdk-aac statically linked** | Upstream FFmpeg classes libfdk_aac as *nonfree* (not combinable with a GPL build); Jellyfin removes that check. The FSF and Debian consider the Fraunhofer FDK licence GPL-incompatible, so redistributing this binary is legally doubtful. Immich never uses `libfdk_aac` (its AAC setting maps to FFmpeg's native `aac` encoder), but Debian's own FFmpeg is no drop-in replacement: Immich uses Jellyfin-only filters such as `tonemapx`. |
| restic-proxy and `@futo-org/backups-orchestrator-api` (FUTO, Immich 3.4.0 and later) | FUTO Source First License 1.1 | Both serve Immich's built-in FUTO Backups feature; the orchestrator library is a dependency of Immich's server itself. Non-commercial use only; copies may be passed on only free of charge, for non-commercial purposes, with the licence text; no sublicensing. |
| libde265 (HEVC decoding, from Debian) | LGPL-3.0 | HEVC is patent-encumbered in some countries. |
| VectorChord (`postgresql-17-vchord`, mirrored from Pigsty) | AGPL-3.0 or Elastic License 2.0, at your choice | Mirrored unmodified as a separate package. Under AGPL-3.0, redistribution requires offering the source ([tensorchord/VectorChord](https://github.com/tensorchord/VectorChord)). |
| Other JavaScript dependencies, Node.js, libvips stack, geodata | various permissive and LGPL, CC-BY-4.0, public domain | Listed per package in the installed documentation. |

In short: build packages for your own use. Publishing built packages or a public APT
repository means taking on the redistribution questions above, foremost fdk-aac. The clean
solution would be an FFmpeg built from Jellyfin's sources without fdk-aac, which this kit
does not do.

This project is not affiliated with Immich, FUTO or Jellyfin.
