#!/usr/bin/env bash
set -euo pipefail

SSH_SERVICE="${SSH_SERVICE:-public-ssh-bore.service}"
VNC_SERVICE="${VNC_SERVICE:-public-vnc-bore.service}"
INTERVAL="${WATCHDOG_INTERVAL:-10}"
STOP_TIMEOUT="${WATCHDOG_STOP_TIMEOUT:-10}"
LOG_FILE="${WATCHDOG_LOG_FILE:-/tmp/public-ssh-watchdog.log}"

shutdown_requested=0

log() {
  printf '%s event=%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "${*:2-}" >> "$LOG_FILE"
}

on_shutdown() {
  shutdown_requested=1
  log watchdog_shutdown_requested "signal=$1"
}

trap 'on_shutdown TERM' TERM
trap 'on_shutdown INT' INT
trap 'on_shutdown USR1' USR1

service_pid() {
  systemctl show -p MainPID --value "$1" 2>/dev/null || true
}

safe_service_restart() {
  local service="$1"
  local pid cmdline

  if ! systemctl is-active --quiet "$service"; then
    log service_inactive "service=$service action=systemctl_restart"
    systemctl restart "$service" || log service_restart_failed "service=$service"
    return
  fi

  pid="$(service_pid "$service")"
  if [[ ! "$pid" =~ ^[1-9][0-9]*$ ]]; then
    log invalid_main_pid "service=$service pid=$pid"
    return
  fi

  if [[ ! -r "/proc/$pid/cmdline" ]]; then
    log main_pid_missing "service=$service pid=$pid"
    return
  fi

  cmdline="$(tr '\0' ' ' < "/proc/$pid/cmdline")"
  if [[ "$cmdline" != *"bore local"* ]]; then
    log unexpected_main_process "service=$service pid=$pid cmdline=$cmdline"
    return
  fi

  # systemd owns the process lifecycle. Ask systemd to restart the named unit;
  # never kill a PID directly and never target sshd or an SSH session process.
  log service_healthy "service=$service pid=$pid"
}

log watchdog_started "ssh_service=$SSH_SERVICE vnc_service=$VNC_SERVICE interval=$INTERVAL stop_timeout=$STOP_TIMEOUT"

while (( shutdown_requested == 0 )); do
  safe_service_restart "$SSH_SERVICE"
  safe_service_restart "$VNC_SERVICE"

  for ((i = 0; i < INTERVAL && shutdown_requested == 0; i++)); do
    sleep 1
  done
done

log watchdog_stopped
exit 0
