#!/usr/bin/env bash
# shellcheck shell=bash
#
# common.sh — shared helpers for the manus-expose-endpoints skill.
#
# Both entry points (setup-public-ssh.sh and public-ssh-watchdog.sh) source this
# file so that they cannot drift apart on paths, unit contents, port parsing or
# health probing. Everything that a second script needs to agree on lives here
# exactly once.
#
# Every path and tunable is overridable through the environment. That is how the
# test suite runs the full workflow inside a throwaway directory instead of
# touching the real system, and it is why no absolute path is duplicated in the
# other scripts.

# ---------------------------------------------------------------------------
# Configuration (environment wins over these defaults, in this exact order)
# ---------------------------------------------------------------------------

# Public relay. bore.pub is the shared demo relay; anything speaking the bore
# protocol works, e.g. your own `bore server`.
: "${MEE_RELAY:=bore.pub}"

# Local service ports that get published.
: "${MEE_SSH_LOCAL_PORT:=22}"
: "${MEE_VNC_LOCAL_PORT:=5900}"

# systemd unit names.
: "${MEE_SSH_SERVICE:=public-ssh-bore.service}"
: "${MEE_VNC_SERVICE:=public-vnc-bore.service}"
: "${MEE_WATCHDOG_SERVICE:=public-ssh-watchdog.service}"

# Filesystem layout. MEE_ETC_DIR and friends exist so `tests/` can point the
# whole skill at a scratch directory.
: "${MEE_ETC_DIR:=/etc}"
: "${MEE_SYSTEMD_DIR:=$MEE_ETC_DIR/systemd/system}"
: "${MEE_SSHD_CONFIG_DIR:=$MEE_ETC_DIR/ssh/sshd_config.d}"
: "${MEE_SSHD_CONFIG:=$MEE_ETC_DIR/ssh/sshd_config}"
: "${MEE_SHADOW_FILE:=$MEE_ETC_DIR/shadow}"
: "${MEE_BIN_DIR:=/usr/local/bin}"
: "${MEE_LIB_DIR:=/usr/local/lib/manus-expose-endpoints}"
: "${MEE_RUN_DIR:=/run/manus-expose-endpoints}"
: "${MEE_TMP_DIR:=/tmp}"

: "${MEE_BORE_BIN:=$MEE_BIN_DIR/bore}"
: "${MEE_WATCHDOG_BIN:=$MEE_BIN_DIR/public-ssh-watchdog}"
: "${MEE_SUPERVISE_BIN:=$MEE_BIN_DIR/mee-supervise}"

# Files the skill owns.
: "${MEE_SSH_LOG:=$MEE_TMP_DIR/public-ssh-tunnel.log}"
: "${MEE_VNC_LOG:=$MEE_TMP_DIR/public-vnc-tunnel.log}"
: "${MEE_WATCHDOG_LOG:=$MEE_TMP_DIR/public-ssh-watchdog.log}"
: "${MEE_SSH_PID_FILE:=$MEE_TMP_DIR/public-ssh-tunnel.pid}"
: "${MEE_VNC_PID_FILE:=$MEE_TMP_DIR/public-vnc-tunnel.pid}"
: "${MEE_PASSWORD_FILE:=$MEE_TMP_DIR/public-ssh-password.txt}"
: "${MEE_AUTHORIZED_KEYS:=/root/.ssh/authorized_keys}"
: "${MEE_SSHD_DROPIN:=$MEE_SSHD_CONFIG_DIR/00-manus-expose-endpoints.conf}"

# External commands (overridable so tests can substitute stubs).
: "${MEE_SYSTEMCTL:=systemctl}"
: "${MEE_SYSTEMD_RUNTIME_DIR:=/run/systemd/system}"
: "${MEE_SSHD_BIN:=sshd}"
: "${MEE_SS:=ss}"

# Behaviour.
: "${MEE_MAX_WAIT:=30}"          # seconds to wait for a public port
: "${MEE_PROBE_TIMEOUT:=6}"      # seconds per reachability probe
: "${MEE_PROBE_ATTEMPTS:=3}"     # probe attempts before calling it unverified
: "${MEE_LOG_MAX_BYTES:=1048576}" # truncate a tunnel log above 1 MiB
: "${MEE_RESTART_SEC:=5}"        # systemd RestartSec for tunnel units
: "${MEE_WATCHDOG_INTERVAL:=10}" # seconds between watchdog checks
: "${MEE_WATCHDOG_PROBE_EVERY:=6}" # probe at most every N checks (60s at 10s)
: "${MEE_WATCHDOG_RESTART_BURST:=5}" # restarts allowed inside the rate window
: "${MEE_WATCHDOG_RESTART_WINDOW:=1800}" # rate-limit window in seconds

# sshd behaviour for the exposed endpoint.
: "${MEE_SSH_PERMIT_ROOT_LOGIN:=yes}"

# Set only by the test suite; see tests/README.md. It disables the root check so
# the full workflow can run inside a scratch directory.
: "${MEE_TEST_MODE:=0}"

# Set to 1 to skip the relay preflight probe. Useful when outbound TCP probing
# is filtered but bore itself still works.
: "${MEE_SKIP_RELAY_CHECK:=0}"

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------

mee_info()  { printf '[*] %s\n' "$*"; }
mee_note()  { printf '[+] %s\n' "$*"; }
mee_warn()  { printf '[!] %s\n' "$*" >&2; }
mee_error() { printf '[x] %s\n' "$*" >&2; }

mee_die() {
  mee_error "$*"
  exit 1
}

mee_have() { command -v -- "$1" >/dev/null 2>&1; }

mee_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# Append a structured event to the watchdog log. Never fails the caller: a full
# or missing log must not take the supervisor down.
mee_log_event() {
  local event=$1
  shift
  {
    printf '%s event=%s' "$(mee_utc)" "$event"
    printf ' %s' "$@"
    printf '\n'
  } >>"$MEE_WATCHDOG_LOG" 2>/dev/null || true
}

mee_require_root() {
  [ "${MEE_TEST_MODE:-0}" = "1" ] && return 0
  [ "$(id -u)" -eq 0 ] || mee_die "run as root (for example: sudo bash $0)"
}

# ---------------------------------------------------------------------------
# Validation helpers
# ---------------------------------------------------------------------------

mee_valid_port() {
  case $1 in
    '' | *[!0-9]*) return 1 ;;
  esac
  [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

# ---------------------------------------------------------------------------
# systemd
# ---------------------------------------------------------------------------

# /run/systemd/system only exists when systemd is really the init system, and the
# timeout keeps a stuck D-Bus from hanging the whole run. Both matter: a sandbox
# with the systemctl binary but no running manager looks available otherwise.
mee_systemd_available() {
  mee_have "$MEE_SYSTEMCTL" || return 1
  [ -d "$MEE_SYSTEMD_RUNTIME_DIR" ] || return 1
  mee_have timeout || return 0
  timeout 5 "$MEE_SYSTEMCTL" show-environment >/dev/null 2>&1
}

# The supervisor this host will actually use. systemd counts only when the
# manager really answers: some sandboxes ship the systemctl binary with no
# reachable manager, and `daemon-reload` is the cheapest thing that proves it.
mee_supervisor_mode() {
  if mee_systemd_available; then
    if ! mee_have timeout; then
      printf 'systemd'
      return 0
    fi
    if timeout 15 "$MEE_SYSTEMCTL" daemon-reload >/dev/null 2>&1; then
      printf 'systemd'
      return 0
    fi
  fi
  printf 'fallback'
}

mee_svc_is_active() {
  timeout 10 "$MEE_SYSTEMCTL" is-active --quiet "$1" >/dev/null 2>&1
}

mee_svc_main_pid() {
  timeout 10 "$MEE_SYSTEMCTL" show -p MainPID --value "$1" 2>/dev/null || true
}

mee_svc_active_state() {
  timeout 10 "$MEE_SYSTEMCTL" show -p ActiveState --value "$1" 2>/dev/null || true
}

mee_svc_sub_state() {
  timeout 10 "$MEE_SYSTEMCTL" show -p SubState --value "$1" 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# Unit rendering — one definition, used by setup and by the watchdog
# ---------------------------------------------------------------------------

mee_unit_file() { # kind(ssh|vnc)
  case $1 in
    ssh) printf '%s/%s' "$MEE_SYSTEMD_DIR" "$MEE_SSH_SERVICE" ;;
    vnc) printf '%s/%s' "$MEE_SYSTEMD_DIR" "$MEE_VNC_SERVICE" ;;
    *) return 1 ;;
  esac
}

mee_tunnel_log() { # kind
  case $1 in
    ssh) printf '%s' "$MEE_SSH_LOG" ;;
    vnc) printf '%s' "$MEE_VNC_LOG" ;;
    *) return 1 ;;
  esac
}

mee_tunnel_pid_file() { # kind
  case $1 in
    ssh) printf '%s' "$MEE_SSH_PID_FILE" ;;
    vnc) printf '%s' "$MEE_VNC_PID_FILE" ;;
    *) return 1 ;;
  esac
}

mee_tunnel_local_port() { # kind
  case $1 in
    ssh) printf '%s' "$MEE_SSH_LOCAL_PORT" ;;
    vnc) printf '%s' "$MEE_VNC_LOCAL_PORT" ;;
    *) return 1 ;;
  esac
}

mee_tunnel_service() { # kind
  case $1 in
    ssh) printf '%s' "$MEE_SSH_SERVICE" ;;
    vnc) printf '%s' "$MEE_VNC_SERVICE" ;;
    *) return 1 ;;
  esac
}

# mee_tunnel_command KIND [PIN] -> the bore invocation for that tunnel
mee_tunnel_command() {
  local kind=$1 pin=${2:-}
  local local_port
  local_port=$(mee_tunnel_local_port "$kind") || return 1
  if [ -n "$pin" ]; then
    printf '%s local %s --to %s -p %s' "$MEE_BORE_BIN" "$local_port" "$MEE_RELAY" "$pin"
  else
    printf '%s local %s --to %s' "$MEE_BORE_BIN" "$local_port" "$MEE_RELAY"
  fi
}

mee_render_tunnel_unit() { # kind [pin]
  local kind=$1 pin=${2:-}
  local log description command after

  log=$(mee_tunnel_log "$kind") || return 1
  command=$(mee_tunnel_command "$kind" "$pin") || return 1
  case $kind in
    ssh)
      description="Public SSH endpoint (bore tunnel, manus-expose-endpoints)"
      after="network-online.target ssh.service ssh.socket"
      ;;
    vnc)
      description="Public VNC endpoint (bore tunnel, manus-expose-endpoints)"
      after="network-online.target"
      ;;
  esac
  cat <<EOF
# Generated by manus-expose-endpoints. Local edits are overwritten on the next
# setup run; change the skill instead.
[Unit]
Description=$description
Documentation=https://github.com/DTRHnet/manus-expose-endpoints
After=$after
Wants=network-online.target
# Never give up on a flapping relay: without this systemd disables the unit
# after 5 restarts in 10 seconds and the endpoint stays dead until an operator
# notices.
StartLimitIntervalSec=0

[Service]
Type=simple
ExecStart=$command
Restart=always
RestartSec=$MEE_RESTART_SEC
TimeoutStopSec=10
KillMode=control-group
# bore needs no privileges: it dials out and connects to a local port.
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=full
ProtectHome=read-only
StandardOutput=append:$log
StandardError=append:$log

[Install]
WantedBy=multi-user.target
EOF
}

mee_render_watchdog_unit() {
  cat <<EOF
# Generated by manus-expose-endpoints. Local edits are overwritten on the next
# setup run; change the skill instead.
[Unit]
Description=Supervise the public SSH/VNC bore tunnels (manus-expose-endpoints)
Documentation=https://github.com/DTRHnet/manus-expose-endpoints
After=$MEE_SSH_SERVICE $MEE_VNC_SERVICE
StartLimitIntervalSec=0

[Service]
Type=simple
ExecStart=$MEE_WATCHDOG_BIN
Restart=always
RestartSec=$MEE_RESTART_SEC
KillSignal=SIGTERM
TimeoutStopSec=10
KillMode=control-group
PrivateTmp=yes
ProtectSystem=full
ProtectHome=read-only
StandardOutput=append:$MEE_WATCHDOG_LOG
StandardError=append:$MEE_WATCHDOG_LOG

[Install]
WantedBy=multi-user.target
EOF
}

# Writes a unit file atomically and drops the old copy when it differs.
mee_install_unit() { # path < content
  local path=$1 tmp
  tmp="$path.tmp.$$"
  mkdir -p "$(dirname -- "$path")" || return 1
  cat >"$tmp" || return 1
  chmod 644 "$tmp" || true
  if [ -f "$path" ] && cmp -s "$tmp" "$path"; then
    rm -f "$tmp"
    return 2 # unchanged
  fi
  mv -f "$tmp" "$path"
}

# ---------------------------------------------------------------------------
# Log inspection and public-port discovery
# ---------------------------------------------------------------------------

mee_file_size() {
  local size
  size=$(wc -c <"$1" 2>/dev/null | tr -d '[:space:]') || return 1
  printf '%s' "${size:-0}"
}

# Truncate a log that grew past the cap, keeping the newest half. Keeps /tmp
# from filling when a relay flaps for weeks.
mee_rotate_log() { # file [max_bytes]
  local file=$1 max=${2:-$MEE_LOG_MAX_BYTES} size keep
  [ -f "$file" ] || return 0
  size=$(mee_file_size "$file") || return 0
  [ "$size" -gt "$max" ] || return 0
  keep=$((max / 2))
  tail -c "$keep" -- "$file" >"$file.rot.$$" 2>/dev/null || {
    rm -f "$file.rot.$$"
    return 0
  }
  printf '\n--- log truncated by manus-expose-endpoints: kept last %s bytes ---\n' "$keep" >>"$file.rot.$$"
  mv -f "$file.rot.$$" "$file" 2>/dev/null || rm -f "$file.rot.$$"
}

# Last "listening at <relay>:<port>" from a bore log, optionally only the part
# written after BYTE_OFFSET. Parsing from an offset matters: a stale line from a
# previous run must never be reported as the current port.
mee_parse_public_port() { # logfile [byte_offset]
  local file=$1 offset=${2:-0} port size
  [ -r "$file" ] || return 1
  # A rotated or truncated log makes a stale offset meaningless; read it whole.
  size=$(mee_file_size "$file") || size=0
  [ "$offset" -le "$size" ] || offset=0
  port=$(
    tail -c +"$((offset + 1))" -- "$file" 2>/dev/null |
      sed -n 's/.*listening at [^ ]*:\([0-9][0-9]*\)[^0-9]*$/\1/p' |
      tail -n 1
  ) || return 1
  port=${port%$'\r'}
  mee_valid_port "$port" || return 1
  printf '%s' "$port"
}

# True when the tunnel log mentions a specific failure we know how to recover
# from, e.g. a pinned port that somebody else grabbed.
mee_log_matches() { # logfile offset regex
  local file=$1 offset=${2:-0} pattern=$3
  [ -r "$file" ] || return 1
  tail -c +"$((offset + 1))" -- "$file" 2>/dev/null | grep -Eq -- "$pattern"
}

# ---------------------------------------------------------------------------
# Network checks
# ---------------------------------------------------------------------------

mee_tcp_connect() { # host port [timeout]
  local host=$1 port=$2 timeout_s=${3:-3}
  timeout "$timeout_s" bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$host" "$port" 2>/dev/null
}

# Reads one protocol banner line over TCP. Works for SSH ("SSH-2.0-…") and RFB
# ("RFB 003.008") because both send a single CRLF/LF terminated line first.
mee_read_banner_line() { # host port [timeout]
  local host=$1 port=$2 timeout_s=${3:-$MEE_PROBE_TIMEOUT}
  # read returns non-zero at EOF even when it did capture a partial line, which
  # is exactly what a server that closes without a trailing newline produces.
  timeout "$timeout_s" bash -c '
    exec 3<>"/dev/tcp/$1/$2" || exit 1
    IFS= read -r -t "$3" line <&3
    printf "%s" "$line"
  ' _ "$host" "$port" "$timeout_s" 2>/dev/null | tr -d '\r'
}

# mee_probe_endpoint HOST PORT EXPECTED_PREFIX
# 0 = reachable and speaking the expected protocol
# 1 = unreachable / no banner at all
# 2 = reachable but the banner is not what we expect
mee_probe_endpoint() {
  local host=$1 port=$2 expected=$3 banner
  banner=$(mee_read_banner_line "$host" "$port" "$MEE_PROBE_TIMEOUT") || banner=""
  [ -n "$banner" ] || return 1
  case $banner in
    "$expected"*) return 0 ;;
    *) return 2 ;;
  esac
}

# Same as mee_probe_endpoint but retries; prints the banner it saw (empty when
# nothing answered) and returns the last classification.
mee_probe_endpoint_retry() {
  local host=$1 port=$2 expected=$3 attempt=0 banner="" last_rc=1
  while [ "$attempt" -lt "$MEE_PROBE_ATTEMPTS" ]; do
    attempt=$((attempt + 1))
    banner=$(mee_read_banner_line "$host" "$port" "$MEE_PROBE_TIMEOUT") || banner=""
    if [ -n "$banner" ]; then
      case $banner in
        "$expected"*)
          printf '%s' "$banner"
          return 0
          ;;
        *) last_rc=2 ;;
      esac
    fi
    [ "$attempt" -lt "$MEE_PROBE_ATTEMPTS" ] && sleep 2
  done
  printf '%s' "$banner"
  return "$last_rc"
}

# Is anything listening on a local TCP port?
mee_port_listening() { # port
  local port=$1
  mee_valid_port "$port" || return 1
  if mee_have "$MEE_SS"; then
    "$MEE_SS" -Hltn "sport = :$port" 2>/dev/null | grep -q ":$port"
    return $?
  fi
  mee_tcp_connect 127.0.0.1 "$port" 2
}

# PID of the process listening on a local TCP port, when ss can tell us.
mee_listener_pid() { # port
  local port=$1 pid
  mee_have "$MEE_SS" || return 1
  pid=$("$MEE_SS" -Hltnp "sport = :$port" 2>/dev/null |
    sed -n 's/.*pid=\([0-9][0-9]*\).*/\1/p' | head -n 1)
  case $pid in
    '' | *[!0-9]*) return 1 ;;
  esac
  printf '%s' "$pid"
}

# Command line of the process holding a local port. Used to describe VNC
# authentication honestly instead of guessing.
mee_listener_command() { # port
  local port=$1 pid cmd
  pid=$(mee_listener_pid "$port") || return 1
  [ -r "/proc/$pid/cmdline" ] || return 1
  cmd=$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null) || return 1
  printf '%s' "${cmd% }"
}

# ---------------------------------------------------------------------------
# State file /run/manus-expose-endpoints/state
# ---------------------------------------------------------------------------

mee_state_file() { printf '%s/state' "$MEE_RUN_DIR"; }

mee_state_ready() {
  mkdir -p "$MEE_RUN_DIR" 2>/dev/null || return 1
  chmod 700 "$MEE_RUN_DIR" 2>/dev/null || true
}

mee_state_set() { # key value
  local key=$1 value=$2 file tmp
  file=$(mee_state_file)
  mee_state_ready || return 1
  tmp="$file.tmp.$$"
  if [ -f "$file" ]; then
    awk -F= -v k="$key" -v v="$value" '
      BEGIN { done = 0 }
      $1 == k { if (!done) { print k "=" v; done = 1 } ; next }
      { print }
      END { if (!done) print k "=" v }
    ' "$file" >"$tmp" 2>/dev/null || return 1
  else
    printf '%s=%s\n' "$key" "$value" >"$tmp" || return 1
  fi
  mv -f "$tmp" "$file" || return 1
  chmod 600 "$file" 2>/dev/null || true
}

mee_state_get() { # key -> value, rc 1 when absent
  local key=$1 file
  file=$(mee_state_file)
  [ -r "$file" ] || return 1
  awk -F= -v k="$key" '
    $1 == k { sub(/^[^=]*=/, ""); print; found = 1; exit }
    END { if (!found) exit 1 }
  ' "$file"
}

# ---------------------------------------------------------------------------
# Process helpers (never kill arbitrary PIDs)
# ---------------------------------------------------------------------------

# Sends a signal to a recorded PID only when its command line matches the
# expected pattern. This is the only place the skill signals a PID, and it is
# used exclusively for the pid files the skill itself created.
mee_signal_if_matches() { # pidfile expected_substring signal
  local pidfile=$1 expected=$2 signal=$3 pid cmd
  [ -r "$pidfile" ] || return 1
  pid=$(tr -d '[:space:]' <"$pidfile" 2>/dev/null || true)
  case $pid in
    '' | *[!0-9]*) return 1 ;;
  esac
  [ -r "/proc/$pid/cmdline" ] || return 1
  cmd=$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null || true)
  case $cmd in
    *"$expected"*) ;;
    *) return 1 ;;
  esac
  kill "-$signal" "$pid" 2>/dev/null
}

# ---------------------------------------------------------------------------
# Tunnel lifecycle (shared by setup and watchdog)
# ---------------------------------------------------------------------------

mee_start_fallback_tunnel() { # kind [pin]
  local kind=$1 pin=${2:-} pidfile log
  pidfile=$(mee_tunnel_pid_file "$kind") || return 1
  log=$(mee_tunnel_log "$kind") || return 1
  [ -x "$MEE_SUPERVISE_BIN" ] || return 1
  # 9>&- is essential: the setup lock lives on fd 9, and a detached supervisor
  # that inherits it would hold the lock forever, blocking every later run.
  # shellcheck disable=SC2046,SC2086
  setsid nohup "$MEE_SUPERVISE_BIN" "$pidfile" "$log" -- \
    $(mee_tunnel_command "$kind" "$pin") >/dev/null 2>&1 9>&- &
  sleep 0.5
  return 0
}

# Waits until a pid is gone, up to `timeout` seconds. Returns 1 on timeout so
# callers can report that something refused to stop.
mee_wait_pid_gone() { # pid timeout
  local pid=$1 limit=${2:-10} waited=0
  case $pid in
    '' | *[!0-9]*) return 0 ;;
  esac
  while [ -r "/proc/$pid" ] && [ "$waited" -lt "$limit" ]; do
    sleep 1
    waited=$((waited + 1))
  done
  [ ! -r "/proc/$pid" ]
}

mee_pidfile_pid() { # pidfile -> prints pid
  local pidfile=$1 pid
  [ -r "$pidfile" ] || return 1
  pid=$(tr -d '[:space:]' <"$pidfile" 2>/dev/null || true)
  case $pid in
    '' | *[!0-9]*) return 1 ;;
  esac
  printf '%s' "$pid"
}

mee_stop_fallback_tunnel() { # kind [quiet]
  local kind=$1 quiet=${2:-} pidfile pid
  pidfile=$(mee_tunnel_pid_file "$kind") || return 1
  pid=$(mee_pidfile_pid "$pidfile" || true)
  if mee_signal_if_matches "$pidfile" "$MEE_SUPERVISE_BIN" TERM; then
    [ -n "$quiet" ] || mee_info "sent SIGTERM to the $kind tunnel supervisor (pid $pid)"
  fi
  if [ -n "$pid" ] && ! mee_wait_pid_gone "$pid" 10; then
    mee_warn "the $kind tunnel supervisor (pid $pid) did not exit within 10s"
    return 1
  fi
  rm -f "$pidfile" 2>/dev/null || true
  return 0
}

mee_tunnel_supervised() { # kind -> 0 when the tunnel has a live supervisor
  local kind=$1 pidfile pid cmd
  if mee_systemd_available; then
    mee_svc_is_active "$(mee_tunnel_service "$kind")"
    return $?
  fi
  pidfile=$(mee_tunnel_pid_file "$kind") || return 1
  [ -r "$pidfile" ] || return 1
  pid=$(tr -d '[:space:]' <"$pidfile" 2>/dev/null || true)
  case $pid in
    '' | *[!0-9]*) return 1 ;;
  esac
  [ -r "/proc/$pid/cmdline" ] || return 1
  cmd=$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null || true)
  case $cmd in
    *"$MEE_SUPERVISE_BIN"*) return 0 ;;
  esac
  return 1
}

# Restarts one tunnel, keeping the unit definition and the running command in
# sync. systemd owns the process in systemd mode; the fallback supervisor owns
# it otherwise.
mee_restart_tunnel() { # kind [pin]
  local kind=$1 pin=${2:-} unit rc
  if mee_systemd_available; then
    unit=$(mee_tunnel_service "$kind") || return 1
    rc=0
    mee_render_tunnel_unit "$kind" "$pin" | mee_install_unit "$(mee_unit_file "$kind")" || rc=$?
    [ "$rc" -le 2 ] || return 1
    "$MEE_SYSTEMCTL" daemon-reload >/dev/null 2>&1 || true
    "$MEE_SYSTEMCTL" restart "$unit" >/dev/null 2>&1 || return 1
    return 0
  fi
  # Stop the old supervisor first and wait for it to be gone: starting the
  # replacement while the old one is still shutting down races on the pid file
  # and on the relay's port mapping.
  mee_stop_fallback_tunnel "$kind" quiet || true
  mee_start_fallback_tunnel "$kind" "$pin"
}
