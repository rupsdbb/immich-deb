# SPDX-License-Identifier: GPL-3.0-or-later
# Shared by DEBIAN/preinst and the helpers in /usr/libexec/immich (copied into each at build
# time; preinst runs before the package's files are unpacked, so it cannot source a file).

# Immich's database lives in Debian's PostgreSQL 17 "main" cluster. Name it for pg_wrapper
# (psql, pg_dump, ...): otherwise it picks the cluster on port 5432, which after a
# dist-upgrade from Debian 12 is still the old PostgreSQL 15 cluster.
PGCLUSTER=17/main
export PGCLUSTER

# Immich's media directory: IMMICH_MEDIA_LOCATION in immich.env (default /var/lib/immich/media, the
# same default immich.service sets).
immich_media() {
    f=/etc/immich/immich.env
    # (preinst dumps before it moves the settings out of /opt/immich/config)
    [ -f "$f" ] || f=/opt/immich/config/immich.env
    m=$(sed -n 's/^IMMICH_MEDIA_LOCATION=//p' "$f" 2>/dev/null | tail -n 1 |
        sed -e "s/^[\"']//" -e "s/[\"']\$//")
    case $m in /*) ;; *) m=/var/lib/immich/media ;; esac
    printf '%s\n' "$m"
}

# media_ready <dir>: the media directory exists and is not empty. An existing installation's
# media directory is never empty (Immich keeps marker files in it), so a missing or empty one
# is a disk that is not mounted: dumps must not be written onto the filesystem underneath.
media_ready() {
    [ -d "$1" ] && [ -n "$(ls -A "$1" 2>/dev/null)" ]
}
media_not_ready_message() {
    echo "immich: the media directory $1 (IMMICH_MEDIA_LOCATION) is missing or empty: is its disk mounted?" >&2
    echo "  No database dump is written there. Mount it and try again (or set IMMICH_SKIP_PREUPGRADE_BACKUP=1)." >&2
}

pg_q() { runuser -u postgres -- psql -X -q -tA "$@"; }
pg_running() { pg_q -c "SELECT 1" postgres >/dev/null 2>&1; }
db_exists() { [ "$(pg_q -c "SELECT 1 FROM pg_database WHERE datname = 'immich'" postgres 2>/dev/null)" = 1 ]; }

# The newest Immich release that has run on the database (Immich's own version_history
# table), e.g. 3.4.2; empty if unknown. In Debian form, like every other version these
# functions compare: Immich's pre-releases (4.0.0-rc.1) become 4.0.0~rc.1, which sorts
# before 4.0.0 and has no "-" that would be taken for a package revision.
db_release() {
    pg_q -d immich -c 'SELECT version FROM version_history ORDER BY "createdAt" DESC LIMIT 1' \
        2>/dev/null | sed 's/^v//; s/-/~/'
}

# dump_before_upgrade <old-version> <new-version>: dump database immich into
# <media>/backups/pre-upgrade/immich-<old>-to-<new>-<date>.dump and rotate those dumps
# (IMMICH_PREUPGRADE_KEEP, default 5). Returns 0 when there is no immich database.
dump_before_upgrade() {
    _old=$1 _new=$2 _db=immich
    _media=$(immich_media)
    _dir=$_media/backups/pre-upgrade
    _exists=$(pg_q -c "SELECT 1 FROM pg_database WHERE datname = '$_db'" postgres) || return 1
    [ "$_exists" = 1 ] || return 0
    media_ready "$_media" || { media_not_ready_message "$_media"; return 1; }
    # backups/ owned like Immich's own folders: a root-owned one would keep Immich from
    # writing its .immich marker there and stop it from starting.
    [ -d "$_media/backups" ] || install -d -o immich -g immich -m 0750 "$_media/backups"
    install -d -o root -g root -m 0700 "$_dir"
    _file="$_dir/immich-$_old-to-$_new-$(date +%Y%m%d-%H%M%S).dump"
    echo "immich: dumping database $_db to $_file"
    if ! runuser -u postgres -- pg_dump -Fc -d "$_db" > "$_file.part"; then
        rm -f "$_file.part"
        return 1
    fi
    chmod 0600 "$_file.part"
    mv "$_file.part" "$_file"

    _keep=${IMMICH_PREUPGRADE_KEEP:-5}
    case $_keep in ''|*[!0-9]*) _keep=0 ;; esac
    if [ "$_keep" -lt 1 ]; then   # 0 would delete the dump just taken
        echo "immich: IMMICH_PREUPGRADE_KEEP must be 1 or more; keeping the newest 5 dumps" >&2
        _keep=5
    fi
    # Only release-upgrade dumps count here (db-extensions rotates its own), so extension
    # updates never push out the dump a rollback needs.
    ls -1t "$_dir"/immich-[0-9]*-to-*.dump 2>/dev/null | tail -n +"$((_keep + 1))" | while read -r _f; do
        rm -f "$_f"
    done
    return 0
}

# downgrade_refused <schema-version> <new-version>: true (and explains why) if <new> is an
# older Immich release than the one that migrated the database, unless IMMICH_ALLOW_DOWNGRADE=1.
downgrade_refused() {
    _s_up=${1%-*} _n_up=${2%-*}
    [ "$1" != unknown ] || return 1
    dpkg --compare-versions "$_n_up" lt "$_s_up" || return 1
    if [ "${IMMICH_ALLOW_DOWNGRADE:-}" = 1 ]; then
        echo "immich: downgrading from $_s_up to $_n_up (IMMICH_ALLOW_DOWNGRADE=1)" >&2
        return 1
    fi
    cat >&2 <<EOF
immich: refusing to downgrade Immich from $_s_up to $_n_up.
  The database has been migrated by Immich $_s_up and older releases cannot use it.
  To go back, restore the dump taken before the upgrade with
    sudo /usr/libexec/immich/restore-dump $(immich_media)/backups/pre-upgrade/immich-<old>-to-<new>-<date>.dump
  (not with "pg_restore --clean", which leaves the newer release's tables behind), then
  install the older package with IMMICH_ALLOW_DOWNGRADE=1 set. If the package was removed,
  restore-dump went with it: README.Debian, "Upgrades and rollback", gives the manual steps.
EOF
    return 0
}

# guard_database <schema-version|unknown> <new-version>: run (PostgreSQL running) before
# Immich <new> may start on the database, whose schema is that of Immich <schema-version>
# ("unknown": ask the database). Returns 2 if a newer release migrated the database, 1 if
# the dump before a different release migrates it failed, 0 to go ahead.
guard_database() {
    _from=$1 _to=$2
    db_exists || return 0
    if [ "$_from" = unknown ]; then
        _from=$(db_release)
        # No Immich release has run on it yet (a new database): nothing to protect.
        [ -n "$_from" ] || return 0
    fi
    [ "${_from%-*}" != "${_to%-*}" ] || return 0
    if downgrade_refused "$_from" "$_to"; then return 2; fi
    if [ "${IMMICH_SKIP_PREUPGRADE_BACKUP:-}" = 1 ]; then
        echo "immich: skipping the pre-upgrade database dump (IMMICH_SKIP_PREUPGRADE_BACKUP=1)" >&2
        return 0
    fi
    dump_before_upgrade "$_from" "$_to" || return 1
}

# Keep Immich from being started (by PostgreSQL or Valkey starting, see immich.service) until
# the package is configured. Lives in /run, so a reboot clears it as well.
mask_immich() {
    if [ -d /run/systemd/system ]; then
        systemctl mask --runtime immich.service >/dev/null 2>&1 || true
    fi
}
