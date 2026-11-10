#!/usr/bin/env bash
#
# mee-supervise.sh — minimal restart-on-exit supervisor for the tunnel process.
#
# systemd is the preferred supervisor. This script exists only for sandboxes
# where systemd is not PID 1 (some containers, chroots, and CI environments);
# without it the skill would refuse to run at all on those hosts.
#
# Usage: mee-supervise.sh PIDFILE LOGFILE -- COMMAND [ARGS...]
#
# It writes its own PID to PIDFILE so the skill can find it again, restarts the
# child with capped exponential backoff, and exits on SIGTERM/SIGINT after
# stopping the child. It never sends signals anywhere else.

set -uo pipefail
umask 077

pidfile=${1:-}
logfile=${2:-}
shift 2 2>/dev/null || true
[ "${1:-}" = "--" ] && shift
if [ -z "$pidfile" ] || [ -z "$logfile" ] || [ $# -eq 0 ]; then
  printf 'usage: %s PIDFILE LOGFILE -- COMMAND [ARGS...]\n' "${0##*/}" >&2
  exit 2
fi

child=""
stop_requested=0

log() {
  printf '%s supervise %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >>"$logfile" 2>/dev/null || true
}

stop_child() {
  [ -n "$child" ] || return 0
  # Only ever signal the direct child we started ourselves.
  kill -TERM "$child" 2>/dev/null || true
  local waited=0
  while kill -0 "$child" 2>/dev/null && [ "$waited" -lt 10 ]; do
    sleep 1
    waited=$((waited + 1))
  done
  kill -0 "$child" 2>/dev/null && kill -KILL "$child" 2>/dev/null
  wait "$child" 2>/dev/null
  child=""
}

# Only remove the pid file when it still points at us: a restart can start the
# replacement supervisor before this one has finished shutting down, and
# deleting the new pid file would make the endpoint unstoppable.
remove_own_pidfile() {
  local recorded=""
  [ -r "$pidfile" ] && recorded=$(tr -d '[:space:]' <"$pidfile" 2>/dev/null || true)
  if [ -z "$recorded" ] || [ "$recorded" = "$$" ]; then
    rm -f "$pidfile" 2>/dev/null || true
  else
    log "kept_pidfile recorded=$recorded pid=$$"
  fi
}

on_stop() {
  stop_requested=1
  log "shutdown_requested"
  stop_child
  remove_own_pidfile
  log "stopped"
  exit 0
}

trap on_stop TERM INT

printf '%s\n' "$$" >"$pidfile" 2>/dev/null || {
  printf 'cannot write %s\n' "$pidfile" >&2
  exit 1
}
log "started pid=$$ command=$*"

backoff=2
while [ "$stop_requested" -eq 0 ]; do
  "$@" >>"$logfile" 2>&1 &
  child=$!
  log "child_started pid=$child"
  wait "$child"
  status=$?
  child=""
  [ "$stop_requested" -eq 1 ] && break
  log "child_exited status=$status backoff=${backoff}s"
  sleep "$backoff"
  # Capped exponential backoff: 2, 4, 8, 16, 30, 30, ... seconds.
  backoff=$((backoff * 2))
  [ "$backoff" -gt 30 ] && backoff=30
done

remove_own_pidfile
exit 0
