#!/bin/bash

set -o errexit
set -o pipefail
set -o nounset
# set -o xtrace

# Set TEDDYCLOUD_BASE_PATH=/data for installations with a single data volume.
BASE_PATH="${TEDDYCLOUD_BASE_PATH:-/teddycloud}"
case "${BASE_PATH}" in
  /*) ;;
  *)
    echo 'TEDDYCLOUD_BASE_PATH must be an absolute path, e.g. /data (without literal quote characters).' >&2
    exit 64
    ;;
esac
mkdir -p "${BASE_PATH}"
# Resolve trailing slashes and symlinks before comparing with the image directory.
BASE_PATH="$(cd "${BASE_PATH}" && pwd -P)"
readonly BASE_PATH
echo "Using teddyCloud base path: ${BASE_PATH}"
mkdir -p \
  "${BASE_PATH}/config" \
  "${BASE_PATH}/certs/server" "${BASE_PATH}/certs/server_tb2" "${BASE_PATH}/certs/client" \
  "${BASE_PATH}/data/content/default" "${BASE_PATH}/data/library" \
  "${BASE_PATH}/data/firmware" "${BASE_PATH}/data/cache" \
  "${BASE_PATH}/data/www/custom_img" "${BASE_PATH}/data/www/plugins"

# The Dockerfiles ship the web UI under /teddycloud. Refresh those application
# files on every start so a persistent custom base also receives image updates.
# User uploads, plugins, configuration, content and certificates are not copied.
if [ "${BASE_PATH}" != "$(cd /teddycloud && pwd -P)" ]; then
  (
    shopt -s dotglob nullglob
    for asset in /teddycloud/data/www/*; do
      case "${asset##*/}" in
        custom_img|plugins) continue ;;
      esac
      cp -R -- "${asset}" "${BASE_PATH}/data/www/"
    done
    # Remove files shipped with 0.7.0p1's retired legacy UI from existing
    # volumes. Only remove the original packaged contents, never local edits.
    cd "${BASE_PATH}/data/www"
    while read -r checksum path; do
      [[ -f "$path" && ! -L "$path" && ! -L "${path%/*}" ]] || continue
      if printf '%s  %s\n' "$checksum" "$path" | sha256sum -c - >/dev/null 2>&1; then
        rm -- "$path"
      fi
    done <<'RETIRED_ASSETS'
47cdd8813755adf4b6b9eac0796c2c46a4fd555f299c0c5ba3e379d6bf590a7d  legacy.html
2ff4b99994bc48f2555a82b29b767081fd9fdffb375f731a67b40103d1dd9cdf  library/babel.js
6308e62b900580efe5cff339a4362b73eb9f89d9a1612c4f33606787feffce54  library/esptool.js
733ffef3d12f49b6275ba47c5d7824c7e948b7e102fd5a1ef9b5b980ee5d9dda  library/react-dom.development.js
75bf60f3ea0e3cbcdbdecc902eeb842b6cbe39db8e62f1fa7f91a755d51d020c  library/react.development.js
RETIRED_ASSETS
  )
fi
cd "${BASE_PATH}"

# PUID/PGID support: if set and non-zero, drop privileges to that user before
# running teddycloud. When unset or 0, behavior is unchanged (runs as root).
#
# This pairs with `setcap 'cap_net_bind_service=+ep'` on /usr/local/bin/teddycloud
# in the Dockerfile so the non-root user can still bind ports 80/443.
RUN_AS=()
if [ -n "${PUID:-}" ] && [ -n "${PGID:-}" ] && [ "${PUID}" != "0" ] && [ "${PGID}" != "0" ]; then
  # Pick whichever drop-privs helper is installed: gosu (Debian/Ubuntu) or
  # su-exec (Alpine). Both have the same calling convention (`<helper> user cmd...`).
  if command -v gosu >/dev/null 2>&1; then
    DROP_PRIVS="gosu"
  elif command -v su-exec >/dev/null 2>&1; then
    DROP_PRIVS="su-exec"
  else
    echo "PUID/PGID set but neither gosu nor su-exec is installed; cannot drop privileges." >&2
    exit 1
  fi

  # Resolve the requested ids to an account. Reuse whatever already owns them --
  # the ubuntu base image ships `ubuntu` at 1000:1000, and 1000 is the most
  # common PUID/PGID value -- and only create teddy when they are free. Both
  # steps are best-effort: the privilege drop below names the numeric uid:gid,
  # which gosu and su-exec accept with no passwd entry at all.
  if ! getent group "${PGID}" >/dev/null 2>&1; then
    groupadd -o -g "${PGID}" teddy \
      || echo "groupadd -g ${PGID} teddy failed; using the numeric gid" >&2
  fi
  if ! getent passwd "${PUID}" >/dev/null 2>&1; then
    useradd -o -u "${PUID}" -g "${PGID}" -M -s /bin/bash teddy \
      || echo "useradd -u ${PUID} teddy failed; using the numeric uid" >&2
  fi

  echo "Adjusting ${BASE_PATH} ownership to ${PUID}:${PGID}..."
  chown -R "${PUID}:${PGID}" "${BASE_PATH}"

  run_user="$(getent passwd "${PUID}" | cut -d: -f1 || true)"
  run_group="$(getent group "${PGID}" | cut -d: -f1 || true)"
  RUN_AS=("${DROP_PRIVS}" "${PUID}:${PGID}")
  echo "Will run teddycloud as ${PUID}:${PGID} (${run_user:-no passwd entry}:${run_group:-no group entry}) via ${DROP_PRIVS}"
fi

# settings_init otherwise tries /etc/teddycloud after a failed config write,
# which can make a container appear healthy while it ignores the data volume.
# shellcheck disable=SC2016  # The child shell expands $1 and its own variables.
if ! "${RUN_AS[@]}" sh -c '
  probe=$(mktemp "$1/config/.write-test.XXXXXX") || exit 1
  rm "$probe" || exit 1
  for config in "$1/config/config.ini" "$1/config/config.overlay.ini"; do
    if [ -e "$config" ] && { [ ! -r "$config" ] || [ ! -w "$config" ]; }; then
      exit 1
    fi
  done
' sh "${BASE_PATH}"; then
  echo "Cannot read/write ${BASE_PATH}/config; check volume permissions (including NFS permissions)." >&2
  exit 73
fi

if [ -n "${DOCKER_TEST:-}" ]; then
  echo "Running teddycloud --docker-test..."
  LSAN_OPTIONS=detect_leaks=0 "${RUN_AS[@]}" teddycloud --base_path "${BASE_PATH}" --docker-test
else
  # teddycloud requests an in-place restart by exiting with RETURNCODE_USER_RESTART
  # (-2 in the source), which the shell receives as the unsigned 8-bit code 254.
  # Restart the process on that code; for any other exit code, leave the loop and
  # let Docker's restart policy (if configured) decide what happens next.
  readonly RESTART_CODE=254
  while true
  do
    # Disable errexit only around the long-running process: a non-zero exit (a
    # crash, or a user-requested restart/quit) must NOT abort the loop before we
    # have inspected the exit code below.
    set +o errexit
    if [ -n "${STRACE:-}" ]; then
      echo "Running teddycloud with strace..."
      "${RUN_AS[@]}" strace -t -T teddycloud --base_path "${BASE_PATH}"
    else
      echo "Running teddycloud..."
      "${RUN_AS[@]}" teddycloud --base_path "${BASE_PATH}"
    fi
    retVal=$?
    set -o errexit
    echo "teddycloud exited with code $retVal"
    if [ "$retVal" -ne "$RESTART_CODE" ]; then
      exit "$retVal"
    fi
    echo "Restarting teddycloud..."
  done
fi
