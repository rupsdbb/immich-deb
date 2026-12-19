#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Upgrade of an installed, set-up Immich through a signed APT repository, as a client sees it:
#
#   tests/upgrade-test.sh <old.deb> <new.deb>
#
# Publishes <old.deb> with publish-immich-deb.sh --init into a throw-away repository
# (/srv/apt/immich-upgrade-test, its own apt keyring), installs it with apt, creates the
# admin account, edits immich.env and adds a systemd drop-in; then publishes <new.deb> into the
# same repository and upgrades with apt-get. Checks the version change, that Immich runs the
# new release on the migrated database, that the account, the edit and the drop-in survive,
# that a pre-upgrade dump was taken for a new Immich release, and that the old version stays
# available in the repository for a rollback. An HTTPS site set up by the old package
# (immich-nginx setup-tls from a throw-away CA) must keep its certificate files exactly as
# they were and keep serving; the next renew may then move them into the current layout.
#
# TEST MACHINE ONLY (a container from tests/debian13-systemd.Dockerfile): it purges immich and
# deletes its database, settings and media first. Run as root. Needs config.env (MAINTAINER,
# and REPO_KEY or none: publish --init then makes a key and records it there).
set -u
KIT=$(cd "$(dirname "$0")/.." && pwd)
OLD=$(readlink -f "$1"); NEW=$(readlink -f "$2")
[ -f "$OLD" ] && [ -f "$NEW" ] || { echo "usage: $0 <old.deb> <new.deb>" >&2; exit 2; }
[ "$(id -u)" = 0 ] || { echo "run as root (test machine only)" >&2; exit 2; }
OLDV=$(dpkg-deb -f "$OLD" Version); NEWV=$(dpkg-deb -f "$NEW" Version)
dpkg --compare-versions "$NEWV" gt "$OLDV" || { echo "$NEWV is not newer than $OLDV" >&2; exit 2; }
P=0 F=0 FAILS=()
t() { local what=$1; shift; if "$@" >/dev/null 2>&1; then echo "PASS: $what"; P=$((P + 1)); else echo "FAIL: $what"; F=$((F + 1)); FAILS+=("$what"); fi; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
R=/srv/apt/immich-upgrade-test
KR=/etc/apt/keyrings/immich-upgrade-test.gpg
SRC=/etc/apt/sources.list.d/immich-upgrade-test.sources
ENV=/etc/immich/immich.env
DROPIN=/etc/systemd/system/immich.service.d/upgrade-test.conf
APTI=(env DEBIAN_FRONTEND=noninteractive apt-get -y -q)
API=http://127.0.0.1:2283/api
pg() { PGCLUSTER=17/main runuser -u postgres -- psql -X -q -tA "$@"; }
up() { for _ in $(seq 180); do curl -fsS -m 3 "$API/server/ping" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }
running() {  # running <upstream version>: the server reports it
  [ "$(curl -fsS -m 10 "$API/server/version" | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print("%d.%d.%d" % (d["major"], d["minor"], d["patch"]))')" = "$1" ]
}
login() {
  curl -fsS -m 30 -H 'Content-Type: application/json' -d @"$T/login.json" "$API/auth/login" | grep -q accessToken
}

# A clean machine: no immich package, database, settings or media from earlier tests.
wipe() {
  systemctl stop immich 2>/dev/null
  "${APTI[@]}" purge immich >/dev/null 2>&1 || true
  pg -d postgres -c 'DROP DATABASE IF EXISTS immich' >/dev/null 2>&1
  pg -d postgres -c 'DROP ROLE IF EXISTS immich' >/dev/null 2>&1
  rm -rf /etc/immich /var/lib/immich /etc/systemd/system/immich.service.d "$R" "$SRC" "$KR"
  rm -f /etc/apt/sources.list.d/immich.sources
  systemctl daemon-reload
  apt-get update -qq >/dev/null 2>&1 || true
}
wipe

echo "--- $OLDV from the repository"
t "publish $OLDV (--init: repository, key, client files)" "$KIT/publish-immich-deb.sh" --init --repo "$R" --keyring "$KR" --url "file://$R" "$OLD"
t "client set up from the published immich.sources" cp "$R/immich.sources" "$SRC"
t "apt update accepts the signed repository" bash -c "! apt-get update 2>&1 | grep -E '^(W|E|Err):' && apt-cache policy immich | grep -q 'Candidate: $OLDV'"
t "apt install immich gets $OLDV" bash -c "$(printf '%q ' "${APTI[@]}") install immich && [ \"\$(dpkg-query -W -f='\${Version}' immich)\" = '$OLDV' ]"
t "Immich ${OLDV%-*} answers" bash -c "$(declare -f up); API=$API up"
t "  and reports ${OLDV%-*}" bash -c "$(declare -f running); API=$API running '${OLDV%-*}'"
# The admin account: a test password generated here, never printed.
pw=$(head -c 18 /dev/urandom | base64 | tr -d '/+=')
printf '{"email":"upgrade-test@example.invalid","password":"%s","name":"Upgrade Test"}' "$pw" > "$T/signup.json"
printf '{"email":"upgrade-test@example.invalid","password":"%s"}' "$pw" > "$T/login.json"
unset pw
t "admin account created" curl -fsS -m 30 -H 'Content-Type: application/json' -d @"$T/signup.json" "$API/auth/admin-sign-up"
t "  and can log in" login
printf '# upgrade-test: an administrator edit\nIMMICH_UPGRADE_TEST=kept\n' >> $ENV
ENV_SUM=$(sha256sum $ENV | cut -d' ' -f1)
install -d /etc/systemd/system/immich.service.d
printf '[Service]\nEnvironment=UPGRADE_TEST_DROPIN=kept\n' > $DROPIN
systemctl daemon-reload; systemctl restart immich; up >/dev/null
ML=$(pg -d immich -c "SELECT value #>> '{machineLearning,enabled}' FROM system_metadata WHERE key = 'system-config'")

# The HTTPS site, as the old package sets it up.
command -v nginx >/dev/null && command -v openssl >/dev/null || "${APTI[@]}" install nginx openssl >/dev/null 2>&1
TLS=/etc/immich/tls NG=/etc/immich/nginx.env CA=$T/ca
install -d -m 0700 "$CA"
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=immich-upgrade-test-ca \
  -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign \
  -keyout "$CA/rootCA-key.pem" -out "$CA/rootCA.pem" >/dev/null 2>&1
sed -i -e 's/^LISTEN_HTTPS=.*/LISTEN_HTTPS=127.0.0.1:8443/' -e 's/^LISTEN_HTTP=.*/LISTEN_HTTP=/' $NG
served() { for _ in 1 2 3 4 5; do curl -fsS -m 5 --cacert "$CA/rootCA.pem" --resolve immich.test:8443:127.0.0.1 https://immich.test:8443/api/server/ping 2>/dev/null | grep -q pong && return 0; sleep 1; done; return 1; }
serial() { openssl x509 -in $TLS/fullchain.pem -noout -serial; }
# what the certificate files are: a plain file, or a link and where it points
layout() { local f; for f in $TLS/fullchain.pem $TLS/privkey.pem $TLS/current; do if [ -L "$f" ]; then echo "$f -> $(readlink "$f")"; elif [ -e "$f" ]; then echo "$f file $(sha256sum < "$f" | cut -c1-16)"; fi; done; }
t "$OLDV: setup-tls issues a certificate and enables the site" immich-nginx setup-tls --name immich.test --ca "$CA/rootCA.pem" --ca-key "$CA/rootCA-key.pem"
t "  and it is served" served
TLS_LAYOUT=$(layout); TLS_SERIAL=$(serial)
FLAT=0; [ -L $TLS/fullchain.pem ] || FLAT=1

echo "--- upgrade to $NEWV"
t "publish $NEWV into the same repository" "$KIT/publish-immich-deb.sh" --repo "$R" --keyring "$KR" "$NEW"
t "apt sees $NEWV as the candidate" bash -c "apt-get update -q >/dev/null 2>&1; apt-cache policy immich | grep -q 'Candidate: $NEWV'"
t "apt-get upgrade installs $NEWV" bash -c "$(printf '%q ' "${APTI[@]}") install --only-upgrade immich > '$T/upgrade.log' 2>&1 && [ \"\$(dpkg-query -W -f='\${Version}' immich)\" = '$NEWV' ]"
t "Immich answers after the upgrade" bash -c "$(declare -f up); API=$API up"
t "  and reports ${NEWV%-*}" bash -c "$(declare -f running); API=$API running '${NEWV%-*}'"
t "  and is active (systemd)" systemctl is-active --quiet immich
t "the admin account survives (logs in)" login
t "the immich.env edit survives" bash -c "[ \"\$(sha256sum $ENV | cut -d' ' -f1)\" = '$ENV_SUM' ]"
t "the systemd drop-in survives and applies" bash -c "test -f $DROPIN && systemctl show -p Environment immich | grep -q UPGRADE_TEST_DROPIN=kept"
# A chosen value stays as it was. Unset before (3.x turned machine learning off through the
# unit's environment): from 4.0 on, the package saves it as off once (apply-defaults).
ML_WANT=$ML; [ -n "$ML" ] || [ "${OLDV%%.*}" -ge 4 ] || [ "${NEWV%%.*}" -lt 4 ] || ML_WANT=false
t "the machine-learning setting survives (${ML:-none}${ML_WANT:+ -> $ML_WANT})" bash -c "[ \"\$(PGCLUSTER=17/main runuser -u postgres -- psql -X -q -tA -d immich -c \"SELECT value #>> '{machineLearning,enabled}' FROM system_metadata WHERE key = 'system-config'\")\" = '$ML_WANT' ]"
if [ "${OLDV%-*}" != "${NEWV%-*}" ]; then
  t "a pre-upgrade dump of the database was taken (${OLDV%-*} -> ${NEWV%-*})" \
    bash -c "ls /var/lib/immich/media/backups/pre-upgrade/immich-${OLDV}-to-${NEWV}-*.dump"
  t "  and is a readable pg_dump archive" bash -c "pg_restore -l \$(ls -t /var/lib/immich/media/backups/pre-upgrade/immich-${OLDV}-to-${NEWV}-*.dump | head -1)"
else
  t "a revision-only upgrade takes no dump" bash -c "! ls /var/lib/immich/media/backups/pre-upgrade/*.dump"
fi
t "the certificate files are exactly as the old package left them" bash -c "$(declare -f layout); TLS=$TLS; [ \"\$(layout)\" = '$TLS_LAYOUT' ]"
t "  and the same certificate is served" bash -c "$(declare -f served); CA=$CA; served && [ \"\$(openssl x509 -in $TLS/fullchain.pem -noout -serial)\" = '$TLS_SERIAL' ]"
t "immich-nginx renew --force with the new package" immich-nginx renew --force
t "  moves the pair into versions/, linked through current" bash -c "[ \"\$(readlink $TLS/fullchain.pem)\" = current/fullchain.pem ] && [ \"\$(readlink $TLS/privkey.pem)\" = current/privkey.pem ] && readlink $TLS/current | grep -q '^versions/' && [ \"\$(find $TLS/versions -mindepth 1 -maxdepth 1 -type d | wc -l)\" = 1 ]"
if [ "$FLAT" = 1 ]; then echo "  (the old package had written plain files: moved by this renew)"
else echo "  (the old package already used the versions/ layout)"; fi
t "  and the renewed certificate is served" bash -c "$(declare -f served); CA=$CA; served && [ \"\$(openssl x509 -in $TLS/fullchain.pem -noout -serial)\" != '$TLS_SERIAL' ]"
t "$OLDV stays in the repository (rollback)" bash -c "apt-cache madison immich | grep -q ' $OLDV '"
t "no leftover dpkg files in /etc/immich" bash -c "! find /etc/immich -name '*.dpkg-*' | grep -q ."


echo "--- media outside /var/lib/immich/media (/data/immich of early revisions)"
# The unit allows writes to /var/lib/immich/media only; an installation whose immich.env still
# names /data/immich gets a ReadWritePaths= drop-in from postinst. (Immich is not restarted:
# only postinst's handling of the setting is checked, then everything is put back.)
MLC=/etc/systemd/system/immich.service.d/media-location.conf
t "the unit names no /data/immich" bash -c "! systemctl cat immich.service | grep -q /data/immich"
cp -p "$ENV" "$T/immich.env.saved"
install -d -o immich -g immich -m 0750 /data/immich/upload
sed -i '/^IMMICH_MEDIA_LOCATION=/d' "$ENV"; echo 'IMMICH_MEDIA_LOCATION=/data/immich/upload' >> "$ENV"
t "postinst configure with media in /data/immich/upload" /var/lib/dpkg/info/immich.postinst configure "$NEWV"
t "  creates a drop-in for it" grep -qx 'ReadWritePaths="-/data/immich/upload"' "$MLC"
t "  which the unit applies" bash -c "systemctl show -p ReadWritePaths immich | grep -q /data/immich/upload"
rm -f "$MLC"
# An empty "ReadWritePaths=" resets the list: a path named only before a reset is not allowed.
D=/etc/systemd/system/immich.service.d
printf '[Service]\nReadWritePaths=/data/immich\n' > "$D/10-media.conf"
printf '[Service]\nReadWritePaths=\n' > "$D/99-restrictions.conf"
t "a path named before a reset (10-media.conf, then 99-restrictions.conf) is not taken as allowed" \
  bash -c "/var/lib/dpkg/info/immich.postinst configure '$NEWV' >/dev/null 2>&1 && grep -qx 'ReadWritePaths=\"-/data/immich/upload\"' '$MLC'"
t "  the drop-in (read after the reset) applies" bash -c "systemctl show -p ReadWritePaths immich | grep -q /data/immich/upload"
rm -f "$MLC" "$D/10-media.conf" "$D/99-restrictions.conf"
printf '[Service]\nReadWritePaths=\n' > "$D/zz-reset.conf"
/var/lib/dpkg/info/immich.postinst configure "$NEWV" > "$T/reset.log" 2>&1; rc=$?
t "a reset read after media-location.conf is reported" bash -c "[ $rc = 0 ] && test -f '$MLC' && grep -q 'resets ReadWritePaths=' '$T/reset.log'"
rm -f "$MLC" "$D/zz-reset.conf"
# Without a running systemd (a chroot), postinst reads the drop-ins itself, with the same rule.
printf '[Service]\nReadWritePaths=/data/immich\n' > "$D/10-media.conf"
printf '[Service]\nReadWritePaths=\n' > "$D/99-restrictions.conf"
t "without systemd: a path named before a reset is not taken as allowed either" \
  bash -c "unshare -m sh -c 'mount -t tmpfs tmpfs /run/systemd && /var/lib/dpkg/info/immich.postinst configure $NEWV' >/dev/null 2>&1; grep -qx 'ReadWritePaths=\"-/data/immich/upload\"' '$MLC'"
rm -f "$MLC" "$D/10-media.conf" "$D/99-restrictions.conf"
# The administrator's own reset followed by the media path (in one file) allows it: nothing written.
printf '[Service]\nReadWritePaths=\nReadWritePaths=/data/immich/upload\n' > "$D/50-own.conf"
t "a reset followed by the media path allows it: no drop-in written" \
  bash -c "/var/lib/dpkg/info/immich.postinst configure '$NEWV' >/dev/null 2>&1 && ! test -e '$MLC'"
rm -f "$D/50-own.conf"
cp -p "$T/immich.env.saved" "$ENV"; rm -rf /data/immich; rmdir /data 2>/dev/null || true; systemctl daemon-reload

wipe
printf '\n########## %s passed, %s failed\n' "$P" "$F"
for f in "${FAILS[@]}"; do echo "  FAILED: $f"; done
[ "$F" = 0 ]
