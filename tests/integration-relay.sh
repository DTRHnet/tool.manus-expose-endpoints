#!/usr/bin/env bash
#
# tests/integration-relay.sh — end-to-end test against the real bore.pub relay.
#
# This is the only test that touches the network. It starts two local banner
# servers, publishes them with the *real* bore client through the *real* relay,
# and then checks the things that unit tests cannot: that the relay path really
# works, that a public port is really assigned, that the banner probe really
# proves reachability, that a pinned port survives a refresh, and that closing
# the endpoint really closes it.
#
# It never touches the host: no packages, no systemd units, no /etc files, no
# root account changes. systemd is unavailable here, so this also exercises the
# fallback supervisor path with a real tunnel.
#
# Usage:
#   RUN_NETWORK_TESTS=1 tests/integration-relay.sh
#   BORE_BIN=/path/to/bore RUN_NETWORK_TESTS=1 tests/integration-relay.sh

set -uo pipefail

if [ "${RUN_NETWORK_TESTS:-0}" != "1" ]; then
  printf 'skipped: set RUN_NETWORK_TESTS=1 to run the network integration test\n'
  exit 0
fi

ROOT=$(cd -- "$(dirname -- "$0")/.." && pwd)
WORK=$ROOT/tests/.work/integration
PASS=0
FAIL=0
BG_PIDS=()

cleanup() {
  local pid
  for pid in "${BG_PIDS[@]:-}"; do
    [ -n "$pid" ] && kill -KILL "$pid" 2>/dev/null
  done
  [ -n "${CASE_DIR:-}" ] && pkill -f "$CASE_DIR" >/dev/null 2>&1
  find "$WORK" -name '*.pid' -type f 2>/dev/null | while read -r f; do
    pid=$(tr -d '[:space:]' <"$f" 2>/dev/null || true)
    [ -n "$pid" ] && [ -r "/proc/$pid" ] && kill -KILL "$pid" 2>/dev/null
  done
}

trap cleanup EXIT

check() { # description expected actual
  if [ "$2" = "$3" ]; then
    PASS=$((PASS + 1))
    printf '  ok   %s\n' "$1"
  else
    FAIL=$((FAIL + 1))
    printf '  FAIL %s (expected: %s, actual: %s)\n' "$1" "$2" "$3"
  fi
}

free_port() {
  python3 - "$1" <<'PY'
import socket, sys
base = int(sys.argv[1])
for port in range(base, base + 400):
    s = socket.socket()
    try:
        s.bind(("127.0.0.1", port))
    except OSError:
        continue
    else:
        s.close()
        print(port)
        break
PY
}

banner_server() { # port banner
  python3 - "$1" "$2" <<'PY' &
import socket, sys
port = int(sys.argv[1])
banner = sys.argv[2].encode()
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", port))
s.listen(16)
while True:
    try:
        conn, _ = s.accept()
    except OSError:
        break
    try:
        conn.sendall(banner)
    except OSError:
        pass
    conn.close()
PY
  BG_PIDS+=("$!")
  disown 2>/dev/null || true
}

wait_listening() { # port timeout_s
  local port=$1 limit=${2:-10} waited=0
  while [ "$waited" -lt "$limit" ]; do
    if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then return 0; fi
    sleep 0.2
    waited=$((waited + 1))
  done
  return 1
}

# --- bore client -----------------------------------------------------------

BORE_BIN=${BORE_BIN:-$ROOT/.work/bin/bore}
if [ ! -x "$BORE_BIN" ]; then
  mkdir -p "$ROOT/.work/bin"
  printf '  fetching the bore client\n'
  curl -fsSL --retry 3 -o "$ROOT/.work/bore.tgz" \
    "https://github.com/ekzhang/bore/releases/download/v0.6.0/bore-v0.6.0-x86_64-unknown-linux-musl.tar.gz" ||
    { printf '  FAIL could not download bore\n'; exit 1; }
  tar -xzf "$ROOT/.work/bore.tgz" -C "$ROOT/.work/bin" bore || {
    printf '  FAIL could not extract bore\n'
    exit 1
  }
  chmod +x "$ROOT/.work/bin/bore"
fi

# --- scratch root ----------------------------------------------------------

CASE_DIR=$WORK
rm -rf "$CASE_DIR"
mkdir -p "$CASE_DIR"/{etc/systemd/system,etc/ssh/sshd_config.d,etc/ssh,run,tmp,root,usr/local/bin,usr/local/lib/manus-expose-endpoints,state,stubpath}
printf 'Include /etc/ssh/sshd_config.d/*.conf\n' >"$CASE_DIR/etc/ssh/sshd_config"
printf 'root:!:19700:0:99999:7:::\n' >"$CASE_DIR/etc/shadow"
: >"$CASE_DIR/etc/ssh/ssh_host_ed25519_key"
cp "$BORE_BIN" "$CASE_DIR/usr/local/bin/bore"
# chpasswd is the one stub: this test must not change the host root password.
ln -sf "$ROOT/tests/stubs/chpasswd" "$CASE_DIR/stubpath/chpasswd"

SSH_LOCAL=$(free_port 24001)
VNC_LOCAL=$(free_port 24401)
banner_server "$SSH_LOCAL" "SSH-2.0-IntegrationTest"
banner_server "$VNC_LOCAL" "RFB 003.008"
wait_listening "$SSH_LOCAL" 50 || { printf '  FAIL the local SSH banner server did not start\n'; exit 1; }
wait_listening "$VNC_LOCAL" 50 || { printf '  FAIL the local VNC banner server did not start\n'; exit 1; }

export MEE_TEST_MODE=1
export MEE_ETC_DIR=$CASE_DIR/etc
export MEE_SYSTEMD_DIR=$CASE_DIR/etc/systemd/system
export MEE_SSHD_CONFIG_DIR=$CASE_DIR/etc/ssh/sshd_config.d
export MEE_SSHD_CONFIG=$CASE_DIR/etc/ssh/sshd_config
export MEE_SHADOW_FILE=$CASE_DIR/etc/shadow
export MEE_BIN_DIR=$CASE_DIR/usr/local/bin
export MEE_LIB_DIR=$CASE_DIR/usr/local/lib/manus-expose-endpoints
export MEE_RUN_DIR=$CASE_DIR/run
export MEE_TMP_DIR=$CASE_DIR/tmp
export MEE_BORE_BIN=$CASE_DIR/usr/local/bin/bore
export MEE_WATCHDOG_BIN=$CASE_DIR/usr/local/bin/public-ssh-watchdog
export MEE_SUPERVISE_BIN=$CASE_DIR/usr/local/bin/mee-supervise
export MEE_SSH_LOG=$CASE_DIR/tmp/public-ssh-tunnel.log
export MEE_VNC_LOG=$CASE_DIR/tmp/public-vnc-tunnel.log
export MEE_WATCHDOG_LOG=$CASE_DIR/tmp/public-ssh-watchdog.log
export MEE_SSH_PID_FILE=$CASE_DIR/tmp/public-ssh-tunnel.pid
export MEE_VNC_PID_FILE=$CASE_DIR/tmp/public-vnc-tunnel.pid
export MEE_PASSWORD_FILE=$CASE_DIR/tmp/public-ssh-password.txt
export MEE_AUTHORIZED_KEYS=$CASE_DIR/root/authorized_keys
export MEE_SSHD_BIN=$ROOT/tests/stubs/sshd
# This host has no systemd; point the runtime check at a path that cannot exist
# so the fallback supervisor is exercised with a real tunnel.
export MEE_SYSTEMD_RUNTIME_DIR=$CASE_DIR/no-systemd-here
export MEE_RELAY=bore.pub
export MEE_MAX_WAIT=30
export FAKE_SSHD_BAD_CONFIG=0
export PATH=$CASE_DIR/stubpath:$PATH

printf 'manus-expose-endpoints live relay integration test\n'
printf '============================================================\n'
printf '  relay      : %s\n' "$MEE_RELAY"
printf '  local ports: ssh %s, vnc %s\n' "$SSH_LOCAL" "$VNC_LOCAL"

# --- first run -------------------------------------------------------------

bash "$ROOT/scripts/setup-public-ssh.sh" up --ssh-port "$SSH_LOCAL" --vnc-port "$VNC_LOCAL" \
  >"$CASE_DIR/up1.log" 2>"$CASE_DIR/up1.err"
UP1=$?
SSH_PUBLIC=$(sed -n 's/^SSH_PORT=//p' "$CASE_DIR/run/state" 2>/dev/null)
VNC_PUBLIC=$(sed -n 's/^VNC_PORT=//p' "$CASE_DIR/run/state" 2>/dev/null)

check "setup exit code" 0 "$UP1"
check "a public SSH port was assigned" "yes" "$([ -n "$SSH_PUBLIC" ] && printf yes || printf no)"
check "a public VNC port was assigned" "yes" "$([ -n "$VNC_PUBLIC" ] && printf yes || printf no)"

if [ "$UP1" -ne 0 ]; then
  printf '  ---- stderr ----\n'
  sed 's/^/  | /' "$CASE_DIR/up1.err"
  printf '  ---- ssh tunnel log ----\n'
  sed 's/^/  | /' "$MEE_SSH_LOG" 2>/dev/null
fi

# The probe must have reached our banner server *through the relay*.
BANNER=$(timeout 10 bash -c 'exec 3<>"/dev/tcp/$1/$2"; IFS= read -r -t 5 line <&3; printf "%s" "$line"' \
  _ "$MEE_RELAY" "$SSH_PUBLIC" 2>/dev/null | tr -d '\r')
check "public SSH port answers the local SSH banner through the relay" "SSH-2.0-IntegrationTest" "$BANNER"

RFB=$(timeout 10 bash -c 'exec 3<>"/dev/tcp/$1/$2"; IFS= read -r -t 5 line <&3; printf "%s" "$line"' \
  _ "$MEE_RELAY" "$VNC_PUBLIC" 2>/dev/null | tr -d '\r')
check "public VNC port answers the local RFB banner through the relay" "RFB 003.008" "$RFB"

check "the run reported a verified endpoint" "yes" \
  "$(grep -q 'verified end to end' "$CASE_DIR/up1.log" && printf yes || printf no)"

# --- status ----------------------------------------------------------------

bash "$ROOT/scripts/setup-public-ssh.sh" status >"$CASE_DIR/status.log" 2>&1
check "status reports the SSH endpoint as reachable" "yes" \
  "$(grep -q "public SSH reachable : reachable" "$CASE_DIR/status.log" && printf yes || printf no)"

# --- refresh keeps the pinned port ----------------------------------------

bash "$ROOT/scripts/setup-public-ssh.sh" up --ssh-port "$SSH_LOCAL" --vnc-port "$VNC_LOCAL" \
  >"$CASE_DIR/up2.log" 2>"$CASE_DIR/up2.err"
UP2=$?
SSH_PUBLIC_2=$(sed -n 's/^SSH_PORT=//p' "$CASE_DIR/run/state" 2>/dev/null)
check "refresh exit code" 0 "$UP2"
if [ "$UP2" -ne 0 ]; then
  printf '  ---- refresh stderr ----\n'
  sed 's/^/  | /' "$CASE_DIR/up2.err"
fi
check "refresh keeps the same public SSH port (pinned)" "$SSH_PUBLIC" "$SSH_PUBLIC_2"
check "refresh reports the pin" "yes" \
  "$(grep -q '(pinned)' "$CASE_DIR/up2.log" && printf yes || printf no)"

BANNER2=$(timeout 10 bash -c 'exec 3<>"/dev/tcp/$1/$2"; IFS= read -r -t 5 line <&3; printf "%s" "$line"' \
  _ "$MEE_RELAY" "$SSH_PUBLIC_2" 2>/dev/null | tr -d '\r')
check "the pinned port still reaches the tunnel after a refresh" "SSH-2.0-IntegrationTest" "$BANNER2"

# --- watchdog sees a healthy tunnel ---------------------------------------

MEE_WATCHDOG_ONCE=1 bash "$ROOT/scripts/public-ssh-watchdog.sh" >/dev/null 2>&1
check "one watchdog pass exits cleanly" 0 "$?"
check "the watchdog logged a start event" "yes" \
  "$(grep -q 'event=watchdog_started' "$MEE_WATCHDOG_LOG" && printf yes || printf no)"
check "the watchdog restarted nothing while healthy" "no" \
  "$(grep -q 'event=restart ' "$MEE_WATCHDOG_LOG" && printf yes || printf no)"

# --- close -----------------------------------------------------------------

bash "$ROOT/scripts/setup-public-ssh.sh" down >"$CASE_DIR/down.log" 2>&1
check "down exits cleanly" 0 "$?"
sleep 2
AFTER=$(timeout 8 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$MEE_RELAY" "$SSH_PUBLIC" 2>/dev/null && printf open || printf closed)
check "the public port is closed after down" "closed" "$AFTER"
check "no bore process is left behind" "none" \
  "$(pgrep -f "$CASE_DIR/usr/local/bin/bore" >/dev/null 2>&1 && printf some || printf none)"

printf '============================================================\n'
printf '  passed: %s   failed: %s\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf '  RESULT: FAIL\n'
  exit 1
fi
printf '  RESULT: PASS\n'
exit 0
