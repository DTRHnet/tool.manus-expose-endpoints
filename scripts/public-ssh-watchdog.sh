#!/usr/bin/env bash
#
# public-ssh-watchdog.sh — health supervisor for the skill's bore tunnels.
#
# systemd already restarts a tunnel whose process dies. This watchdog covers the
# failure modes systemd cannot see:
#
#   * the bore process is alive but the relay path is dead (stale tunnel)
#   * the relay rejected our pinned public port, so bore crash-loops
#   * the relay handed out a new public port, making the printed one stale
#   * the tunnel supervisor itself disappeared (fallback mode only)
#   * the tunnel log grew until /tmp filled up
#
# It never signals a PID it did not start: systemd-mode recovery is always
# `systemctl restart <named unit>`, and fallback-mode recovery only ever signals
# the supervise PID recorded in the skill's own pid file after checking that the
# command line matches. Restarts are rate limited so a broken relay cannot turn
# into an endless restart storm.

set -uo pipefail
umask 077

MEE_SELF_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
MEE_COMMON=""
# Sibling lib first so a repository checkout always uses its own code; the
# installed location is the fallback for a copy installed into /usr/local/bin.
for _candidate in \
  "$MEE_SELF_DIR/lib" \
  "${MEE_LIB_DIR:-/usr/local/lib/manus-expose-endpoints}" \
  "$MEE_SELF_DIR"; do
  if [ -r "$_candidate/common.sh" ]; then
    MEE_COMMON="$_candidate/common.sh"
    break
  fi
done
if [ -z "$MEE_COMMON" ]; then
  printf '[x] cannot find common.sh next to %s\n' "$0" >&2
  exit 1
fi
# shellcheck source=scripts/lib/common.sh
. "$MEE_COMMON"

INTERVAL=${MEE_WATCHDOG_INTERVAL:-10}
PROBE_EVERY=${MEE_WATCHDOG_PROBE_EVERY:-6}
RESTART_BURST=${MEE_WATCHDOG_RESTART_BURST:-5}
RESTART_WINDOW=${MEE_WATCHDOG_RESTART_WINDOW:-1800}
PROBE_FAIL_LIMIT=${MEE_WATCHDOG_PROBE_FAIL_LIMIT:-3}
HEARTBEAT_EVERY=${MEE_WATCHDOG_HEARTBEAT_EVERY:-30}
ONCE=${MEE_WATCHDOG_ONCE:-0}

RESTART_TIMES=$(mee_state_get RESTART_TIMES 2>/dev/null || true)

KINDS=()
case $(mee_state_get NO_VNC 2>/dev/null || printf '0') in
  1) KINDS=(ssh) ;;
  *) KINDS=(ssh vnc) ;;
esac

STOP_REQUESTED=0
WAKE=0
TICK=0

on_stop() {
  STOP_REQUESTED=1
  WAKE=1
}

trap on_stop TERM INT
trap 'WAKE=1' USR1

# --- rate limiting ---------------------------------------------------------
#
# The restart history is kept in the state file, not only in memory: a watchdog
# that is itself restarted (systemd, OOM killer) must not forget that it has
# been thrashing the tunnels.

prune_restart_times() {
  local now kept="" ts
  now=$(date +%s)
  for ts in $RESTART_TIMES; do
    [ "$ts" -gt "$((now - RESTART_WINDOW))" ] && kept="$kept $ts"
  done
  RESTART_TIMES=$kept
}

persist_restart_times() {
  mee_state_set RESTART_TIMES "$RESTART_TIMES" || true
}

count_restart() {
  prune_restart_times
  RESTART_TIMES="$RESTART_TIMES $(date +%s)"
  persist_restart_times
}

restart_allowed() {
  local count=0 ts
  prune_restart_times
  for ts in $RESTART_TIMES; do
    count=$((count + 1))
  done
  [ "$count" -lt "$RESTART_BURST" ]
}

# --- state accessors -------------------------------------------------------

pin_key() { case $1 in ssh) printf 'PIN_SSH' ;; vnc) printf 'PIN_VNC' ;; esac; }
port_key() { case $1 in ssh) printf 'SSH_PORT' ;; vnc) printf 'VNC_PORT' ;; esac; }
offset_key() { case $1 in ssh) printf 'LOG_OFFSET_SSH' ;; vnc) printf 'LOG_OFFSET_VNC' ;; esac; }
fail_key() { case $1 in ssh) printf 'PROBE_FAILS_SSH' ;; vnc) printf 'PROBE_FAILS_VNC' ;; esac; }
expect_key() { case $1 in ssh) printf 'SSH-2.0-' ;; vnc) printf 'RFB ' ;; esac; }

state_int() { # key default
  local value
  value=$(mee_state_get "$1" 2>/dev/null || true)
  case $value in
    '' | *[!0-9]*) printf '%s' "$2" ;;
    *) printf '%s' "$value" ;;
  esac
}

# --- recovery --------------------------------------------------------------

recover() { # kind reason [pin]
  local kind=$1 reason=$2 pin=${3:-}
  if ! restart_allowed; then
    mee_log_event restart_throttled "tunnel=$kind reason=$reason" \
      "limit=$RESTART_BURST/${RESTART_WINDOW}s"
    return 0
  fi
  count_restart
  mee_log_event restart "tunnel=$kind reason=$reason pin=${pin:-none}"
  if mee_restart_tunnel "$kind" "$pin"; then
    mee_log_event restart_ok "tunnel=$kind"
  else
    mee_log_event restart_failed "tunnel=$kind"
  fi
}

heal_rejected_pin() { # kind
  local kind=$1 key pin
  key=$(pin_key "$kind")
  pin=$(mee_state_get "$key" 2>/dev/null || true)
  if [ -z "$pin" ]; then
    mee_log_event pin_rejected_unpinned "tunnel=$kind" \
      "detail=crashed while requesting a public port"
    recover "$kind" "bore exited"
    return 0
  fi
  mee_log_event pin_rejected "tunnel=$kind port=$pin action=retry_without_pin"
  mee_state_set "$key" "" || true
  recover "$kind" "pinned port rejected" ""
}

# --- one tunnel check ------------------------------------------------------

check_kind() { # kind
  local kind=$1 log offset size port current_key current_pin
  local activity=0 saw_port=0 saw_reject=0 fails

  log=$(mee_tunnel_log "$kind") || return 0

  if ! mee_tunnel_supervised "$kind"; then
    mee_log_event supervisor_missing "tunnel=$kind"
    recover "$kind" "supervisor not running"
    return 0
  fi

  offset=$(state_int "$(offset_key "$kind")" 0)
  size=$(mee_file_size "$log" 2>/dev/null || printf '0')
  if [ "$size" -lt "$offset" ]; then
    # The log was rotated or truncated by the setup script.
    offset=0
  fi

  if [ "$size" -gt "$offset" ]; then
    port=$(mee_parse_public_port "$log" "$offset" 2>/dev/null || true)
    [ -n "$port" ] && saw_port=1
    mee_log_matches "$log" "$offset" 'port already in use' && saw_reject=1
    mee_log_matches "$log" "$offset" 'new connection' && activity=1
  fi

  if [ "$saw_reject" -eq 1 ]; then
    # Advance past the rejection first, otherwise the next tick reads the same
    # bytes, heals again, and restarts in a loop until the budget runs out.
    mee_state_set "$(offset_key "$kind")" "$size" || true
    heal_rejected_pin "$kind"
    return 0
  fi

  if [ "$saw_port" -eq 1 ]; then
    current_key=$(port_key "$kind")
    local previous
    previous=$(mee_state_get "$current_key" 2>/dev/null || true)
    mee_state_set "$current_key" "$port" || true
    if [ "$port" != "$previous" ]; then
      mee_log_event port_assigned "tunnel=$kind port=$port" "previous=${previous:-none}"
    fi
  fi

  # Skip the probe when a client connected since the last check: that already
  # proves the whole path works.
  if [ "$activity" -eq 1 ]; then
    mee_state_set "$(fail_key "$kind")" 0 || true
  else
    local ticks
    ticks=$(state_int "TICKS_${kind}" 0)
    ticks=$((ticks + 1))
    mee_state_set "TICKS_${kind}" "$ticks" || true
    if [ "$ticks" -ge "$PROBE_EVERY" ]; then
      mee_state_set "TICKS_${kind}" 0 || true
      port=$(mee_state_get "$(port_key "$kind")" 2>/dev/null || true)
      if [ -n "$port" ]; then
        local relay
        relay=$(mee_state_get RELAY 2>/dev/null || printf '%s' "$MEE_RELAY")
        if mee_probe_endpoint "$relay" "$port" "$(expect_key "$kind")"; then
          fails=$(state_int "$(fail_key "$kind")" 0)
          [ "$fails" -gt 0 ] && mee_log_event probe_recovered "tunnel=$kind port=$port"
          mee_state_set "$(fail_key "$kind")" 0 || true
          mee_state_set "PROBE_STATE_${kind}" ok || true
        else
          fails=$(state_int "$(fail_key "$kind")" 0)
          fails=$((fails + 1))
          mee_state_set "$(fail_key "$kind")" "$fails" || true
          mee_log_event probe_failed "tunnel=$kind port=$port" \
            "relay=$relay attempt=$fails/$PROBE_FAIL_LIMIT"
          if [ "$fails" -ge "$PROBE_FAIL_LIMIT" ]; then
            mee_state_set "$(fail_key "$kind")" 0 || true
            current_pin=$(mee_state_get "$(pin_key "$kind")" 2>/dev/null || true)
            recover "$kind" "public endpoint unreachable" "$current_pin"
          fi
        fi
      fi
    fi
  fi

  mee_state_set "$(offset_key "$kind")" "$size" || true
}

# --- main loop -------------------------------------------------------------

mee_log_event watchdog_started "tunnels=${KINDS[*]}" "interval=$INTERVAL" \
  "probe_every=$PROBE_EVERY" "restart_budget=$RESTART_BURST/${RESTART_WINDOW}s" \
  "supervisor=$(mee_systemd_available && printf systemd || printf fallback)"

while [ "$STOP_REQUESTED" -eq 0 ]; do
  TICK=$((TICK + 1))
  for kind in "${KINDS[@]}"; do
    check_kind "$kind"
  done
  mee_rotate_log "$MEE_SSH_LOG" || true
  mee_rotate_log "$MEE_VNC_LOG" || true
  mee_rotate_log "$MEE_WATCHDOG_LOG" || true
  if [ "$((TICK % HEARTBEAT_EVERY))" -eq 0 ]; then
    mee_log_event heartbeat "tick=$TICK" "tunnels=${KINDS[*]}"
  fi

  [ "$ONCE" = "1" ] && break
  [ "$STOP_REQUESTED" -eq 1 ] && break

  WAKE=0
  local_i=0
  while [ "$local_i" -lt "$INTERVAL" ] && [ "$STOP_REQUESTED" -eq 0 ] && [ "$WAKE" -eq 0 ]; do
    sleep 1
    local_i=$((local_i + 1))
  done
done

mee_log_event watchdog_stopped "tick=$TICK"
exit 0
