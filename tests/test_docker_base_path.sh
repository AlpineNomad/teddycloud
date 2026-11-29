#!/bin/bash
# Run inside the built image with --network none and a fresh /data mount.
# Optionally mount 0.7.0p1's contrib/data/www at /previous-www (read-only)
# to exercise migration of the retired legacy UI.
set -euo pipefail

fail() { echo "FAIL: $*" >&2; exit 1; }
stop_server() {
  if [ -n "${entrypoint_pid:-}" ]; then
    pkill -TERM -x teddycloud || true
    wait "${entrypoint_pid}" || true
    entrypoint_pid=
  fi
}
trap stop_server EXIT

test ! -e /data/config/config.ini || fail 'test requires an empty /data'
TEDDYCLOUD_BASE_PATH=/data DOCKER_TEST=1 /docker-entrypoint.sh > /tmp/base-path-fresh.log 2>&1
test -s /data/config/config.ini || fail 'configuration was not created in /data'
test ! -e /teddycloud/config/config.ini || fail 'server fell back to the image directory'
cmp /teddycloud/data/www/web/index.html /data/data/www/web/index.html
for dir in certs/server certs/server_tb2 certs/client data/content/default data/library data/firmware data/cache data/www/plugins data/www/custom_img; do
  test -d "/data/$dir" || fail "missing $dir"
done
echo 'PASS: a fresh custom base is initialized without falling back to /etc/teddycloud'

cat >> /data/config/config.ini <<'CONFIG'
cloud.enabled=false
core.tonies_json_auto_update=false
tonie_json.cache_preload=false
mqtt.enabled=false
mqtt_server.enabled=false
core.host_url=http://persistent.example.invalid
CONFIG
for file in data/content/default/keep data/library/keep data/www/plugins/keep data/www/custom_img/keep; do
  echo 'persistent user data' > "/data/$file"
done
# The Docker self-test skips certificate generation. Prepare real certificates
# before recording the files a normal startup must preserve.
teddycloud --base_path /data --generate-server-certs > /tmp/base-path-certs.log 2>&1
test -s /data/certs/server/ca-root.pem || fail 'no TB1 test CA'
test -s /data/certs/server_tb2/ca-root.pem || fail 'no TB2 test CA'
find /data/certs -type f -exec sha256sum '{}' + | sort > /tmp/base-path-certs.before
echo 'old web UI' > /data/data/www/web/index.html
if [ -d /previous-www ]; then
  mkdir -p /data/data/www/library
  cp /previous-www/legacy.html /data/data/www/
  cp /previous-www/library/*.js /data/data/www/library/
  echo 'local changes' > /data/data/www/library/esptool.js
fi

PUID=1000 PGID=1000 TEDDYCLOUD_BASE_PATH=/data /docker-entrypoint.sh > /tmp/base-path-server.log 2>&1 &
entrypoint_pid=$!
ready=false
for ((attempt = 0; attempt < 100; attempt++)); do
  if curl -fsS --max-time 1 http://127.0.0.1/api/settings/get/internal.basedirfull > /tmp/base-path-actual 2>/dev/null; then
    ready=true
    break
  fi
  kill -0 "$entrypoint_pid" 2>/dev/null || { cat /tmp/base-path-server.log; fail 'server exited'; }
  sleep 0.1
done
"$ready" || { cat /tmp/base-path-server.log; fail 'server did not become ready'; }
test "$(cat /tmp/base-path-actual)" = /data || fail 'API reports a different base path'
test "$(curl -fsS http://127.0.0.1/api/settings/get/core.host_url)" = http://persistent.example.invalid || fail 'saved configuration was not loaded'
curl -fsS http://127.0.0.1/web/ > /tmp/base-path-web.html
cmp /teddycloud/data/www/web/index.html /tmp/base-path-web.html
if [ -d /previous-www ]; then
  for path in legacy.html library/babel.js library/react-dom.development.js library/react.development.js; do
    test ! -e "/data/data/www/$path" || fail "retired asset survived the upgrade: $path"
  done
  test "$(cat /data/data/www/library/esptool.js)" = 'local changes' || fail 'modified legacy asset was removed'
  test "$(curl -sS -o /dev/null -w '%{http_code}' http://127.0.0.1/legacy.html)" = 404 || fail 'retired UI is still served'
  echo 'PASS: upgrading removes the retired UI and preserves local edits'
fi
stop_server
for file in data/content/default/keep data/library/keep data/www/plugins/keep data/www/custom_img/keep; do
  test "$(cat "/data/$file")" = 'persistent user data' || fail "overwrote $file"
done
find /data/certs -type f -exec sha256sum '{}' + | sort > /tmp/base-path-certs.after
cmp /tmp/base-path-certs.before /tmp/base-path-certs.after
echo 'PASS: HTTP uses /data, web UI is refreshed, configuration/certificates/user files survive restart'

TEDDYCLOUD_BASE_PATH='/custom data/' DOCKER_TEST=1 /docker-entrypoint.sh > /tmp/base-path-spaces.log 2>&1
test -s '/custom data/config/config.ini' || fail 'path with spaces was not used'
test ! -e /teddycloud/config/config.ini || fail 'path with spaces caused fallback'
echo 'PASS: an absolute path with spaces and a trailing slash works'

set +e
TEDDYCLOUD_BASE_PATH='"/data"' DOCKER_TEST=1 /docker-entrypoint.sh > /tmp/base-path-quotes.log 2>&1
invalid_status=$?
set -e
test "$invalid_status" = 64 || fail 'literal quotes must produce a clear configuration error'
echo 'PASS: literal quote characters are rejected'

TEDDYCLOUD_BASE_PATH=/teddycloud/ DOCKER_TEST=1 /docker-entrypoint.sh > /tmp/base-path-default.log 2>&1
test -s /teddycloud/config/config.ini || fail 'default base no longer works'
echo 'PASS: the default base path still works'
