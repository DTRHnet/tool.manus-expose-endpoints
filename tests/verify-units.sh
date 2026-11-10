#!/usr/bin/env bash
#
# tests/verify-units.sh — render the systemd units and have systemd itself check
# them. Catches typos, unknown directives, and anything else that would only
# show up as a failed `systemctl start` on a real sandbox.
#
# Usage: tests/verify-units.sh

set -uo pipefail

ROOT=$(cd -- "$(dirname -- "$0")/.." && pwd)
TMP=$(mktemp -d)

cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

if ! command -v systemd-analyze >/dev/null 2>&1; then
  printf 'skipped: systemd-analyze is not installed\n'
  exit 0
fi

mkdir -p "$TMP/bin" "$TMP/units"

# Stand-ins with the exact paths referenced by the units, so verify does not
# complain about missing executables.
printf '#!/bin/sh\nexit 0\n' >"$TMP/bin/bore"
printf '#!/bin/sh\nexit 0\n' >"$TMP/bin/public-ssh-watchdog"
chmod +x "$TMP/bin/bore" "$TMP/bin/public-ssh-watchdog"

MEE_LIB_DIR=$ROOT/scripts/lib \
  MEE_BORE_BIN=$TMP/bin/bore \
  MEE_WATCHDOG_BIN=$TMP/bin/public-ssh-watchdog \
  MEE_SYSTEMD_DIR=$TMP/units \
  MEE_TMP_DIR=$TMP \
  MEE_SSH_LOG=$TMP/ssh.log \
  MEE_VNC_LOG=$TMP/vnc.log \
  MEE_WATCHDOG_LOG=$TMP/dog.log \
  bash -c '
    set -uo pipefail
    . "$MEE_LIB_DIR/common.sh"
    mee_render_tunnel_unit ssh 22222 >"$MEE_SYSTEMD_DIR/public-ssh-bore.service"
    mee_render_tunnel_unit vnc >"$MEE_SYSTEMD_DIR/public-vnc-bore.service"
    mee_render_watchdog_unit >"$MEE_SYSTEMD_DIR/public-ssh-watchdog.service"
  ' || {
  printf 'could not render the units\n'
  exit 1
}

status=0
for unit in "$TMP"/units/*.service; do
  printf 'verifying %s\n' "${unit##*/}"
  if ! out=$(systemd-analyze verify "$unit" 2>&1); then
    printf '%s\n' "$out" | sed 's/^/  /'
    status=1
    continue
  fi
  # Ignore complaints about unrelated host units pulled in by dependencies.
  if printf '%s\n' "$out" | grep -v -- '->' | grep -Ev '^$|has been removed and it is ignored' |
    grep -q .; then
    printf '%s\n' "$out" | sed 's/^/  /'
    status=1
  fi
done

if [ "$status" -eq 0 ]; then
  printf 'all units verified\n'
fi
exit "$status"
