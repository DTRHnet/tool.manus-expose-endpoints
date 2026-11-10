#!/usr/bin/env bash
#
# tests/run-tests.sh — offline test suite for manus-expose-endpoints.
#
# The suite runs the real setup and watchdog scripts against a scratch
# filesystem plus stubs for systemctl, sshd, ss, chpasswd and bore, so every
# code path (including the ones that must fail) is exercised without touching
# the host or the network.
#
# Usage:
#   tests/run-tests.sh              run everything
#   tests/run-tests.sh parsing      run only cases whose name matches
#   VERBOSE=1 tests/run-tests.sh    show each script's output
#
# Exit status: 0 when every case passed.

set -uo pipefail

ROOT=$(cd -- "$(dirname -- "$0")/.." && pwd)
STUBS=$ROOT/tests/stubs
WORK=$ROOT/tests/.work
FILTER=${1:-}
VERBOSE=${VERBOSE:-0}

PASS=0
FAIL=0
FAILED_CASES=()
CURRENT=""
BG_PIDS=()

# ---------------------------------------------------------------------------
# Tiny assertion framework
# ---------------------------------------------------------------------------

record_pass() {
  PASS=$((PASS + 1))
  [ "$VERBOSE" = "1" ] && printf '    ok   %s\n' "$1"
  return 0
}

record_fail() {
  FAIL=$((FAIL + 1))
  printf '    FAIL %s\n' "$CURRENT: $1"
  if [ -n "${2:-}" ]; then
    printf '         expected: %s\n' "$2"
    printf '         actual  : %s\n' "$3"
  fi
  return 0
}

check_eq() { # description expected actual
  if [ "$2" = "$3" ]; then record_pass "$1"; else record_fail "$1" "$2" "$3"; fi
}

check_ne() { # description unexpected actual
  if [ "$2" != "$3" ]; then record_pass "$1"; else record_fail "$1" "not: $2" "$3"; fi
}

check_match() { # description regex actual
  if printf '%s' "$3" | grep -Eq -- "$2"; then
    record_pass "$1"
  else
    record_fail "$1" "matching /$2/" "$3"
  fi
}

check_file_has() { # description file needle
  if [ -r "$2" ] && grep -qF -- "$3" "$2"; then
    record_pass "$1"
  else
    record_fail "$1" "$2 to contain '$3'" "$([ -r "$2" ] && cat "$2" || printf '<missing file>')"
  fi
}

check_file_lacks() { # description file needle
  if [ -r "$2" ] && ! grep -qF -- "$3" "$2"; then
    record_pass "$1"
  else
    record_fail "$1" "$2 to not contain '$3'" "it did"
  fi
}

check_exists() { # description path
  if [ -e "$2" ]; then record_pass "$1"; else record_fail "$1" "$2 exists" "missing"; fi
}

check_absent() { # description path
  if [ ! -e "$2" ]; then record_pass "$1"; else record_fail "$1" "$2 is gone" "still present"; fi
}

# ---------------------------------------------------------------------------
# Case scaffolding
# ---------------------------------------------------------------------------

start_banner_server() { # port banner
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

fake_listener_process() { # argv0 -> prints pid
  bash -c "exec -a \"\$0\" sleep 900" "$1" >/dev/null 2>&1 &
  local pid=$!
  disown 2>/dev/null || true
  printf '%s' "$pid"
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

free_port() { # base
  python3 - "$1" <<'PY'
import socket, sys
base = int(sys.argv[1])
for port in range(base, base + 200):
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

begin_case() { # name
  CURRENT=$1
  CASE=$WORK/$1
  rm -rf "$CASE"
  mkdir -p "$CASE"/{etc/systemd/system,etc/ssh/sshd_config.d,etc/ssh,run,tmp,root,usr/local/bin,usr/local/lib/manus-expose-endpoints,state}
  printf 'Include /etc/ssh/sshd_config.d/*.conf\n' >"$CASE/etc/ssh/sshd_config"
  printf 'root:!:19700:0:99999:7:::\n' >"$CASE/etc/shadow"
  : >"$CASE/etc/ssh/ssh_host_ed25519_key"
  : >"$CASE/listeners"

  SSH_BANNER_PORT=$(free_port 22201)
  VNC_BANNER_PORT=$(free_port 22401)
  start_banner_server "$SSH_BANNER_PORT" "SSH-2.0-OpenSSH_9.6p1 Ubuntu-3ubuntu13"
  start_banner_server "$VNC_BANNER_PORT" "RFB 003.008"
  wait_listening "$SSH_BANNER_PORT" 25 ||
    printf '    (warning: the SSH banner server did not start)\n'
  wait_listening "$VNC_BANNER_PORT" 25 ||
    printf '    (warning: the VNC banner server did not start)\n' 

  VNC_LISTENER_PID=$(fake_listener_process "x11vnc -rfaufl -rfbauth /root/.vnc/passwd")
  SSHD_LISTENER_PID=$(fake_listener_process "sshd: /usr/sbin/sshd -D")
  printf '22 %s sshd\n5900 %s x11vnc\n' "$SSHD_LISTENER_PID" "$VNC_LISTENER_PID" >"$CASE/listeners"

  cp "$STUBS/bore" "$CASE/usr/local/bin/bore"
  chmod +x "$CASE/usr/local/bin/bore"

  export MEE_TEST_MODE=1
  export MEE_ETC_DIR=$CASE/etc
  export MEE_SYSTEMD_DIR=$CASE/etc/systemd/system
  export MEE_SSHD_CONFIG_DIR=$CASE/etc/ssh/sshd_config.d
  export MEE_SSHD_CONFIG=$CASE/etc/ssh/sshd_config
  export MEE_SHADOW_FILE=$CASE/etc/shadow
  export MEE_BIN_DIR=$CASE/usr/local/bin
  export MEE_LIB_DIR=$CASE/usr/local/lib/manus-expose-endpoints
  export MEE_RUN_DIR=$CASE/run
  export MEE_TMP_DIR=$CASE/tmp
  export MEE_BORE_BIN=$CASE/usr/local/bin/bore
  export MEE_WATCHDOG_BIN=$CASE/usr/local/bin/public-ssh-watchdog
  export MEE_SUPERVISE_BIN=$CASE/usr/local/bin/mee-supervise
  export MEE_SSH_LOG=$CASE/tmp/public-ssh-tunnel.log
  export MEE_VNC_LOG=$CASE/tmp/public-vnc-tunnel.log
  export MEE_WATCHDOG_LOG=$CASE/tmp/public-ssh-watchdog.log
  export MEE_SSH_PID_FILE=$CASE/tmp/public-ssh-tunnel.pid
  export MEE_VNC_PID_FILE=$CASE/tmp/public-vnc-tunnel.pid
  export MEE_PASSWORD_FILE=$CASE/tmp/public-ssh-password.txt
  export MEE_AUTHORIZED_KEYS=$CASE/root/authorized_keys
  export MEE_SYSTEMCTL=$STUBS/systemctl
  export MEE_SYSTEMD_RUNTIME_DIR=$CASE/state
  export MEE_SSHD_BIN=$STUBS/sshd
  export MEE_SS=$STUBS/ss
  export MEE_RELAY=127.0.0.1
  export MEE_SKIP_RELAY_CHECK=1
  export MEE_PROBE_TIMEOUT=2
  export MEE_PROBE_ATTEMPTS=1
  export MEE_MAX_WAIT=10
  export MEE_WATCHDOG_INTERVAL=1

  export PATH=$STUBS:$PATH
  export FAKE_SYSTEMD_DIR=$CASE/etc/systemd/system
  export FAKE_SYSTEMD_STATE=$CASE/state
  export FAKE_LISTENERS=$CASE/listeners
  export FAKE_BORE_MAP="22=$SSH_BANNER_PORT,5900=$VNC_BANNER_PORT"
  export FAKE_SYSTEMD_NOEXEC_UNITS="public-ssh-watchdog.service"
  export FAKE_SYSTEMD_UNAVAILABLE=0
  export FAKE_BORE_REJECT_PIN=0
  export FAKE_BORE_CRASH=0
  export FAKE_SSHD_BAD_CONFIG=0
  return 0
}

end_case() {
  local pid
  for pid in "${BG_PIDS[@]:-}"; do
    [ -n "$pid" ] && kill -KILL "$pid" 2>/dev/null
  done
  BG_PIDS=()
  [ -n "${CASE:-}" ] && pkill -f "$CASE" >/dev/null 2>&1
  wait 2>/dev/null
  return 0
}

run_setup() {
  # Preserve the previous run so a case can assert on an earlier invocation.
  [ -f "$CASE/out.log" ] && mv -f "$CASE/out.log" "$CASE/out.prev.log"
  [ -f "$CASE/err.log" ] && mv -f "$CASE/err.log" "$CASE/err.prev.log"
  bash "$ROOT/scripts/setup-public-ssh.sh" "$@" >"$CASE/out.log" 2>"$CASE/err.log"
  SETUP_STATUS=$?
  if [ "$VERBOSE" = "1" ]; then
    printf '    ---- stdout ----\n'
    sed 's/^/    | /' "$CASE/out.log"
    printf '    ---- stderr ----\n'
    sed 's/^/    | /' "$CASE/err.log"
  fi
  return 0
}

run_watchdog() {
  bash "$ROOT/scripts/public-ssh-watchdog.sh" >"$CASE/watchdog.log" 2>&1
  WATCHDOG_STATUS=$?
  if [ "$VERBOSE" = "1" ]; then
    sed 's/^/    | /' "$CASE/watchdog.log"
  fi
  return 0
}

should_run() {
  [ -z "$FILTER" ] && return 0
  case $1 in
    *"$FILTER"*) return 0 ;;
  esac
  return 1
}

# ---------------------------------------------------------------------------
# Cases
# ---------------------------------------------------------------------------

case_parsing() {
  begin_case parsing
  # Exercise the shared library helpers directly.
  local out
  out=$(
    # shellcheck source=scripts/lib/common.sh
    . "$ROOT/scripts/lib/common.sh"
    set +e
    cat >"$MEE_TMP_DIR/bore.log" <<'LOG'
2026-11-10T07:29:43.106754Z  INFO bore_cli::client: connected to server remote_port=51511
2026-11-10T07:29:43.106777Z  INFO bore_cli::client: listening at bore.pub:51511
LOG
    printf 'A:%s\n' "$(mee_parse_public_port "$MEE_TMP_DIR/bore.log" 0)"
    printf 'B:%s\n' "$(mee_parse_public_port "$MEE_TMP_DIR/bore.log" "$(mee_file_size "$MEE_TMP_DIR/bore.log")" || echo none)"
    printf 'C:%s\n' "$(mee_log_matches "$MEE_TMP_DIR/bore.log" 0 'listening at' && echo matched)"
    printf 'D:%s\n' "$(mee_valid_port 70000 || echo rejected)"
    printf 'E:%s\n' "$(mee_valid_port 0 || echo rejected)"
    printf 'F:%s\n' "$(mee_valid_port 65535 && echo accepted)"
    # Only lines written after the offset may be reported: append a second
    # assignment and parse from the previous size.
    offset=$(mee_file_size "$MEE_TMP_DIR/bore.log")
    printf '%s\n' '2026-11-10T07:31:00.000000Z  INFO bore_cli::client: listening at bore.pub:61000' >>"$MEE_TMP_DIR/bore.log"
    printf 'G:%s\n' "$(mee_parse_public_port "$MEE_TMP_DIR/bore.log" "$offset")"
    # Log rotation keeps the tail and caps the size.
    head -c 5000 /dev/zero | tr '\0' 'x' >"$MEE_TMP_DIR/big.log"
    printf 'TAILMARKER\n' >>"$MEE_TMP_DIR/big.log"
    mee_rotate_log "$MEE_TMP_DIR/big.log" 1000
    printf 'H:%s\n' "$(grep -c TAILMARKER "$MEE_TMP_DIR/big.log")"
    printf 'I:%s\n' "$([ "$(mee_file_size "$MEE_TMP_DIR/big.log")" -lt 1500 ] && echo small)"
    # State round-trip.
    mee_state_set FOO "bar baz"
    printf 'J:%s\n' "$(mee_state_get FOO)"
    mee_state_set FOO "replaced"
    printf 'K:%s\n' "$(mee_state_get FOO)"
    printf 'L:%s\n' "$(mee_state_get MISSING 2>/dev/null || echo none)"
    # A pid file must never be trusted blindly: a recorded pid is only signalled
    # when its command line matches the expected program.
    sleep 30 &
    victim=$!
    printf '%s\n' "$victim" >"$MEE_TMP_DIR/unrelated.pid"
    if mee_signal_if_matches "$MEE_TMP_DIR/unrelated.pid" "/nonexistent/mee-supervise" TERM; then
      printf 'M:signalled\n'
    else
      printf 'M:refused\n'
    fi
    sleep 0.3
    printf 'N:%s\n' "$(kill -0 "$victim" 2>/dev/null && echo alive)"
    kill -KILL "$victim" 2>/dev/null
  )
  check_match "public port parsed from bore log" '^A:51511$' "$(printf '%s\n' "$out" | sed -n 's/^A:/A:/p')"
  check_match "port search from offset finds nothing" '^B:none$' "$(printf '%s\n' "$out" | sed -n 's/^B:/B:/p')"
  check_match "log match helper works" '^C:matched$' "$(printf '%s\n' "$out" | grep '^C:')"
  check_match "port above 65535 rejected" '^D:rejected$' "$(printf '%s\n' "$out" | grep '^D:')"
  check_match "port 0 rejected" '^E:rejected$' "$(printf '%s\n' "$out" | grep '^E:')"
  check_match "port 65535 accepted" '^F:accepted$' "$(printf '%s\n' "$out" | grep '^F:')"
  check_match "only lines after the offset are parsed" '^G:61000$' "$(printf '%s\n' "$out" | grep '^G:')"
  check_match "rotation keeps the newest content" '^H:1$' "$(printf '%s\n' "$out" | grep '^H:')"
  check_match "rotation caps the file size" '^I:small$' "$(printf '%s\n' "$out" | grep '^I:')"
  check_match "state value with spaces round-trips" '^J:bar baz$' "$(printf '%s\n' "$out" | grep '^J:')"
  check_match "state value is replaced not duplicated" '^K:replaced$' "$(printf '%s\n' "$out" | grep '^K:')"
  check_match "missing state key reports nothing" '^L:none$' "$(printf '%s\n' "$out" | grep '^L:')"
  check_match "an unrelated pid is not signalled" '^M:refused$' "$(printf '%s\n' "$out" | grep '^M:')"
  check_match "the unrelated process is still alive" '^N:alive$' "$(printf '%s\n' "$out" | grep '^N:')"
  end_case
}

case_dry_run() {
  begin_case dry-run
  run_setup up --dry-run
  check_eq "dry run exits 0" 0 "$SETUP_STATUS"
  check_absent "dry run writes no SSH unit" "$CASE/etc/systemd/system/public-ssh-bore.service"
  check_absent "dry run writes no sshd drop-in" "$CASE/etc/ssh/sshd_config.d/00-manus-expose-endpoints.conf"
  check_absent "dry run writes no password file" "$CASE/tmp/public-ssh-password.txt"
  check_file_has "dry run prints the planned unit" "$CASE/out.log" "ExecStart=$CASE/usr/local/bin/bore local 22 --to 127.0.0.1"
  check_file_has "dry run says nothing changed" "$CASE/out.log" "dry run complete"
  end_case
}

case_setup_happy_path() {
  begin_case happy-path
  run_setup up
  check_eq "setup exits 0 when both endpoints verify" 0 "$SETUP_STATUS"
  check_file_has "SSH unit is installed" "$CASE/etc/systemd/system/public-ssh-bore.service" "ExecStart=$CASE/usr/local/bin/bore local 22 --to 127.0.0.1"
  check_file_has "VNC unit is installed" "$CASE/etc/systemd/system/public-vnc-bore.service" "ExecStart=$CASE/usr/local/bin/bore local 5900 --to 127.0.0.1"
  check_file_has "tunnel units cannot be rate-limited away" "$CASE/etc/systemd/system/public-ssh-bore.service" "StartLimitIntervalSec=0"
  check_file_has "watchdog unit is installed" "$CASE/etc/systemd/system/public-ssh-watchdog.service" "ExecStart=$CASE/usr/local/bin/public-ssh-watchdog"
  check_file_has "drop-in sorts before vendor files" "$CASE/etc/ssh/sshd_config.d/00-manus-expose-endpoints.conf" "PermitRootLogin yes"
  check_file_has "drop-in enables password auth" "$CASE/etc/ssh/sshd_config.d/00-manus-expose-endpoints.conf" "PasswordAuthentication yes"
  check_file_has "password file exists with the generated password" "$CASE/tmp/public-ssh-password.txt" ""
  check_eq "password file is mode 600" 600 "$(stat -c %a "$CASE/tmp/public-ssh-password.txt" 2>/dev/null)"
  check_match "report prints the SSH port" "SSH port +: $SSH_BANNER_PORT" "$(cat "$CASE/out.log")"
  check_match "report prints the VNC port" "VNC port +: $VNC_BANNER_PORT" "$(cat "$CASE/out.log")"
  check_match "report says the endpoint was verified" "verified end to end" "$(cat "$CASE/out.log")"
  check_file_has "VNC authentication is described from the listener" "$CASE/out.log" "configured by the existing VNC server"
  check_eq "state records the SSH port" "$SSH_BANNER_PORT" "$(sed -n 's/^SSH_PORT=//p' "$CASE/run/state")"
  check_eq "state records the supervisor" "systemd" "$(sed -n 's/^SUPERVISOR=//p' "$CASE/run/state")"
  end_case
}

case_pin_reuse() {
  begin_case pin-reuse
  run_setup up
  check_eq "first run succeeds" 0 "$SETUP_STATUS"
  local first_pin
  first_pin=$(sed -n 's/^PIN_SSH=//p' "$CASE/run/state")
  check_eq "the first run pins the assigned port" "$SSH_BANNER_PORT" "$first_pin"

  # A later refresh must ask the relay for the same public port.
  run_setup up
  check_eq "refresh succeeds" 0 "$SETUP_STATUS"
  check_file_has "refresh reuses the pinned port" \
    "$CASE/etc/systemd/system/public-ssh-bore.service" "-p $SSH_BANNER_PORT"
  check_file_has "report marks the port as pinned" "$CASE/out.log" "(pinned)"

  # --no-pin must drop the pin again.
  run_setup up --no-pin
  check_eq "refresh without a pin succeeds" 0 "$SETUP_STATUS"
  check_file_lacks "no-pin removes the pinned port" \
    "$CASE/etc/systemd/system/public-ssh-bore.service" "-p $SSH_BANNER_PORT"
  end_case
}

case_preferred_port() {
  begin_case preferred-port
  local wanted
  wanted=$(free_port 23001)
  start_banner_server "$wanted" "SSH-2.0-OpenSSH_9.6p1"
  run_setup up --preferred-ssh-port "$wanted"
  check_eq "explicit preferred port succeeds" 0 "$SETUP_STATUS"
  check_file_has "unit asks the relay for the requested port" \
    "$CASE/etc/systemd/system/public-ssh-bore.service" "-p $wanted"
  check_eq "state pins the requested port" "$wanted" "$(sed -n 's/^PIN_SSH=//p' "$CASE/run/state")"
  end_case
}

case_pin_rejected() {
  begin_case pin-rejected
  run_setup up
  check_eq "initial run succeeds" 0 "$SETUP_STATUS"
  # Now the relay refuses the remembered port: bore exits and the setup has to
  # notice and retry without the pin.
  export FAKE_BORE_REJECT_PIN=1
  run_setup up
  export FAKE_BORE_REJECT_PIN=0
  check_eq "setup recovers from a rejected pinned port" 0 "$SETUP_STATUS"
  check_file_has "the warning explains the fallback" "$CASE/err.log" "refused the pinned"
  check_file_lacks "the retried unit carries no pin" \
    "$CASE/etc/systemd/system/public-ssh-bore.service" "-p "
  end_case
}

case_no_vnc() {
  begin_case no-vnc
  run_setup up --no-vnc
  check_eq "SSH-only setup exits 0" 0 "$SETUP_STATUS"
  check_exists "SSH unit exists" "$CASE/etc/systemd/system/public-ssh-bore.service"
  check_absent "no VNC unit is written" "$CASE/etc/systemd/system/public-vnc-bore.service"
  check_file_has "report says VNC was skipped" "$CASE/out.log" "not published (--no-vnc)"
  check_eq "state records NO_VNC" 1 "$(sed -n 's/^NO_VNC=//p' "$CASE/run/state")"
  end_case
}

case_vnc_missing() {
  begin_case vnc-missing
  printf '22 %s sshd\n' "$SSHD_LISTENER_PID" >"$CASE/listeners"
  run_setup up
  check_ne "setup fails when nothing listens on the VNC port" 0 "$SETUP_STATUS"
  check_file_has "the failure names the missing VNC listener" "$CASE/err.log" "no VNC server is listening"
  check_absent "no drop-in is written before the preflight passes" \
    "$CASE/etc/ssh/sshd_config.d/00-manus-expose-endpoints.conf"
  check_absent "no tunnel unit is written when preflight fails" \
    "$CASE/etc/systemd/system/public-ssh-bore.service"
  end_case
}

case_sshd_conflict() {
  begin_case sshd-conflict
  # A vendor drop-in that sorts before ours and disables password auth. This is
  # exactly the Ubuntu cloud-init situation that silently broke the old script.
  printf 'PasswordAuthentication no\n' >"$CASE/etc/ssh/sshd_config.d/000-vendor-hardening.conf"
  run_setup up
  check_ne "setup refuses to publish without working password auth" 0 "$SETUP_STATUS"
  check_file_has "the error reports the effective values" "$CASE/err.log" "PasswordAuthentication=no"
  check_file_has "the error lists the conflicting file" "$CASE/err.log" "000-vendor-hardening.conf"
  check_absent "the drop-in is rolled back on failure" \
    "$CASE/etc/ssh/sshd_config.d/00-manus-expose-endpoints.conf"
  check_absent "no tunnel was started" "$CASE/etc/systemd/system/public-ssh-bore.service"
  end_case
}

case_unverified() {
  begin_case unverified
  # Replace the SSH banner with something that is not SSH: the endpoint exists,
  # but it is not what was asked for. The run must report that honestly.
  local pid
  for pid in "${BG_PIDS[@]}"; do kill -KILL "$pid" 2>/dev/null; done
  BG_PIDS=()
  sleep 0.2
  start_banner_server "$SSH_BANNER_PORT" "HTTP/1.1 400 Bad Request"
  wait_listening "$SSH_BANNER_PORT" 20 || printf '    (warning: banner server slow)\n'
  run_setup up
  check_eq "an unverifiable endpoint exits 3 (not 0, not 1)" 3 "$SETUP_STATUS"
  check_file_has "the report says NOT verified" "$CASE/out.log" "NOT verified"
  check_file_has "the report names the wrong protocol" "$CASE/err.log" "did not speak SSH"
  check_file_lacks "exit 3 is not reported as a setup failure" "$CASE/err.log" "setup failed"
  check_eq "state records the endpoint as unverified" "unverified" \
    "$(sed -n 's/^SSH_VERIFIED=//p' "$CASE/run/state")"
  check_eq "the unit is still installed and running" 0 \
    "$([ -f "$CASE/state/public-ssh-bore.service.active" ] && printf 0 || printf 1)"
  end_case
}

case_key_only() {
  begin_case key-only
  if ! command -v ssh-keygen >/dev/null 2>&1; then
    printf '    (skipped: ssh-keygen not available)\n'
    end_case
    return 0
  fi
  ssh-keygen -q -t ed25519 -N '' -f "$CASE/root/id_test" >/dev/null 2>&1
  run_setup up --ssh-key "$CASE/root/id_test.pub" --key-only
  check_eq "key-only setup exits 0" 0 "$SETUP_STATUS"
  check_file_has "the drop-in disables password auth" \
    "$CASE/etc/ssh/sshd_config.d/00-manus-expose-endpoints.conf" "PasswordAuthentication no"
  check_file_has "the requested key is authorized" "$CASE/root/authorized_keys" \
    "$(awk '{print $2}' "$CASE/root/id_test.pub")"
  check_absent "no password file is written in key-only mode" "$CASE/tmp/public-ssh-password.txt"
  check_file_has "the report says password login is off" "$CASE/out.log" "not enabled (key-only)"
  check_eq "state records KEY_ONLY" 1 "$(sed -n 's/^KEY_ONLY=//p' "$CASE/run/state")"

  run_setup up --key-only
  check_eq "--key-only without --ssh-key is a usage error" 2 "$SETUP_STATUS"
  end_case
}

case_doctor() {
  begin_case doctor
  run_setup up
  check_eq "setup succeeds" 0 "$SETUP_STATUS"
  run_setup doctor
  check_eq "doctor exits 0" 0 "$SETUP_STATUS"
  check_file_has "doctor reports the local SSH listener" "$CASE/out.log" "local SSH port 22 is listening"
  check_file_has "doctor reports the public endpoint" "$CASE/out.log" "answers an SSH banner"
  # The test relay (127.0.0.1:7835) has no control port, so doctor must report
  # exactly that rather than claiming everything is fine.
  check_file_has "doctor reports the unreachable relay honestly" "$CASE/out.log" "relay control port 127.0.0.1:7835 unreachable"
  check_file_has "doctor prints a conclusion" "$CASE/out.log" "Result:"
  end_case
}

case_status_and_json() {
  begin_case status-json
  run_setup up
  check_eq "setup succeeds" 0 "$SETUP_STATUS"
  run_setup status
  check_eq "status exits 0" 0 "$SETUP_STATUS"
  check_file_has "status shows the public SSH endpoint" "$CASE/out.log" "127.0.0.1:$SSH_BANNER_PORT -> localhost:22"
  check_file_has "status reports reachability" "$CASE/out.log" "public SSH reachable : reachable"
  run_setup status --json
  check_eq "status --json exits 0" 0 "$SETUP_STATUS"
  if command -v python3 >/dev/null 2>&1; then
    if python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$CASE/out.log" 2>/dev/null; then
      record_pass "status --json emits valid JSON"
    else
      record_fail "status --json emits valid JSON" "parseable JSON" "$(cat "$CASE/out.log")"
    fi
    check_eq "JSON carries the SSH port" "$SSH_BANNER_PORT" \
      "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["ssh"]["public_port"])' "$CASE/out.log" 2>/dev/null)"
  fi
  end_case
}

case_down_and_purge() {
  begin_case down-purge
  run_setup up
  check_eq "setup succeeds" 0 "$SETUP_STATUS"
  # The fake bore "publishes" real local banner servers; stop them so that the
  # public port behaves like a closed relay port after the tunnel dies.
  local pid
  for pid in "${BG_PIDS[@]}"; do kill -KILL "$pid" 2>/dev/null; done
  BG_PIDS=()
  sleep 0.3
  run_setup down
  check_eq "down exits 0 and confirms the ports are closed" 0 "$SETUP_STATUS"
  check_file_has "down reports the verified shutdown" "$CASE/out.log" "confirmed both public ports are closed"
  check_absent "down stops the SSH unit" "$CASE/state/public-ssh-bore.service.active"
  check_absent "down removes the pid file" "$CASE/tmp/public-ssh-tunnel.pid"
  check_exists "down keeps the password file by default" "$CASE/tmp/public-ssh-password.txt"

  run_setup down --purge
  check_eq "down --purge exits 0" 0 "$SETUP_STATUS"
  check_absent "purge removes the sshd drop-in" "$CASE/etc/ssh/sshd_config.d/00-manus-expose-endpoints.conf"
  check_absent "purge removes the password file" "$CASE/tmp/public-ssh-password.txt"
  check_absent "purge removes the logs" "$CASE/tmp/public-ssh-tunnel.log"
  check_absent "purge removes the state" "$CASE/run/state"
  check_eq "purge restores the previous root hash" "root:!:19700:0:99999:7:::" "$(cat "$CASE/etc/shadow")"
  end_case
}

case_fallback_supervisor() {
  begin_case fallback
  export FAKE_SYSTEMD_UNAVAILABLE=1
  run_setup up
  check_eq "setup works without systemd" 0 "$SETUP_STATUS"
  check_file_has "state records the fallback supervisor" "$CASE/run/state" "SUPERVISOR=fallback"
  check_file_has "the warning names the fallback" "$CASE/err.log" "systemd is not usable"
  check_exists "supervise binary is installed" "$CASE/usr/local/bin/mee-supervise"
  check_exists "a pid file is written for the SSH tunnel" "$CASE/tmp/public-ssh-tunnel.pid"
  check_match "report prints the SSH port" "SSH port +: $SSH_BANNER_PORT" "$(cat "$CASE/out.log")"

  run_setup status
  check_file_has "status shows the supervisor pid" "$CASE/out.log" "ssh supervisor pid"

  # Stop the fake "public" banner servers so the closed-port verification in
  # `down` sees what a real relay would: nothing.
  local pid
  for pid in "${BG_PIDS[@]}"; do kill -KILL "$pid" 2>/dev/null; done
  BG_PIDS=()
  sleep 0.3

  run_setup down --purge
  check_eq "down --purge exits 0 in fallback mode" 0 "$SETUP_STATUS"
  check_absent "the fallback supervisor is stopped" "$CASE/tmp/public-ssh-tunnel.pid"
  end_case
}

case_broken_systemd() {
  begin_case broken-systemd
  # systemd answers daemon-reload but cannot start units: a real failure mode in
  # containers where the manager is half-alive.
  export FAKE_SYSTEMCTL_RESTART_FAIL=1
  run_setup up
  export FAKE_SYSTEMCTL_RESTART_FAIL=0
  check_eq "setup still succeeds by falling back" 0 "$SETUP_STATUS"
  check_file_has "the warning explains the fallback" "$CASE/err.log" "switching to the built-in supervisor"
  check_file_has "state records the fallback supervisor" "$CASE/run/state" "SUPERVISOR=fallback"
  check_exists "a fallback supervisor pid file exists" "$CASE/tmp/public-ssh-tunnel.pid"
  check_match "the report still shows the public port" "SSH port +: $SSH_BANNER_PORT" "$(cat "$CASE/out.log")"
  end_case
}

case_watchdog_restarts_dead_unit() {
  begin_case watchdog-restart
  run_setup up
  check_eq "setup succeeds" 0 "$SETUP_STATUS"
  # Simulate a dead tunnel: the unit reports inactive and nothing is running.
  rm -f "$CASE/state/public-ssh-bore.service.active"
  MEE_WATCHDOG_ONCE=1 run_watchdog
  check_eq "one watchdog pass exits 0" 0 "$WATCHDOG_STATUS"
  check_file_has "the watchdog restarted the dead unit" "$CASE/tmp/public-ssh-watchdog.log" "event=restart tunnel=ssh reason=supervisor not running"
  check_file_has "the restart is logged as successful" "$CASE/tmp/public-ssh-watchdog.log" "event=restart_ok tunnel=ssh"
  check_exists "the unit is active again" "$CASE/state/public-ssh-bore.service.active"
  end_case
}

case_watchdog_heals_pin_rejection() {
  begin_case watchdog-pin
  run_setup up
  check_eq "setup succeeds" 0 "$SETUP_STATUS"
  # Pin a port the relay refuses, then let the watchdog notice.
  export FAKE_BORE_REJECT_PIN=1
  MEE_WATCHDOG_ONCE=0 run_setup up --preferred-ssh-port "$SSH_BANNER_PORT" >/dev/null 2>&1
  export FAKE_BORE_REJECT_PIN=0
  MEE_WATCHDOG_ONCE=1 run_watchdog
  check_eq "watchdog pass exits 0" 0 "$WATCHDOG_STATUS"
  check_file_has "the watchdog logged the rejected pin" "$CASE/tmp/public-ssh-watchdog.log" "event=pin_rejected"
  check_file_lacks "the unit was rewritten without the pin" \
    "$CASE/etc/systemd/system/public-ssh-bore.service" "-p "
  end_case
}

case_watchdog_probe_failure() {
  begin_case watchdog-probe
  run_setup up
  check_eq "setup succeeds" 0 "$SETUP_STATUS"
  # Stop answering on the public port: the relay path is dead while the bore
  # process stays alive. This is the failure systemd cannot see.
  local pid i
  for pid in "${BG_PIDS[@]}"; do kill -KILL "$pid" 2>/dev/null; done
  BG_PIDS=()
  sleep 0.3
  for i in 1 2 3 4 5 6 7 8; do
    MEE_WATCHDOG_ONCE=1 MEE_WATCHDOG_PROBE_EVERY=1 MEE_WATCHDOG_PROBE_FAIL_LIMIT=2 run_watchdog
  done
  check_file_has "the watchdog detects the dead public path" "$CASE/tmp/public-ssh-watchdog.log" "event=probe_failed"
  check_file_has "the watchdog restarts after repeated probe failures" "$CASE/tmp/public-ssh-watchdog.log" "reason=public endpoint unreachable"
  end_case
}

case_watchdog_rate_limit() {
  begin_case watchdog-rate-limit
  # Point the tunnel at a bore that always exits: every check wants a restart.
  OPENSSL_HASH=0
  cp "$STUBS/bore" "$CASE/usr/local/bin/bore"
  export FAKE_BORE_CRASH=1
  run_setup up >/dev/null 2>&1
  local i
  for i in 1 2 3 4 5 6 7 8; do
    MEE_WATCHDOG_ONCE=1 MEE_WATCHDOG_RESTART_BURST=2 run_watchdog
  done
  export FAKE_BORE_CRASH=0
  check_file_has "restarts are rate limited" "$CASE/tmp/public-ssh-watchdog.log" "event=restart_throttled"
  end_case
}

# ---------------------------------------------------------------------------
# Runner
# ---------------------------------------------------------------------------

mkdir -p "$WORK"

CASES=(
  case_parsing
  case_dry_run
  case_setup_happy_path
  case_pin_reuse
  case_preferred_port
  case_pin_rejected
  case_no_vnc
  case_vnc_missing
  case_sshd_conflict
  case_unverified
  case_key_only
  case_doctor
  case_status_and_json
  case_down_and_purge
  case_fallback_supervisor
  case_broken_systemd
  case_watchdog_restarts_dead_unit
  case_watchdog_heals_pin_rejection
  case_watchdog_probe_failure
  case_watchdog_rate_limit
)

printf 'manus-expose-endpoints test suite\n'
printf '============================================================\n'
for case_fn in "${CASES[@]}"; do
  name=${case_fn#case_}
  should_run "$name" || continue
  printf '  %s\n' "$name"
  "$case_fn"
  end_case
done

printf '============================================================\n'
printf '  passed: %s   failed: %s\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf '  RESULT: FAIL\n'
  exit 1
fi
printf '  RESULT: PASS\n'
exit 0
