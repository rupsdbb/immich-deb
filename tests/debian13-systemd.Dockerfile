# SPDX-License-Identifier: GPL-3.0-or-later
# A Debian 13 test machine in a container, with systemd as PID 1, for tests that install the
# package and start its services (PostgreSQL, Valkey, Immich, nginx).
#
#   docker build -t immich-deb-test -f tests/debian13-systemd.Dockerfile tests
#   docker run -d --name idt --privileged --cgroupns=host \
#     -v /sys/fs/cgroup:/sys/fs/cgroup:rw -v "$PWD:/kit" immich-deb-test
FROM debian:trixie
ENV container=docker DEBIAN_FRONTEND=noninteractive
RUN apt-get update -qq \
 && apt-get install -y -qq --no-install-recommends \
      systemd systemd-sysv dbus sudo ca-certificates curl openssl man-db \
      gnupg gpg-agent gpgv apt-utils dpkg-dev python3 >/dev/null \
 && rm -rf /var/lib/apt/lists/* \
 # The image's policy-rc.d stops packages from starting services: the tests need them started.
 && rm -f /usr/sbin/policy-rc.d \
 # A normal user with sudo, as on a real test machine (some checks run commands without sudo).
 && useradd -m -s /bin/bash tester && echo 'tester ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/tester \
 # Units that make no sense in a container.
 && systemctl mask systemd-firstboot.service systemd-udevd.service systemd-udevd-kernel.socket \
      systemd-udevd-control.socket getty.target console-getty.service >/dev/null 2>&1 || true
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
