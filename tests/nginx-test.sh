#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Test of the installed immich package's HTTPS site (immich-nginx), certificate issuing and
# renewal (the pair switched in one step, renewals that fail and must keep the pair in use, the
# move from the older flat layout, intermediate CAs), and the settings check; then a remove and install again (settings kept, the service
# enabled again), ending with a purge and a reinstall.
# TEST MACHINE ONLY: it installs nginx, removes, reinstalls and purges the immich package (purge keeps
# the database, the media directory and immich.env, so the reinstall at the end brings the
# same Immich back), and changes /etc/immich/nginx.env and the nginx configuration.
#
#   tests/nginx-test.sh <immich_*.deb for this machine>
#
# Needs: sudo without a password, curl, openssl, and apt access for nginx.
set -u
DEB=$(readlink -f "${1:?usage: $0 <immich_*.deb>}")
P=0 F=0 FAILS=()
pass() { echo "PASS: $*"; P=$((P + 1)); }
fail() { echo "FAIL: $*"; F=$((F + 1)); FAILS+=("$*"); }
t() { local what=$1; shift; if "$@" >/dev/null 2>&1; then pass "$what"; else fail "$what"; fi; }
section() { printf '\n########## %s\n' "$*"; }
up() { for _ in $(seq 120); do curl -fsS -m 3 http://127.0.0.1:2283/api/server/ping >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
ENV=/etc/immich/immich.env
NG=/etc/immich/nginx.env
TLS=/etc/immich/tls
CA=/root/immich-test-ca
PING=/api/server/ping

section "1. Install"
sudo apt-get install -y nginx openssl curl >/dev/null 2>&1
t "nginx installed" test -x /usr/sbin/nginx
sudo systemctl disable --now immich-tls-renew.timer >/dev/null 2>&1
sudo rm -f /etc/systemd/system/timers.target.wants/immich-tls-renew.timer /etc/nginx/sites-enabled/immich \
    /etc/nginx/sites-available/immich
sudo rm -rf $TLS $CA; sudo rm -f $NG
sudo apt-get install -y --reinstall "$DEB" > "$T/install.log" 2>&1; rc=$?
t "apt installs the package" [ "$rc" = 0 ]
t "Immich answers" up
t "nginx settings file created by postinst" sudo test -f $NG
t "site not enabled after installation" bash -c "! test -e /etc/nginx/sites-enabled/immich"
t "renewal timer installed but not enabled" bash -c "systemctl cat immich-tls-renew.timer && ! systemctl is-enabled immich-tls-renew.timer"
t "  and not started by the installation" bash -c "! systemctl is-active --quiet immich-tls-renew.timer"
t "manual pages installed" bash -c "man -w 8 immich-nginx && man -w 8 immich-admin"
t "machine learning and OCR saved as off (changeable, not set by the unit)" bash -c "
    [ \"\$(sudo env PGCLUSTER=17/main runuser -u postgres -- psql -XtA immich -c \"SELECT concat_ws('|', value #>> '{machineLearning,enabled}', value #>> '{machineLearning,ocr,enabled}') FROM system_metadata WHERE key = 'system-config'\")\" = 'false|false' ] &&
    ! systemctl show -p Environment immich.service | grep -q MACHINE_LEARNING"

section "2. Settings check"
CS=/usr/libexec/immich/check-settings
t "known settings list shipped" bash -c "[ \$(grep -cE '^(IMMICH|DB|REDIS)_' /usr/share/immich/known-settings) -ge 40 ]"
t "the generated immich.env is fully known" sudo $CS
sudo cp -p $ENV "$T/immich.env.orig"
printf '%s\n' "IMMICH_NOT_A_SETTING=1" "DB_PASWORD=typo" "TZ=Asia/Kolkata" "IMMICH_MACHINE_LEARNING_ENABLED=false" \
    "DB_PASSWORD_FILE_UNUSED_TEST=" "IMMICH_CONFIG_FFMPEG_CRF=28" | sudo tee -a $ENV >/dev/null
sudo $CS > "$T/cs.log" 2>&1; rc=$?
t "unknown settings found: exit 1" [ "$rc" = 1 ]
t "names the unknown Immich settings" bash -c "grep -qx '  IMMICH_NOT_A_SETTING' '$T/cs.log' && grep -qx '  DB_PASWORD' '$T/cs.log' && grep -qx '  DB_PASSWORD_FILE_UNUSED_TEST' '$T/cs.log'"
t "leaves other variables and settings read outside the schema alone" bash -c "! grep -qE '^  (TZ|IMMICH_MACHINE_LEARNING_ENABLED)$' '$T/cs.log'"
t "never prints values" bash -c "! grep -q 'typo' '$T/cs.log'"
if [ -f /usr/share/immich/renamed-settings ]; then
    t "IMMICH_CONFIG_* names are left to Immich" bash -c "! grep -q 'IMMICH_CONFIG_FFMPEG_CRF' '$T/cs.log'"
    t "deprecated names are shown with their new name" \
        grep -qx '  IMMICH_MACHINE_LEARNING_ENABLED -> IMMICH_CONFIG_MACHINE_LEARNING_ENABLED' "$T/cs.log"
fi
sudo apt-get install -y --reinstall "$DEB" > "$T/reinstall.log" 2>&1; rc=$?
t "an upgrade with unknown settings still succeeds" [ "$rc" = 0 ]
t "... and warns about them" grep -q 'IMMICH_NOT_A_SETTING' "$T/reinstall.log"
sudo cp -p "$T/immich.env.orig" $ENV
t "without sudo: says to run as root" bash -c "! $CS 2>&1 | grep -q known; $CS 2>&1 | grep -q 'run as root'"
up >/dev/null

section "3. nginx site"
sudo sed -i -e 's/^SERVER_NAME=.*/SERVER_NAME=immich.test/' -e 's/^LISTEN_HTTPS=.*/LISTEN_HTTPS=127.0.0.1:8443/' \
    -e 's/^LISTEN_HTTP=.*/LISTEN_HTTP=127.0.0.1:8080/' $NG
t "enable refuses without a certificate" bash -c "! sudo immich-nginx enable && ! test -e /etc/nginx/sites-enabled/immich && ! test -e /etc/nginx/sites-available/immich"
sudo install -d -m 0750 $TLS
sudo openssl req -x509 -newkey rsa:2048 -nodes -days 90 -subj /CN=other.test -addext subjectAltName=DNS:other.test \
    -keyout $TLS/privkey.pem -out $TLS/fullchain.pem >/dev/null 2>&1
t "enable refuses a certificate for another name" bash -c "! sudo immich-nginx enable; ! test -e /etc/nginx/sites-enabled/immich"
sudo openssl req -x509 -newkey rsa:2048 -nodes -days 90 -subj /CN=immich.test -addext subjectAltName=DNS:immich.test \
    -keyout $TLS/privkey.pem -out $TLS/fullchain.pem >/dev/null 2>&1
sudo immich-nginx enable > "$T/enable.log" 2>&1; rc=$?
t "enable with a matching certificate" [ "$rc" = 0 ]
c=(curl -fsS -k -m 5 --resolve immich.test:8443:127.0.0.1)
# (a short retry: nginx's reload is asynchronous, the old workers answer for a moment)
t "HTTPS through nginx reaches Immich" bash -c "for _ in 1 2 3 4 5; do ${c[*]} https://immich.test:8443$PING | grep -q pong && exit 0; sleep 1; done; exit 1"
t "the web interface is served" bash -c "${c[*]} https://immich.test:8443/ | grep -qi '<html'"
t "HSTS header sent" bash -c "curl -sS -k -D - -o /dev/null --resolve immich.test:8443:127.0.0.1 https://immich.test:8443$PING | grep -qi '^strict-transport-security: max-age=31536000'"
t "HTTP redirects to HTTPS, keeping the HTTPS port" bash -c "curl -sS -o /dev/null -w '%{http_code} %{redirect_url}' --resolve immich.test:8080:127.0.0.1 http://immich.test:8080/x | grep -qx '301 https://immich.test:8443/x'"
t "websocket upgrade reaches Immich (101)" bash -c "curl -sS -k -m 5 -o /dev/null -w '%{http_code}' --http1.1 -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' --resolve immich.test:8443:127.0.0.1 'https://immich.test:8443/api/socket.io/?EIO=4&transport=websocket' | grep -qx 101"
head -c 20M /dev/zero > "$T/big"
t "a 20 MB upload is not refused by nginx (Immich answers 401, not 413)" bash -c "[ \"\$(curl -sS -k -m 60 -o /dev/null -w '%{http_code}' -F assetData=@$T/big --resolve immich.test:8443:127.0.0.1 https://immich.test:8443/api/assets)\" = 401 ]"
t "Immich sees the client address and https from nginx" bash -c "grep -q 'X-Forwarded-Proto' /etc/nginx/sites-available/immich && grep -q 'X-Real-IP' /etc/nginx/sites-available/immich"
export cp_site; cp_site=$(sudo cat /etc/nginx/sites-available/immich)
sudo sed -i 's/^MAX_BODY=.*/MAX_BODY=bad value/' $NG
t "invalid settings refused, site unchanged" bash -c "! sudo immich-nginx enable && [ \"\$(sudo cat /etc/nginx/sites-available/immich)\" = \"\$cp_site\" ]"
sudo sed -i 's/^MAX_BODY=.*/MAX_BODY=50000M/' $NG
sudo apt-get install -y --reinstall "$DEB" >/dev/null 2>&1; up >/dev/null
t "reinstall keeps the site enabled and working" bash -c "${c[*]} https://immich.test:8443$PING | grep -q pong"
t "status reports enabled and the open port 2283" bash -c "sudo immich-nginx status > '$T/status' && grep -q '^enabled' '$T/status' && grep -q 'also answers without TLS on port 2283' '$T/status'"
t "without sudo: says to run as root, not that a file is missing" bash -c "! /usr/sbin/immich-nginx status > '$T/nonroot.log' 2>&1 && grep -q 'run as root: sudo immich-nginx status' '$T/nonroot.log' && ! grep -q missing '$T/nonroot.log'"
sudo immich-nginx disable >/dev/null 2>&1
t "disable removes the link and the site stops answering" bash -c "! test -e /etc/nginx/sites-enabled/immich && for i in \$(seq 10); do curl -fsS -k -m 3 --resolve immich.test:8443:127.0.0.1 https://immich.test:8443$PING >/dev/null 2>&1 || exit 0; sleep 1; done; exit 1"
sudo immich-nginx enable >/dev/null 2>&1
sudo mv /etc/nginx/sites-available/immich "$T/ours"; echo "# someone else's" | sudo tee /etc/nginx/sites-available/immich >/dev/null
t "enable refuses to overwrite a foreign site file" bash -c "! sudo immich-nginx enable && sudo grep -qx \"# someone else's\" /etc/nginx/sites-available/immich"
sudo mv -f "$T/ours" /etc/nginx/sites-available/immich
# sites-enabled/immich pointing elsewhere is the administrator's: never replaced or removed
echo "# another site" | sudo tee /etc/nginx/sites-available/immich-other-test >/dev/null
sudo ln -sfn ../sites-available/immich-other-test /etc/nginx/sites-enabled/immich
t "enable refuses a sites-enabled/immich link to another site, link unchanged" bash -c "! sudo immich-nginx enable && [ \"\$(readlink /etc/nginx/sites-enabled/immich)\" = ../sites-available/immich-other-test ]"
t "disable leaves that link alone too" bash -c "! sudo immich-nginx disable && [ \"\$(readlink /etc/nginx/sites-enabled/immich)\" = ../sites-available/immich-other-test ]"
t "status says it is not managed" bash -c "sudo immich-nginx status | grep -q '^not managed: /etc/nginx/sites-enabled/immich points to'"
sudo rm -f /etc/nginx/sites-available/immich-other-test
# an absolute link to the site is ours, and comes back exactly as it was if nginx rejects the site
sudo ln -sfn /etc/nginx/sites-available/immich /etc/nginx/sites-enabled/immich
echo 'this is not nginx syntax;' | sudo tee /etc/nginx/conf.d/zz-immich-broken.conf >/dev/null
t "enable when nginx -t fails restores the previous link (absolute target)" bash -c "! sudo immich-nginx enable && [ \"\$(readlink /etc/nginx/sites-enabled/immich)\" = /etc/nginx/sites-available/immich ]"
sudo rm -f /etc/nginx/conf.d/zz-immich-broken.conf
t "enable accepts the absolute link" sudo immich-nginx enable
sudo immich-nginx disable >/dev/null 2>&1
sudo rm -rf $TLS   # test certificate (purge leaves files it did not create)
sudo sed -i 's/^SERVER_NAME=.*/SERVER_NAME=/' $NG

section "4. setup-tls from your own CA, renewal (manual by default, --timer)"
# A throw-away CA under /root, like mkcert's CAROOT in a home directory (the renewal service
# reads it through ProtectHome=read-only).
sudo rm -rf $CA; sudo install -d -m 0700 $CA
sudo openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=immich-test-ca \
    -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign \
    -keyout $CA/rootCA-key.pem -out $CA/rootCA.pem >/dev/null 2>&1
sudo openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=not-a-ca \
    -addext basicConstraints=critical,CA:FALSE -keyout $CA/leaf-key.pem -out $CA/leaf.pem >/dev/null 2>&1
sudo openssl genpkey -algorithm RSA -out $CA/other-key.pem >/dev/null 2>&1
sudo cat $CA/rootCA.pem > "$T/ca.pem"
st() { sudo immich-nginx setup-tls "$@" > "$T/st.log" 2>&1; }
serial() { sudo openssl x509 -in $TLS/fullchain.pem -noout -serial; }
cc=(curl -fsS -m 5 --cacert "$T/ca.pem" --resolve immich.test:8443:127.0.0.1)
t "without --name or SERVER_NAME: asks for --name" bash -c "! sudo immich-nginx setup-tls --ca $CA/rootCA.pem --ca-key $CA/rootCA-key.pem 2>&1 | grep -q issued; sudo immich-nginx setup-tls --ca $CA/rootCA.pem --ca-key $CA/rootCA-key.pem 2>&1 | grep -q -- '--name'"
t "refuses a certificate that is not a CA" bash -c "! sudo immich-nginx setup-tls --name immich.test --ca $CA/leaf.pem --ca-key $CA/leaf-key.pem; ! sudo test -e $TLS/fullchain.pem"
t "refuses a key that is not the CA's" bash -c "! sudo immich-nginx setup-tls --name immich.test --ca $CA/rootCA.pem --ca-key $CA/other-key.pem; ! sudo test -e $TLS/fullchain.pem"
sudo install -d -m 0750 $TLS; echo mine | sudo tee $TLS/fullchain.pem >/dev/null
t "refuses to replace a certificate it did not issue" bash -c "! sudo immich-nginx setup-tls --name immich.test --ca $CA/rootCA.pem --ca-key $CA/rootCA-key.pem && sudo grep -qx mine $TLS/fullchain.pem"
sudo rm -rf $TLS
sudo sed -i 's|^TLS_CERT=.*|TLS_CERT=/etc/ssl/elsewhere.pem|' $NG
t "refuses while TLS_CERT points to your own certificate" bash -c "! sudo immich-nginx setup-tls --name immich.test --ca $CA/rootCA.pem --ca-key $CA/rootCA-key.pem"
sudo sed -i 's|^TLS_CERT=.*|TLS_CERT=/etc/immich/tls/fullchain.pem|' $NG
st --name immich.test --ca $CA/rootCA.pem --ca-key $CA/rootCA-key.pem; rc=$?
t "setup-tls issues and enables" [ "$rc" = 0 ]
t "setup-tls wrote SERVER_NAME" sudo grep -qx 'SERVER_NAME=immich.test' $NG
t "setup-tls mentions the external domain setting" grep -q 'External domain to https://immich.test' "$T/st.log"
t "a client trusting only the CA connects (no -k)" bash -c "${cc[*]} https://immich.test:8443$PING | grep -q pong"
t "certificate: issued by the CA, for immich.test, server auth" bash -c "sudo openssl verify -CAfile $CA/rootCA.pem $TLS/fullchain.pem && sudo openssl x509 -in $TLS/fullchain.pem -noout -checkhost immich.test | grep -q 'does match' && sudo openssl x509 -in $TLS/fullchain.pem -noout -ext extendedKeyUsage | grep -q 'Server Authentication'"
t "key and renewal settings root-only" bash -c "[ \"\$(sudo stat -L -c %a $TLS/privkey.pem $TLS/renew.env | sort -u)\" = 600 ]"
t "the immich user cannot read the key" bash -c "! sudo -u immich cat $TLS/privkey.pem"
t "the CA key was not copied" bash -c "! sudo grep -rl 'PRIVATE KEY' $TLS | grep -v privkey.pem"
t "renewal timer stays off by default" bash -c "! systemctl is-enabled immich-tls-renew.timer"
t "status says renewal is manual" bash -c "sudo immich-nginx status | grep -q '^renewal: manual'"
s0=$(serial)
t "manual renew when not due: unchanged" bash -c "sudo immich-nginx renew && [ \"\$(sudo openssl x509 -in $TLS/fullchain.pem -noout -serial)\" = '$s0' ]"
t "manual renew --force reissues, still trusted" bash -c "sudo immich-nginx renew --force && [ \"\$(sudo openssl x509 -in $TLS/fullchain.pem -noout -serial)\" != '$s0' ] && sleep 2 && ${cc[*]} https://immich.test:8443$PING"
st --name 127.0.0.1 --ca $CA/rootCA.pem --ca-key $CA/rootCA-key.pem; rc=$?
t "setup-tls for an IPv4 address" [ "$rc" = 0 ]
sleep 2   # (nginx's reload is asynchronous: the old workers answer for a moment)
t "an IP-address certificate is trusted for that address" bash -c "curl -fsS -m 5 --cacert '$T/ca.pem' https://127.0.0.1:8443$PING | grep -q pong"
# two names in SERVER_NAME, the first one requested: the certificate covers only that one
sudo sed -i 's/^SERVER_NAME=.*/SERVER_NAME=immich.test other.test/' $NG
st --name immich.test --ca $CA/rootCA.pem --ca-key $CA/rootCA-key.pem --timer; rc=$?
t "setup-tls --timer (back to immich.test, SERVER_NAME had a second name)" [ "$rc" = 0 ]
t "  SERVER_NAME is now only the issued name, and says so" bash -c "sudo grep -qx 'SERVER_NAME=immich.test' $NG && grep -q \"SERVER_NAME was 'immich.test other.test'\" '$T/st.log'"
t "renewal timer enabled and active with --timer" bash -c "systemctl is-enabled immich-tls-renew.timer && systemctl is-active immich-tls-renew.timer"
t "status says renewal is automatic, from the CA" bash -c "sudo immich-nginx status | grep -q 'renewal: automatic (immich-tls-renew.timer), from $CA/rootCA.pem'"
s1=$(serial)
sudo systemctl start immich-tls-renew.service
t "renewal when not due: certificate unchanged" bash -c "[ \"\$(sudo openssl x509 -in $TLS/fullchain.pem -noout -serial)\" = '$s1' ]"
sudo sed -i 's/^RENEW_BEFORE=.*/RENEW_BEFORE=400/' $TLS/renew.env
sudo systemctl start immich-tls-renew.service; rc=$?
t "renewal service (sandboxed) reissues when due" bash -c "[ $rc = 0 ] && [ \"\$(sudo openssl x509 -in $TLS/fullchain.pem -noout -serial)\" != '$s1' ]"
sleep 2
t "the renewed certificate is served and trusted" bash -c "${cc[*]} https://immich.test:8443$PING | grep -q pong"
s2=$(serial)
sudo mv $CA/rootCA-key.pem $CA/moved-key.pem
sudo systemctl start immich-tls-renew.service 2>/dev/null; rc=$?
t "renewal fails visibly when the CA key is gone" [ "$rc" != 0 ]
t "status warns about the unreadable CA key" bash -c "sudo immich-nginx status | grep -q 'WARNING: the CA key'"
t "after the failed renewal the old certificate still serves" bash -c "[ \"\$(sudo openssl x509 -in $TLS/fullchain.pem -noout -serial)\" = '$s2' ] && ${cc[*]} https://immich.test:8443$PING"
sudo mv $CA/moved-key.pem $CA/rootCA-key.pem; sudo systemctl reset-failed immich-tls-renew.service 2>/dev/null
sudo sed -i 's/^RENEW_BEFORE=.*/RENEW_BEFORE=30/' $TLS/renew.env

section "4b. Certificate pair switched in one step; failures keep the pair in use"
cur() { sudo readlink $TLS/current; }
nver() { sudo find $TLS/versions -mindepth 1 -maxdepth 1 -type d | wc -l; }
served() { for _ in 1 2 3 4 5; do "${cc[@]}" "https://immich.test:8443$PING" 2>/dev/null | grep -q pong && return 0; sleep 1; done; return 1; }
t "fullchain.pem and privkey.pem are links into current/" bash -c "[ \"\$(sudo readlink $TLS/fullchain.pem)\" = current/fullchain.pem ] && [ \"\$(sudo readlink $TLS/privkey.pem)\" = current/privkey.pem ]"
t "current points to one pair in versions/" bash -c "sudo readlink $TLS/current | grep -q '^versions/' && sudo test -f $TLS/current/privkey.pem"
t "only the pair in use is kept" [ "$(nver)" = 1 ]
t "pair directory 0750 and key 0600" bash -c "[ \"\$(sudo find $TLS/versions -mindepth 1 \( -type d -o -name privkey.pem \) -printf '%m\n' | sort -u | tr '\n' ' ')\" = '600 750 ' ]"
s3=$(serial) c3=$(cur)
sudo sed -i "s|^CA_KEY=.*|CA_KEY=$CA/other-key.pem|" $TLS/renew.env
t "renew with the wrong CA key fails" bash -c "! sudo immich-nginx renew --force"
t "  ...and the pair in use is unchanged and served" bash -c "[ \"\$(sudo openssl x509 -in $TLS/fullchain.pem -noout -serial)\" = '$s3' ] && [ \"\$(sudo readlink $TLS/current)\" = '$c3' ]"
t "  ...still served" served
sudo sed -i "s|^CA_KEY=.*|CA_KEY=$CA/rootCA-key.pem|" $TLS/renew.env
echo 'this is not nginx syntax;' | sudo tee /etc/nginx/conf.d/zz-immich-broken.conf >/dev/null
t "renew when nginx -t fails is refused" bash -c "! sudo immich-nginx renew --force"
t "  ...the previous pair is switched back, the new one removed" bash -c "[ \"\$(sudo readlink $TLS/current)\" = '$c3' ] && [ \"\$(sudo find $TLS/versions -mindepth 1 -maxdepth 1 -type d | wc -l)\" = 1 ] && [ \"\$(sudo openssl x509 -in $TLS/fullchain.pem -noout -serial)\" = '$s3' ]"
sudo rm -f /etc/nginx/conf.d/zz-immich-broken.conf
t "  ...and still served once nginx is fixed" bash -c "sudo nginx -t"
t "  ...served" served
t "renew refuses an unknown option" bash -c "! sudo immich-nginx renew --forse 2>&1 | grep -q renewed && sudo immich-nginx renew --forse 2>&1 | grep -q 'unknown option'"
t "renew refuses extra arguments" bash -c "! sudo immich-nginx renew --force extra 2>&1 | grep -q renewed && [ \"\$(sudo readlink $TLS/current)\" = '$c3' ]"
# without openssl, enable must refuse rather than skip the certificate checks
sudo mv /usr/bin/openssl /usr/bin/openssl.immich-test
sudo cp -p /etc/nginx/sites-available/immich "$T/site.before"
sudo immich-nginx enable > "$T/noossl.log" 2>&1; rc=$?
sudo mv /usr/bin/openssl.immich-test /usr/bin/openssl
t "enable without openssl refuses clearly" bash -c "[ $rc != 0 ] && grep -q 'openssl is needed' '$T/noossl.log'"
t "  ...and leaves the site unchanged" sudo cmp -s "$T/site.before" /etc/nginx/sites-available/immich
sudo flock $TLS/.lock sleep 6 & lp=$!; sleep 1
t "a second renewal while one runs is refused (lock)" bash -c "sudo immich-nginx renew --force 2>&1 | grep -q 'another setup-tls or renew is running' && [ \"\$(sudo readlink $TLS/current)\" = '$c3' ]"
wait $lp
sudo install -d -m 0750 $TLS/versions/.new.crashed; sudo ln -sfn versions/nowhere $TLS/current.tmp
t "renew after an interrupted run succeeds" sudo immich-nginx renew --force
t "  ...leftovers cleaned, one pair" bash -c "! sudo test -e $TLS/versions/.new.crashed && ! sudo test -L $TLS/current.tmp && [ \"\$(sudo find $TLS/versions -mindepth 1 -maxdepth 1 -type d | wc -l)\" = 1 ]"
t "  ...served" served
# plain files, as older package versions wrote them
sudo cp -L $TLS/fullchain.pem "$T/flat-cert"; sudo cp -L $TLS/privkey.pem "$T/flat-key"
sudo rm -f $TLS/fullchain.pem $TLS/privkey.pem $TLS/current; sudo rm -rf /etc/immich/tls/versions
sudo install -m 0644 "$T/flat-cert" $TLS/fullchain.pem; sudo install -m 0600 "$T/flat-key" $TLS/privkey.pem; sudo rm -f "$T/flat-key"
t "the older flat layout still serves" bash -c "sudo immich-nginx enable"
t "  ...served" served
s4=$(serial)
t "renew moves the flat files into the new layout" bash -c "sudo immich-nginx renew --force && [ \"\$(sudo readlink $TLS/fullchain.pem)\" = current/fullchain.pem ] && [ \"\$(sudo openssl x509 -in $TLS/fullchain.pem -noout -serial)\" != '$s4' ] && [ \"\$(sudo find $TLS/versions -mindepth 1 -maxdepth 1 -type d | wc -l)\" = 1 ]"
t "  ...and the renewed pair is served" served

section "4c. Intermediate CA (root key offline)"
ica() {  # ica NAME ISSUER [PATHLEN]: an intermediate CA signed by ISSUER
    printf '%s\n' "basicConstraints=critical,CA:TRUE${3:+,pathlen:$3}" "keyUsage=critical,keyCertSign,cRLSign" > "$T/ica.cnf"
    sudo openssl req -new -newkey rsa:2048 -nodes -subj "/CN=$1" -keyout $CA/$1-key.pem -out "$T/$1.csr" >/dev/null 2>&1
    sudo openssl x509 -req -in "$T/$1.csr" -CA $CA/$2.pem -CAkey $CA/$2-key.pem -set_serial 0x$RANDOM$RANDOM \
        -days 3000 -sha256 -extfile "$T/ica.cnf" -out $CA/$1.pem >/dev/null 2>&1
}
ica immich-int rootCA 0
sudo mv $CA/rootCA-key.pem $CA/offline-root-key.pem
s5=$(serial)
t "an intermediate without --root is refused, pair unchanged" bash -c "! sudo immich-nginx setup-tls --name immich.test --ca $CA/immich-int.pem --ca-key $CA/immich-int-key.pem 2>&1 | grep -q issued && [ \"\$(sudo openssl x509 -in $TLS/fullchain.pem -noout -serial)\" = '$s5' ]"
t "--root that is not the intermediate's root is refused" bash -c "! sudo immich-nginx setup-tls --name immich.test --ca $CA/immich-int.pem --ca-key $CA/immich-int-key.pem --root $CA/leaf.pem"
st --ca $CA/immich-int.pem --ca-key $CA/immich-int-key.pem --root $CA/rootCA.pem; rc=$?
t "setup-tls from an intermediate, root key offline" [ "$rc" = 0 ]
t "renew.env records the root" sudo grep -qx "ROOT=$CA/rootCA.pem" $TLS/renew.env
t "served chain: certificate + intermediate" bash -c "[ \"\$(sudo grep -c 'BEGIN CERTIFICATE' $TLS/current/fullchain.pem)\" = 2 ]"
t "a client trusting only the root connects" served
t "renewal from the intermediate (root key still offline)" sudo immich-nginx renew --force
t "  ...served" served
sudo mv $CA/offline-root-key.pem $CA/rootCA-key.pem
ica immich-int1 rootCA 1; ica immich-int2 immich-int1 0
t "a CA not issued by --chain is refused" bash -c "! sudo immich-nginx setup-tls --name immich.test --ca $CA/immich-int2.pem --ca-key $CA/immich-int2-key.pem --root $CA/rootCA.pem --chain $CA/immich-int.pem"
st --ca $CA/immich-int2.pem --ca-key $CA/immich-int2-key.pem --root $CA/rootCA.pem --chain $CA/immich-int1.pem; rc=$?
t "setup-tls from a second-level intermediate with --chain" bash -c "[ $rc = 0 ] && [ \"\$(sudo grep -c 'BEGIN CERTIFICATE' $TLS/current/fullchain.pem)\" = 3 ] && sudo grep -qx 'CHAIN=$CA/immich-int1.pem' $TLS/renew.env"
t "  ...served" served
t "status shows days left and the pair in use" bash -c "sudo immich-nginx status | grep -q 'days left' && sudo immich-nginx status | grep -q 'pair in use: $TLS/versions/'"
# a root that may sign only server certificates (pathlen:0, as mkcert makes its root): an
# intermediate under it is rejected by every device, so setup-tls must refuse it
sudo openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=immich-root-pathlen0 \
    -addext basicConstraints=critical,CA:TRUE,pathlen:0 -addext keyUsage=critical,keyCertSign,cRLSign \
    -keyout $CA/root0-key.pem -out $CA/root0.pem >/dev/null 2>&1
ica immich-int0 root0 0
s6=$(serial) c6=$(cur)
sudo immich-nginx setup-tls --name immich.test --ca $CA/immich-int0.pem --ca-key $CA/immich-int0-key.pem --root $CA/root0.pem > "$T/p0.log" 2>&1; rc=$?
t "an intermediate under a pathlen:0 root is refused" bash -c "[ $rc != 0 ] && grep -q 'path length' '$T/p0.log'"
t "  ...and the pair in use is unchanged" bash -c "[ \"\$(sudo openssl x509 -in $TLS/fullchain.pem -noout -serial)\" = '$s6' ] && [ \"\$(sudo readlink $TLS/current)\" = '$c6' ]"
t "  ...still served" served
t "a root given as --ca with a different --root is refused" bash -c "! sudo immich-nginx setup-tls --name immich.test --ca $CA/rootCA.pem --ca-key $CA/rootCA-key.pem --root $CA/root0.pem"
sudo sed -i '/^ROOT=/d' $TLS/renew.env
t "renewal from an intermediate without ROOT in renew.env is refused" bash -c "sudo immich-nginx renew --force 2>&1 | grep -q 'names no ROOT' && [ \"\$(sudo readlink $TLS/current)\" = '$c6' ]"
st --name immich.test --ca $CA/rootCA.pem --ca-key $CA/rootCA-key.pem; rc=$?
t "back to the root CA" [ "$rc" = 0 ]

sudo apt-get install -y --reinstall "$DEB" >/dev/null 2>&1; up >/dev/null
t "reinstall keeps the certificate, the site and the timer" bash -c "${cc[*]} https://immich.test:8443$PING && systemctl is-enabled immich-tls-renew.timer"

section "5. Remove, then install again"
# apt remove (not purge) keeps the settings; installing again must bring the service back
# enabled and running, with the site and its settings as they were.
sudo apt-get remove -y immich > "$T/remove.log" 2>&1; rc=$?
t "remove succeeds" [ "$rc" = 0 ]
t "remove stops Immich" bash -c "! systemctl is-active --quiet immich"
t "remove keeps immich.env and nginx.env" bash -c "sudo test -f $ENV && sudo test -f $NG"
sudo apt-get install -y "$DEB" > "$T/reinstall-after-remove.log" 2>&1; rc=$?
t "install again after the remove" [ "$rc" = 0 ]
t "  the service is enabled, not masked" bash -c "[ \"\$(systemctl is-enabled immich 2>&1)\" = enabled ]"
t "  and Immich runs and answers" bash -c "$(declare -f up); up && systemctl is-active --quiet immich"
t "  the HTTPS site still works" bash -c "${cc[*]} https://immich.test:8443$PING"
t "  the renewal timer is enabled and running again" bash -c "systemctl is-enabled --quiet immich-tls-renew.timer && systemctl is-active --quiet immich-tls-renew.timer"

section "6. Purge (then reinstall)"
# a link spelled differently but naming the same site file is still the package's own
sudo ln -sfn ../../nginx/sites-available/immich /etc/nginx/sites-enabled/immich
sudo apt-get purge -y immich > "$T/purge.log" 2>&1
t "purge removes the certificates setup-tls issued" bash -c "! sudo test -e $TLS"
t "purge removes nginx.env" bash -c "! sudo test -e $NG"
t "purge keeps immich.env (database credentials)" sudo test -f $ENV
t "purge leaves no renewal timer enabled" bash -c "! test -L /etc/systemd/system/timers.target.wants/immich-tls-renew.timer"
t "purge removes the nginx site and its link (also one spelled ../../nginx/...)" bash -c "! test -e /etc/nginx/sites-available/immich && ! test -L /etc/nginx/sites-enabled/immich"
t "nginx still valid after the purge" sudo nginx -t
sudo apt-get install -y "$DEB" > "$T/reinstall2.log" 2>&1; rc=$?
t "reinstall after the purge" bash -c "[ $rc = 0 ] && $(declare -f up); up"
t "a fresh nginx.env again, site not enabled" bash -c "sudo grep -qx 'SERVER_NAME=' $NG && ! test -e /etc/nginx/sites-enabled/immich"
sudo rm -rf $CA

printf '\n########## %s passed, %s failed\n' "$P" "$F"
for f in "${FAILS[@]}"; do echo "  FAILED: $f"; done
[ "$F" = 0 ]
