#!/usr/bin/env bash
#
# setup-public-ssh.sh — publish this disposable Linux sandbox's SSH (port 22)
# and VNC (port 5900) services through a bore relay (bore.pub by default).
#
# Commands
#   up      (default) create or refresh both public endpoints
#   status  show what is running now, including public ports and reachability
#   down    stop the skill's endpoints (--purge also restores the SSH config)
#   doctor  run diagnostics and explain what is likely wrong
#   help    show usage
#
# Everything this script changes is listed in README.md under "What the script
# changes". It is deliberately reversible: `down --purge` undoes all of it.

set -Eeuo pipefail
umask 077

# ---------------------------------------------------------------------------
# Locate lib/common.sh: installed layout first, then the repository layout.
# ---------------------------------------------------------------------------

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

PROGRAM=${0##*/}
COMMAND="up"
JSON=0
DRY_RUN=0
NO_INSTALL=0
NO_VNC=0
ROTATE_PASSWORD=0
NO_PIN=0
PURGE=0
SSH_KEY=""
KEY_ONLY=0
BORE_VERSION_OVERRIDE=""
PREFERRED_SSH_PORT=""
PREFERRED_VNC_PORT=""
MAX_WAIT=$MEE_MAX_WAIT

SSH_PORT=""
VNC_PORT=""
PIN_SSH=""
PIN_VNC=""
PASSWORD=""
VERIFY_FAILURES=0
VERIFY_SUMMARY=""
SSH_VERIFIED="unknown"
PIN_APPLIED_SSH=0
PIN_APPLIED_VNC=0
OFFSET_SSH=0
OFFSET_VNC=0
CLOSE_RELAY=""
CLOSE_SSH_PORT=""
CLOSE_VNC_PORT=""
VNC_VERIFIED="unknown"
SSHD_DROPIN_CREATED=0
TUNNELS_STARTED=0
SUPERVISOR="systemd"
BORE_FALLBACK_VERSION="v0.6.0"

# ---------------------------------------------------------------------------
# Usage
# ---------------------------------------------------------------------------

usage() {
  cat <<'EOF'
Usage: setup-public-ssh.sh [command] [options]

Commands
  up        Create or refresh the public SSH and VNC endpoints (default).
  status    Report unit state, local listeners, public ports and reachability.
            Add --json for machine-readable output.
  down      Stop the endpoints. --purge also removes the SSH drop-in, the
            generated root password and the logs, restoring the previous state.
  doctor    Print a diagnostic report explaining what is (or is not) working.
  help      This text.

Options for "up"
  --ssh-port PORT          Local SSH port to publish            (default 22)
  --vnc-port PORT          Local VNC port to publish            (default 5900)
  --no-vnc                 Publish SSH only
  --relay HOST             Relay host                          (default bore.pub)
  --preferred-ssh-port N   Ask the relay for this public port
  --preferred-vnc-port N   Ask the relay for this public port
  --no-pin                 Ignore ports remembered from the previous run
  --timeout SECONDS        Wait this long for relay port assignments (default 30)
  --rotate-password        Generate a new root password even if one is stored
  --ssh-key PATH           Authorize this key (a public key, or a private key
                           whose .pub counterpart is installed) for root
  --key-only               Disable password login (requires --ssh-key)
  --no-install             Do not install missing packages
  --bore-version TAG       Install this exact bore release (e.g. v0.6.0)
  --dry-run                Print the planned units and settings, change nothing

Environment
  MEE_RELAY, MEE_SSH_LOCAL_PORT, MEE_VNC_LOCAL_PORT, MEE_MAX_WAIT,
  MEE_LOG_MAX_BYTES and the MEE_* path variables documented in
  scripts/lib/common.sh. Command-line flags win over environment values.

Exit codes
  0  endpoints created and verified reachable
  3  endpoints created but reachability could not be verified
  1  error (nothing new was exposed, or the previous state was restored)
  2  usage error
EOF
}

usage_error() {
  mee_error "$*"
  printf '\n' >&2
  usage >&2
  exit 2
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

parse_args() {
  case ${1:-} in
    up | status | down | doctor | help | -h | --help | "")
      COMMAND=${1:-up}
      [ $# -eq 0 ] || shift
      ;;
    *)
      usage_error "unknown command: $1"
      ;;
  esac

  case $COMMAND in
    -h | --help | help)
      usage
      exit 0
      ;;
  esac

  while [ $# -gt 0 ]; do
    case $1 in
      -h | --help)
        usage
        exit 0
        ;;
      --json) JSON=1 ;;
      --dry-run) DRY_RUN=1 ;;
      --no-vnc) NO_VNC=1 ;;
      --no-install) NO_INSTALL=1 ;;
      --no-pin) NO_PIN=1 ;;
      --rotate-password) ROTATE_PASSWORD=1 ;;
      --key-only) KEY_ONLY=1 ;;
      --purge) PURGE=1 ;;
      --ssh-port)
        [ $# -ge 2 ] || usage_error "--ssh-port needs a value"
        MEE_SSH_LOCAL_PORT=$2
        shift
        ;;
      --vnc-port)
        [ $# -ge 2 ] || usage_error "--vnc-port needs a value"
        MEE_VNC_LOCAL_PORT=$2
        shift
        ;;
      --relay)
        [ $# -ge 2 ] || usage_error "--relay needs a value"
        MEE_RELAY=$2
        shift
        ;;
      --preferred-ssh-port)
        [ $# -ge 2 ] || usage_error "--preferred-ssh-port needs a value"
        PREFERRED_SSH_PORT=$2
        shift
        ;;
      --preferred-vnc-port)
        [ $# -ge 2 ] || usage_error "--preferred-vnc-port needs a value"
        PREFERRED_VNC_PORT=$2
        shift
        ;;
      --timeout)
        [ $# -ge 2 ] || usage_error "--timeout needs a value"
        MAX_WAIT=$2
        shift
        ;;
      --ssh-key)
        [ $# -ge 2 ] || usage_error "--ssh-key needs a path"
        SSH_KEY=$2
        shift
        ;;
      --bore-version)
        [ $# -ge 2 ] || usage_error "--bore-version needs a value"
        BORE_VERSION_OVERRIDE=$2
        shift
        ;;
      *)
        usage_error "unknown option: $1"
        ;;
    esac
    shift
  done

  mee_valid_port "$MEE_SSH_LOCAL_PORT" ||
    usage_error "invalid --ssh-port: $MEE_SSH_LOCAL_PORT"
  mee_valid_port "$MEE_VNC_LOCAL_PORT" ||
    usage_error "invalid --vnc-port: $MEE_VNC_LOCAL_PORT"
  case $MAX_WAIT in
    '' | *[!0-9]*) usage_error "invalid --timeout: $MAX_WAIT" ;;
  esac
  [ "$MAX_WAIT" -ge 5 ] || usage_error "--timeout must be at least 5 seconds"
  if [ -n "$PREFERRED_SSH_PORT" ] && ! mee_valid_port "$PREFERRED_SSH_PORT"; then
    usage_error "invalid --preferred-ssh-port: $PREFERRED_SSH_PORT"
  fi
  if [ -n "$PREFERRED_VNC_PORT" ] && ! mee_valid_port "$PREFERRED_VNC_PORT"; then
    usage_error "invalid --preferred-vnc-port: $PREFERRED_VNC_PORT"
  fi
  if [ "$KEY_ONLY" -eq 1 ] && [ -z "$SSH_KEY" ]; then
    usage_error "--key-only requires --ssh-key (otherwise nobody can log in)"
  fi
  if [ "$JSON" -eq 1 ] && [ "$COMMAND" != "status" ]; then
    usage_error "--json is only supported for status"
  fi
  if [ "$PURGE" -eq 1 ] && [ "$COMMAND" != "down" ]; then
    usage_error "--purge is only supported for down"
  fi
}

# ---------------------------------------------------------------------------
# Locking and failure handling
# ---------------------------------------------------------------------------

take_lock() {
  local lockfile=$MEE_RUN_DIR/setup.lock
  mee_state_ready || mee_die "cannot create $MEE_RUN_DIR"
  exec 9>"$lockfile" || mee_die "cannot open $lockfile"
  flock -n 9 || mee_die "another setup run is already in progress (lock: $lockfile)"
}

# Undo the SSH configuration change when we fail before anything is published.
# Once a tunnel is up we deliberately do NOT roll back: destroying a possibly
# working endpoint is worse than leaving it and saying so loudly.
rollback_unpublished() {
  if [ "$TUNNELS_STARTED" -eq 0 ] && [ "$SSHD_DROPIN_CREATED" -eq 1 ]; then
    mee_warn "nothing was published; restoring the previous SSH configuration"
    rm -f "$MEE_SSHD_DROPIN" 2>/dev/null || true
    reload_sshd quiet || true
  elif [ "$TUNNELS_STARTED" -eq 1 ]; then
    mee_warn "a tunnel was already started and is left running."
    mee_warn "inspect with: $PROGRAM status   close with: $PROGRAM down"
    [ -s "$MEE_PASSWORD_FILE" ] &&
      mee_warn "the generated root password is still in $MEE_PASSWORD_FILE"
  fi
}

# Explicit failures go through here so the rollback always runs, including for
# the checks that return instead of aborting.
fail_setup() {
  trap - ERR
  mee_error "${1:-setup failed}"
  rollback_unpublished
  exit 1
}

on_failure() {
  local status=$?
  trap - ERR
  [ "$status" -eq 0 ] && return 0
  mee_error "setup failed (exit $status)"
  rollback_unpublished
  exit "$status"
}

# ---------------------------------------------------------------------------
# Step: preflight
# ---------------------------------------------------------------------------

detect_supervisor() {
  SUPERVISOR=$(mee_supervisor_mode)
  if [ "$SUPERVISOR" = "fallback" ]; then
    mee_warn "systemd is not usable here; falling back to a self-restarting supervisor."
    mee_warn "tunnels will survive a bore crash, but not a sandbox reboot."
  fi
}

install_packages() {
  mee_have apt-get || mee_die "apt-get not found; install these packages manually: $*"
  DEBIAN_FRONTEND=noninteractive timeout 300 apt-get update -qq ||
    mee_die "apt-get update failed"
  DEBIAN_FRONTEND=noninteractive timeout 600 apt-get install -y -qq \
    -o Acquire::Retries=3 "$@" >/dev/null ||
    mee_die "apt-get install failed for: $*"
}

require_tools() {
  local missing=() tool
  for tool in tar openssl awk sed grep; do
    mee_have "$tool" || missing+=("$tool")
  done
  mee_have curl || mee_have wget || missing+=("curl")
  if [ "$KEY_ONLY" -eq 0 ] && ! mee_have chpasswd; then
    missing+=("chpasswd")
  fi
  if [ ${#missing[@]} -gt 0 ]; then
    if [ "$NO_INSTALL" -eq 1 ]; then
      mee_die "missing required tools: ${missing[*]} (drop --no-install to install them)"
    fi
    mee_info "installing missing tools: ${missing[*]}"
    install_packages openssh-server openssh-client curl ca-certificates openssl tar
  fi
  mee_have tar || mee_die "tar is required"
}

check_relay() {
  if [ "$MEE_SKIP_RELAY_CHECK" = "1" ]; then
    mee_info "skipping the relay preflight probe (MEE_SKIP_RELAY_CHECK=1)"
    return 0
  fi
  if mee_tcp_connect "$MEE_RELAY" 7835 "$MEE_PROBE_TIMEOUT"; then
    mee_note "relay control port $MEE_RELAY:7835 is reachable"
    return 0
  fi
  mee_warn "cannot reach the relay control port $MEE_RELAY:7835."
  mee_warn "bore will still be started, but expect connection errors in the tunnel log."
  mee_warn "check outbound TCP 7835, DNS, or try --relay <your-own-bore-server>."
  return 0
}

# ---------------------------------------------------------------------------
# Step: bore client
# ---------------------------------------------------------------------------

sha256_of() {
  if mee_have sha256sum; then
    sha256sum -- "$1" | awk '{print $1}'
  else
    openssl dgst -sha256 -- "$1" | awk '{print $NF}'
  fi
}

resolve_latest_bore_version() {
  [ -n "$BORE_VERSION_OVERRIDE" ] && {
    printf '%s' "$BORE_VERSION_OVERRIDE"
    return 0
  }
  curl -fsSL --connect-timeout 8 --max-time 20 \
    https://api.github.com/repos/ekzhang/bore/releases/latest 2>/dev/null |
    sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1
}

install_bore() {
  if [ -x "$MEE_BORE_BIN" ] && [ -z "$BORE_VERSION_OVERRIDE" ]; then
    mee_note "bore already installed ($("$MEE_BORE_BIN" --version 2>/dev/null || printf 'version unknown'))"
    return 0
  fi

  local arch
  case $(uname -m) in
    x86_64 | amd64) arch=x86_64-unknown-linux-musl ;;
    aarch64 | arm64) arch=aarch64-unknown-linux-musl ;;
    armv7l) arch=armv7-unknown-linux-musleabihf ;;
    armv6l | arm) arch=arm-unknown-linux-musleabi ;;
    i686 | i386) arch=i686-unknown-linux-musl ;;
    *) mee_die "unsupported architecture $(uname -m); install bore manually into $MEE_BORE_BIN" ;;
  esac

  local latest candidate candidates=()
  latest=$(resolve_latest_bore_version || true)
  [ -n "$latest" ] && candidates+=("$latest")
  for candidate in "$BORE_FALLBACK_VERSION" v0.5.15 v0.5.2; do
    [ -n "$candidate" ] || continue
    [ "$candidate" = "$latest" ] && continue
    candidates+=("$candidate")
  done

  local tmpdir
  tmpdir=$(mktemp -d "${MEE_TMP_DIR}/mee-bore.XXXXXX") || mee_die "cannot create a temp dir"

  local candidate url sha
  for candidate in "${candidates[@]}"; do
    url="https://github.com/ekzhang/bore/releases/download/${candidate}/bore-${candidate}-${arch}.tar.gz"
    mee_info "downloading bore ${candidate} ($arch)"
    if ! curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 10 \
      -o "$tmpdir/bore.tar.gz" "$url"; then
      mee_warn "download failed for ${candidate}; trying the next known release"
      continue
    fi
    if ! tar -xzf "$tmpdir/bore.tar.gz" -C "$tmpdir" bore 2>/dev/null; then
      mee_warn "the ${candidate} archive did not contain a bore binary"
      continue
    fi
    sha=$(sha256_of "$tmpdir/bore")
    install -m 0755 -D "$tmpdir/bore" "$MEE_BORE_BIN" ||
      mee_die "cannot install bore into $MEE_BORE_BIN"
    mee_note "installed bore ${candidate} (sha256 ${sha}) into $MEE_BORE_BIN"
    mee_warn "upstream publishes no checksum file, so that hash was recorded for comparison, not verified."
    rm -rf "$tmpdir"
    return 0
  done
  rm -rf "$tmpdir"
  mee_die "could not install bore for $arch (tried: ${candidates[*]})"
}

install_skill_binaries() {
  local src
  for src in public-ssh-watchdog.sh mee-supervise.sh; do
    [ -r "$MEE_SELF_DIR/$src" ] || continue
    install -m 0755 -D "$MEE_SELF_DIR/$src" "$MEE_BIN_DIR/${src%.sh}" ||
      mee_die "cannot install $src into $MEE_BIN_DIR"
  done
  if [ -r "$MEE_SELF_DIR/lib/common.sh" ]; then
    install -m 0644 -D "$MEE_SELF_DIR/lib/common.sh" "$MEE_LIB_DIR/common.sh" ||
      mee_die "cannot install common.sh into $MEE_LIB_DIR"
  fi
}

# ---------------------------------------------------------------------------
# Step: sshd configuration
# ---------------------------------------------------------------------------

ensure_host_keys() {
  local key
  for key in "$MEE_ETC_DIR"/ssh/ssh_host_*_key; do
    [ -f "$key" ] && return 0
  done
  mee_info "no SSH host keys found; generating them"
  if mee_have ssh-keygen; then
    ssh-keygen -A >/dev/null 2>&1 || mee_warn "ssh-keygen -A failed; sshd may refuse to start"
  else
    mee_warn "ssh-keygen is missing; sshd may refuse to start without host keys"
  fi
}

validate_sshd_config() {
  # sshd needs /run/sshd for privilege separation; without it `sshd -t` fails for
  # the wrong reason and the real error is hidden.
  mkdir -p /run/sshd 2>/dev/null || true
  chmod 755 /run/sshd 2>/dev/null || true
  local errfile=$MEE_RUN_DIR/sshd-test.err
  mee_state_ready >/dev/null 2>&1 || errfile=$(mktemp)
  if ! "$MEE_SSHD_BIN" -t 2>"$errfile"; then
    local err
    err=$(cat "$errfile" 2>/dev/null || true)
    rm -f "$errfile"
    mee_die "sshd rejected the configuration: ${err:-unknown error}"
  fi
  rm -f "$errfile"
  mee_note "sshd configuration syntax is valid"
}

prepare_sshd_dropin() {
  local password_auth=yes
  [ "$KEY_ONLY" -eq 1 ] && password_auth=no

  local content
  content=$(
    cat <<EOF
# Managed by manus-expose-endpoints. Remove with: $PROGRAM down --purge
#
# The file name starts with 00- on purpose. sshd_config uses the FIRST value it
# reads for a keyword and includes this directory in lexical order, so a
# later-sorted drop-in (for example Ubuntu's 50-cloud-init.conf, which can ship
# "PasswordAuthentication no") would otherwise silently win and lock the
# endpoint out. verify_effective_sshd_config() checks the outcome rather than
# assuming this worked.
PermitRootLogin $MEE_SSH_PERMIT_ROOT_LOGIN
PasswordAuthentication $password_auth
PubkeyAuthentication yes
EOF
  )

  if [ "$DRY_RUN" -eq 1 ]; then
    mee_info "would write $MEE_SSHD_DROPIN:"
    printf '%s\n' "$content"
    return 0
  fi

  mkdir -p "$MEE_SSHD_CONFIG_DIR" || mee_die "cannot create $MEE_SSHD_CONFIG_DIR"
  [ -f "$MEE_SSHD_DROPIN" ] || SSHD_DROPIN_CREATED=1
  printf '%s\n' "$content" >"$MEE_SSHD_DROPIN.tmp.$$" &&
    chmod 644 "$MEE_SSHD_DROPIN.tmp.$$" &&
    mv -f "$MEE_SSHD_DROPIN.tmp.$$" "$MEE_SSHD_DROPIN" ||
    mee_die "cannot write $MEE_SSHD_DROPIN"
  mee_note "wrote $MEE_SSHD_DROPIN"

  ensure_host_keys
  validate_sshd_config
}

# Reads the effective values back from sshd -T: the only check that proves the
# drop-in actually won against every other config file on the box.
verify_effective_sshd_config() {
  local effective permit_root password_auth wanted_password=yes
  [ "$KEY_ONLY" -eq 1 ] && wanted_password=no

  if ! effective=$("$MEE_SSHD_BIN" -T 2>/dev/null); then
    mee_warn "cannot read the effective sshd configuration (sshd -T failed); continuing unverified"
    return 0
  fi
  permit_root=$(printf '%s\n' "$effective" | sed -n 's/^permitrootlogin //p' | head -n 1)
  password_auth=$(printf '%s\n' "$effective" | sed -n 's/^passwordauthentication //p' | head -n 1)

  local problem=0
  case $MEE_SSH_PERMIT_ROOT_LOGIN in
    yes) [ "$permit_root" = "yes" ] || problem=1 ;;
    prohibit-password)
      case $permit_root in
        prohibit-password | without-password) ;;
        *) problem=1 ;;
      esac
      ;;
    *) problem=1 ;;
  esac
  [ "$password_auth" = "$wanted_password" ] || problem=1

  if [ "$problem" -ne 0 ]; then
    mee_error "the effective sshd configuration would not allow the requested login:"
    mee_error "  wanted: PermitRootLogin=$MEE_SSH_PERMIT_ROOT_LOGIN PasswordAuthentication=$wanted_password"
    mee_error "  actual: PermitRootLogin=${permit_root:-unknown} PasswordAuthentication=${password_auth:-unknown}"
    mee_error "another configuration file wins. Conflicting declarations found:"
    grep -rn --include='*.conf' -E '^[[:space:]]*(PermitRootLogin|PasswordAuthentication|Include)' \
      "$MEE_SSHD_CONFIG_DIR" 2>/dev/null | sed 's/^/    /' >&2 || true
    grep -n -E '^[[:space:]]*(PermitRootLogin|PasswordAuthentication|Include)' \
      "$MEE_SSHD_CONFIG" 2>/dev/null | sed 's/^/    /' >&2 || true
    mee_error "fix the conflicting file (or remove it) and run again."
    return 1
  fi
  mee_note "sshd effective config verified (PermitRootLogin=$permit_root, PasswordAuthentication=$password_auth)"
}

reload_sshd() {
  local quiet=${1:-}
  [ "$DRY_RUN" -eq 1 ] && return 0
  if [ "$SUPERVISOR" = "systemd" ]; then
    if "$MEE_SYSTEMCTL" reload ssh.service >/dev/null 2>&1; then
      [ -n "$quiet" ] || mee_note "reloaded ssh.service"
      return 0
    fi
    if "$MEE_SYSTEMCTL" restart ssh.service >/dev/null 2>&1; then
      [ -n "$quiet" ] || mee_note "restarted ssh.service"
      return 0
    fi
    "$MEE_SYSTEMCTL" start ssh.socket >/dev/null 2>&1 || true
    return 0
  fi
  # No systemd: signal ONLY the listening sshd, never a per-session child.
  local pid cmd
  pid=$(mee_listener_pid "$MEE_SSH_LOCAL_PORT" || true)
  if [ -n "$pid" ] && [ -r "/proc/$pid/cmdline" ]; then
    cmd=$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null || true)
    case $cmd in
      *sshd*)
        kill -HUP "$pid" 2>/dev/null || true
        [ -n "$quiet" ] || mee_note "sent SIGHUP to the sshd listener (pid $pid)"
        ;;
      *)
        mee_warn "port $MEE_SSH_LOCAL_PORT is held by something that is not sshd: ${cmd:-unknown}"
        ;;
    esac
  fi
}

ensure_sshd_running() {
  if [ "$SUPERVISOR" = "systemd" ]; then
    if "$MEE_SYSTEMCTL" is-active --quiet ssh.socket 2>/dev/null; then
      # Socket-activated sshd re-reads its config for every connection, so the
      # socket only has to be listening; no reload is required.
      "$MEE_SYSTEMCTL" start ssh.socket >/dev/null 2>&1 || true
      mee_note "using socket-activated SSH (ssh.socket)"
    elif "$MEE_SYSTEMCTL" is-active --quiet ssh.service 2>/dev/null; then
      reload_sshd
    elif "$MEE_SYSTEMCTL" is-enabled --quiet ssh.service 2>/dev/null; then
      "$MEE_SYSTEMCTL" start ssh.service >/dev/null 2>&1 || true
    elif "$MEE_SYSTEMCTL" is-enabled --quiet ssh.socket 2>/dev/null; then
      "$MEE_SYSTEMCTL" start ssh.socket >/dev/null 2>&1 || true
    else
      "$MEE_SYSTEMCTL" enable --now ssh.service >/dev/null 2>&1 ||
        mee_warn "could not enable ssh.service; trying to start sshd directly"
    fi
  fi

  if ! mee_port_listening "$MEE_SSH_LOCAL_PORT"; then
    if [ "$SUPERVISOR" = "systemd" ] && ! "$MEE_SYSTEMCTL" is-active --quiet ssh.socket 2>/dev/null; then
      "$MEE_SYSTEMCTL" start ssh.service >/dev/null 2>&1 || true
    fi
  fi
  if ! mee_port_listening "$MEE_SSH_LOCAL_PORT"; then
    mkdir -p /run/sshd 2>/dev/null || true
    "$MEE_SSHD_BIN" >/dev/null 2>&1 || true
  fi

  local waited=0
  while [ "$waited" -lt 10 ]; do
    mee_port_listening "$MEE_SSH_LOCAL_PORT" && break
    sleep 1
    waited=$((waited + 1))
  done
  if ! mee_port_listening "$MEE_SSH_LOCAL_PORT"; then
    mee_error "nothing is listening on local port $MEE_SSH_LOCAL_PORT after 10s."
    mee_error "current listeners:"
    "$MEE_SS" -ltnp 2>/dev/null | head -n 20 | sed 's/^/    /' >&2 || true
    mee_error "try: systemctl status ssh.socket ssh.service"
    return 1
  fi
  mee_note "sshd is listening on port $MEE_SSH_LOCAL_PORT"
}

# ---------------------------------------------------------------------------
# Step: root credentials
# ---------------------------------------------------------------------------

capture_original_root_hash() {
  local current previous stored
  current=$(awk -F: '$1=="root"{print $2}' "$MEE_SHADOW_FILE" 2>/dev/null | head -n 1 || true)
  previous=$(mee_state_get ORIGINAL_ROOT_HASH 2>/dev/null || true)
  [ -n "$previous" ] && return 0
  # If the current hash is already the password this skill generated (state was
  # lost, or a previous run was purged), there is no recoverable original. Lock
  # the account on purge instead of "restoring" our own password.
  stored=$(cat "$MEE_PASSWORD_FILE" 2>/dev/null || true)
  if [ -n "$stored" ] && password_matches_hash "$stored" "$current"; then
    mee_state_set ORIGINAL_ROOT_HASH "!" || true
    mee_note "root already uses this skill's password; 'down --purge' will lock root password login"
    return 0
  fi
  mee_state_set ORIGINAL_ROOT_HASH "${current:-!}" || true
  mee_note "recorded the current root password hash so 'down --purge' can restore it"
}

# True when PASSWORD hashes to HASH (only for schemes openssl can recompute).
password_matches_hash() { # password hash
  local password=$1 hash=$2 salt scheme computed
  case $hash in
    '$6$'* | '$5$'* | '$1$'*) ;;
    *) return 1 ;;
  esac
  salt=$(printf '%s' "$hash" | cut -d'$' -f3)
  case $hash in
    '$6$'*) scheme=6 ;;
    '$5$'*) scheme=5 ;;
    *) scheme=1 ;;
  esac
  computed=$(openssl passwd "-$scheme" -salt "$salt" -- "$password" 2>/dev/null || true)
  [ -n "$computed" ] && [ "$computed" = "$hash" ]
}

generate_password() {
  local password
  password=$(openssl rand -hex 24) || mee_die "cannot generate a random password"
  [ ${#password} -eq 48 ] || mee_die "unexpected random password length"
  printf '%s\n' "$password"
}

apply_root_password() { # password
  local password=$1
  printf '%s\n' "$password" >"$MEE_PASSWORD_FILE.tmp.$$" &&
    chmod 600 "$MEE_PASSWORD_FILE.tmp.$$" &&
    mv -f "$MEE_PASSWORD_FILE.tmp.$$" "$MEE_PASSWORD_FILE" ||
    mee_die "cannot write $MEE_PASSWORD_FILE"
  printf 'root:%s\n' "$password" | chpasswd 2>/dev/null ||
    mee_die "chpasswd failed; the root password was not changed"
}

verify_password_matches_shadow() { # password
  local password=$1 hash salt scheme computed
  [ "$DRY_RUN" -eq 1 ] && return 0
  hash=$(awk -F: '$1=="root"{print $2}' "$MEE_SHADOW_FILE" 2>/dev/null | head -n 1 || true)
  case $hash in
    '' | '!' | '*' | '!!')
      mee_warn "root has no usable password hash after chpasswd; password login will fail"
      mee_warn "check /etc/pam.d/chpasswd and /etc/shadow permissions"
      return 0
      ;;
    '$6$'* | '$5$'* | '$1$'*)
      salt=$(printf '%s' "$hash" | cut -d'$' -f3)
      case $hash in
        '$6$'*) scheme=6 ;;
        '$5$'*) scheme=5 ;;
        *) scheme=1 ;;
      esac
      computed=$(openssl passwd "-$scheme" -salt "$salt" -- "$password" 2>/dev/null || true)
      if [ -z "$computed" ]; then
        mee_note "openssl cannot recompute this hash scheme; skipping the shadow match check"
      elif [ "$computed" = "$hash" ]; then
        mee_note "verified the root password against /etc/shadow"
      else
        mee_warn "the generated root password does NOT match the shadow entry; password login would fail"
      fi
      ;;
    *)
      mee_note "root hash uses $(printf '%s' "$hash" | cut -c1-3), which openssl cannot recompute; skipping the match check"
      ;;
  esac
}

prepare_credentials() {
  [ -n "$SSH_KEY" ] && install_authorized_key "$SSH_KEY"

  if [ "$KEY_ONLY" -eq 1 ]; then
    PASSWORD=""
    mee_note "password login disabled (--key-only); the stored password file was not touched"
    return 0
  fi

  if [ "$DRY_RUN" -eq 1 ]; then
    if [ -s "$MEE_PASSWORD_FILE" ]; then
      mee_info "would reuse and re-apply the stored root password in $MEE_PASSWORD_FILE"
    else
      mee_info "would generate a root password into $MEE_PASSWORD_FILE"
    fi
    PASSWORD="<generated>"
    return 0
  fi

  capture_original_root_hash

  local existing=""
  [ -s "$MEE_PASSWORD_FILE" ] && existing=$(cat "$MEE_PASSWORD_FILE" 2>/dev/null || true)

  if [ -n "$existing" ] && [ "$ROTATE_PASSWORD" -eq 0 ]; then
    PASSWORD=$existing
    chmod 600 "$MEE_PASSWORD_FILE" 2>/dev/null || true
    # Re-apply unconditionally: a sandbox restart or an interrupted earlier run
    # can leave file and shadow out of sync, which hands the user a password
    # that cannot log in.
    if printf 'root:%s\n' "$PASSWORD" | chpasswd 2>/dev/null; then
      mee_note "reused and re-applied the stored root password"
    else
      mee_warn "re-applying the stored password failed; generating a new one"
      PASSWORD=$(generate_password)
      apply_root_password "$PASSWORD"
      mee_note "generated a new root password"
    fi
  else
    PASSWORD=$(generate_password)
    apply_root_password "$PASSWORD"
    mee_note "generated a new root password in $MEE_PASSWORD_FILE (mode 600)"
  fi

  verify_password_matches_shadow "$PASSWORD"
}

install_authorized_key() { # path
  local key_path=$1 pub="" line
  local dir=${MEE_AUTHORIZED_KEYS%/*}
  [ -r "$key_path" ] || mee_die "cannot read --ssh-key: $key_path"
  case $key_path in
    *.pub) pub=$key_path ;;
    *) [ -r "$key_path.pub" ] && pub=$key_path.pub ;;
  esac
  if [ -z "$pub" ]; then
    mee_have ssh-keygen || mee_die "pass the .pub file; ssh-keygen is not available to derive it"
    pub=$(mktemp "${MEE_TMP_DIR}/mee-pub.XXXXXX")
    if ssh-keygen -y -f "$key_path" >"$pub" 2>/dev/null; then
      mee_note "derived the public key from the private key"
    else
      rm -f "$pub"
      mee_die "--ssh-key is neither a public key nor a readable private key: $key_path"
    fi
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    mee_info "would authorize $(basename "$pub") for root in $MEE_AUTHORIZED_KEYS"
    return 0
  fi
  mkdir -p "$dir" && chmod 700 "$dir"
  touch "$MEE_AUTHORIZED_KEYS"
  chmod 600 "$MEE_AUTHORIZED_KEYS"
  line=$(grep -vE '^[[:space:]]*(#|$)' "$pub" | head -n 1 || true)
  [ -n "$line" ] || mee_die "no usable key found in $pub"
  if grep -qxF -- "$line" "$MEE_AUTHORIZED_KEYS"; then
    mee_note "the requested public key is already authorized for root"
  else
    printf '%s\n' "$line" >>"$MEE_AUTHORIZED_KEYS"
    mee_note "authorized the requested key for root"
  fi
}

# ---------------------------------------------------------------------------
# Step: VNC
# ---------------------------------------------------------------------------

detect_vnc_auth() {
  local cmd
  cmd=$(mee_listener_command "$MEE_VNC_LOCAL_PORT" || true)
  if [ -z "$cmd" ]; then
    printf '%s' "unknown (the listener command line is not readable)"
    return 0
  fi
  case $cmd in
    *-nopw*) printf '%s' "disabled by the running VNC server (-nopw)" ;;
    *-rfbauth* | *-passwdfile* | *-passwd* | *SecurityTypes*)
      printf '%s' "configured by the existing VNC server; use that server's credential"
      ;;
    *) printf '%s' "none detected; treat this endpoint as unauthenticated" ;;
  esac
}

check_vnc_listener() {
  mee_port_listening "$MEE_VNC_LOCAL_PORT" && {
    mee_note "VNC server is listening on port $MEE_VNC_LOCAL_PORT"
    return 0
  }
  mee_error "no VNC server is listening on local port $MEE_VNC_LOCAL_PORT."
  mee_error "current listeners:"
  "$MEE_SS" -ltnp 2>/dev/null | head -n 20 | sed 's/^/    /' >&2 || true
  mee_error "start the desktop/VNC server, pass --vnc-port N, or use --no-vnc."
  return 1
}

# ---------------------------------------------------------------------------
# Step: tunnels
# ---------------------------------------------------------------------------

TUNNEL_KINDS=()

planned_kinds() {
  TUNNEL_KINDS=(ssh)
  [ "$NO_VNC" -eq 1 ] || TUNNEL_KINDS+=(vnc)
}

pin_for() { # kind
  case $1 in
    ssh) printf '%s' "$PIN_SSH" ;;
    vnc) printf '%s' "$PIN_VNC" ;;
  esac
}

set_pin_for() { # kind value
  case $1 in
    ssh) PIN_SSH=$2 ;;
    vnc) PIN_VNC=$2 ;;
  esac
}

# Reuse the port the relay handed out last time when the user did not ask for a
# specific one. bore.pub honours -p, so a restart keeps the same public port
# instead of handing out a new one.
resolve_pins() {
  local kind pin
  for kind in "${TUNNEL_KINDS[@]}"; do
    pin=""
    if [ "$NO_PIN" -eq 0 ]; then
      case $kind in
        ssh)
          pin=${PREFERRED_SSH_PORT:-}
          [ -n "$pin" ] || pin=$(mee_state_get PIN_SSH 2>/dev/null || true)
          ;;
        vnc)
          pin=${PREFERRED_VNC_PORT:-}
          [ -n "$pin" ] || pin=$(mee_state_get PIN_VNC 2>/dev/null || true)
          ;;
      esac
    fi
    mee_valid_port "$pin" || pin=""
    set_pin_for "$kind" "$pin"
  done
}

stop_existing() {
  local kind unit
  [ "$DRY_RUN" -eq 1 ] && return 0
  if [ "$SUPERVISOR" = "systemd" ]; then
    # Watchdog FIRST: it restarts inactive tunnel units, so stopping the tunnels
    # while it is still armed races with this script.
    if mee_svc_is_active "$MEE_WATCHDOG_SERVICE"; then
      "$MEE_SYSTEMCTL" stop "$MEE_WATCHDOG_SERVICE" >/dev/null 2>&1 || true
      mee_info "stopped the previous watchdog"
    fi
    for kind in "${TUNNEL_KINDS[@]}"; do
      unit=$(mee_tunnel_service "$kind")
      if mee_svc_is_active "$unit"; then
        "$MEE_SYSTEMCTL" stop "$unit" >/dev/null 2>&1 || true
        mee_info "stopped the previous $kind tunnel ($unit)"
      fi
    done
  else
    stop_fallback_supervisor quiet || true
  fi
  rm -f "$MEE_SSH_PID_FILE" "$MEE_VNC_PID_FILE" "$MEE_SSH_LOG" "$MEE_VNC_LOG" 2>/dev/null || true
}

write_units() {
  local kind pin rc
  for kind in "${TUNNEL_KINDS[@]}"; do
    pin=$(pin_for "$kind")
    if [ "$DRY_RUN" -eq 1 ]; then
      mee_info "would write $(mee_unit_file "$kind"):"
      mee_render_tunnel_unit "$kind" "$pin"
      continue
    fi
    rc=0
    mee_render_tunnel_unit "$kind" "$pin" | mee_install_unit "$(mee_unit_file "$kind")" || rc=$?
    case $rc in
      0) mee_note "wrote $(mee_unit_file "$kind")" ;;
      2) mee_note "$(mee_unit_file "$kind") is already up to date" ;;
      *) mee_die "cannot write $(mee_unit_file "$kind")" ;;
    esac
  done

  if [ "$DRY_RUN" -eq 1 ]; then
    mee_info "would write $MEE_SYSTEMD_DIR/$MEE_WATCHDOG_SERVICE:"
    mee_render_watchdog_unit
    return 0
  fi
  if [ "$SUPERVISOR" = "systemd" ]; then
    mee_render_watchdog_unit | mee_install_unit "$MEE_SYSTEMD_DIR/$MEE_WATCHDOG_SERVICE" || true
  fi
}

start_tunnels() {
  local kind
  if [ "$DRY_RUN" -eq 1 ]; then
    for kind in "${TUNNEL_KINDS[@]}"; do
      mee_info "would run: $(mee_tunnel_command "$kind" "$(pin_for "$kind")")"
    done
    if [ "$SUPERVISOR" = "systemd" ]; then
      mee_info "would enable and start $MEE_SSH_SERVICE $MEE_VNC_SERVICE $MEE_WATCHDOG_SERVICE"
    else
      mee_info "would start the fallback supervisor $MEE_SUPERVISE_BIN"
    fi
    TUNNELS_STARTED=1
    return 0
  fi

  if [ "$SUPERVISOR" = "systemd" ]; then
    if start_tunnels_via_systemd; then
      TUNNELS_STARTED=1
      "$MEE_SYSTEMCTL" enable "$MEE_WATCHDOG_SERVICE" >/dev/null 2>&1 || true
      "$MEE_SYSTEMCTL" restart "$MEE_WATCHDOG_SERVICE" >/dev/null 2>&1 ||
        mee_warn "the watchdog unit did not start; systemd still supervises the tunnels"
      # PID files are diagnostics only; systemd remains the lifecycle owner.
      printf '%s\n' "$(mee_svc_main_pid "$MEE_SSH_SERVICE")" >"$MEE_SSH_PID_FILE" 2>/dev/null || true
      printf '%s\n' "$(mee_svc_main_pid "$MEE_VNC_SERVICE")" >"$MEE_VNC_PID_FILE" 2>/dev/null || true
      chmod 600 "$MEE_SSH_PID_FILE" "$MEE_VNC_PID_FILE" 2>/dev/null || true
      return 0
    fi
    # The manager answered a moment ago but cannot start the units now. Falling
    # back keeps the run useful instead of leaving the user with nothing.
    mee_warn "systemd could not start the tunnel units; switching to the built-in supervisor"
    SUPERVISOR=fallback
    for kind in "${TUNNEL_KINDS[@]}"; do
      "$MEE_SYSTEMCTL" stop "$(mee_tunnel_service "$kind")" >/dev/null 2>&1 || true
    done
  fi

  start_fallback_supervisor
}

start_tunnels_via_systemd() {
  local kind unit
  timeout 20 "$MEE_SYSTEMCTL" daemon-reload ||
    mee_warn "systemctl daemon-reload failed; the units may need a manual 'systemctl daemon-reload'"
  for kind in "${TUNNEL_KINDS[@]}"; do
    unit=$(mee_tunnel_service "$kind")
    "$MEE_SYSTEMCTL" enable "$unit" >/dev/null 2>&1 || true
    # A start that fails immediately is not necessarily fatal: a rejected pinned
    # port exits at once. await_ports() inspects the log and decides.
    if timeout 30 "$MEE_SYSTEMCTL" restart "$unit" >/dev/null 2>&1; then
      mee_info "started $unit"
    else
      mee_warn "systemctl restart $unit returned an error"
      return 1
    fi
  done
  return 0
}

start_fallback_supervisor() {
  local kind pin
  [ -x "$MEE_SUPERVISE_BIN" ] || mee_die "fallback supervisor is missing: $MEE_SUPERVISE_BIN"
  for kind in "${TUNNEL_KINDS[@]}"; do
    pin=$(pin_for "$kind")
    mee_start_fallback_tunnel "$kind" "$pin" ||
      mee_die "could not start the fallback supervisor for the $kind tunnel"
    mee_info "started a fallback supervisor for the $kind tunnel (log: $(mee_tunnel_log "$kind"))"
  done
  TUNNELS_STARTED=1
}

stop_fallback_supervisor() {
  local quiet=${1:-} kind failed=0
  for kind in ssh vnc; do
    if mee_stop_fallback_tunnel "$kind" "$quiet"; then
      [ -n "$quiet" ] || mee_info "stopped the fallback supervisor for the $kind tunnel"
    else
      failed=1
      mee_warn "could not stop the $kind tunnel supervisor; the public port may stay open"
    fi
  done
  return "$failed"
}

restart_kind() { # kind [pin]
  local kind=$1 pin=${2:-} unit pidfile
  if [ "$SUPERVISOR" = "systemd" ]; then
    unit=$(mee_tunnel_service "$kind")
    mee_render_tunnel_unit "$kind" "$pin" | mee_install_unit "$(mee_unit_file "$kind")" || true
    "$MEE_SYSTEMCTL" daemon-reload >/dev/null 2>&1 || true
    "$MEE_SYSTEMCTL" restart "$unit" >/dev/null 2>&1 || return 1
  else
    mee_restart_tunnel "$kind" "$pin" || return 1
  fi
  return 0
}

wait_for_port() { # kind offset deadline -> prints port
  local kind=$1 offset=$2 deadline=$3 log i=0 port=""
  log=$(mee_tunnel_log "$kind")
  while [ "$i" -lt "$deadline" ]; do
    if port=$(mee_parse_public_port "$log" "$offset"); then
      printf '%s' "$port"
      return 0
    fi
    mee_log_matches "$log" "$offset" 'port already in use' && return 1
    if [ "$SUPERVISOR" = "systemd" ] && ! mee_svc_is_active "$(mee_tunnel_service "$kind")"; then
      return 1
    fi
    sleep 1
    i=$((i + 1))
  done
  return 1
}

await_ports() {
  local kind log offset port pin
  for kind in "${TUNNEL_KINDS[@]}"; do
    log=$(mee_tunnel_log "$kind")
    case $kind in
      ssh) offset=${OFFSET_SSH:-0} ;;
      vnc) offset=${OFFSET_VNC:-0} ;;
    esac
    port=$(wait_for_port "$kind" "$offset" "$MAX_WAIT" || true)

    if [ -z "$port" ] && mee_log_matches "$log" "$offset" 'port already in use'; then
      pin=$(pin_for "$kind")
      if [ -n "$pin" ]; then
        # The relay frees the old mapping a moment after the previous tunnel
        # disconnects, so a refresh can see "port already in use" for a port we
        # just owned. Wait and ask again before giving the pin up.
        mee_warn "the relay refused the pinned $kind port $pin; retrying after a short wait"
        sleep 4
        offset=$(mee_file_size "$log" 2>/dev/null || printf '0')
        if restart_kind "$kind" "$pin" &&
          port=$(wait_for_port "$kind" "$offset" 15 || true) && [ -n "$port" ]; then
          case $kind in
            ssh) SSH_PORT=$port ;;
            vnc) VNC_PORT=$port ;;
          esac
          mee_note "the relay accepted the pinned $kind port $port after a retry"
          continue
        fi
        mee_warn "the relay still refuses the pinned $kind port $pin (already in use); retrying without a pin"
        set_pin_for "$kind" ""
        case $kind in
          ssh) PIN_APPLIED_SSH=0 ;;
          vnc) PIN_APPLIED_VNC=0 ;;
        esac
        offset=$(mee_file_size "$log" 2>/dev/null || printf '0')
        restart_kind "$kind" "" || mee_die "could not restart the $kind tunnel"
        port=$(wait_for_port "$kind" "$offset" "$MAX_WAIT" || true)
      fi
    fi

    if [ -z "$port" ]; then
      mee_error "no public port was assigned for the $kind tunnel within ${MAX_WAIT}s."
      mee_error "tunnel log ($log):"
      tail -n 20 -- "$log" 2>/dev/null | sed 's/^/    /' >&2 || true
      mee_error "common causes: no outbound internet access, relay down, or a rejected pinned port."
      return 1
    fi
    case $kind in
      ssh) SSH_PORT=$port ;;
      vnc) VNC_PORT=$port ;;
    esac
    mee_note "relay assigned public $kind port $port"
  done
}

# ---------------------------------------------------------------------------
# Step: verification
# ---------------------------------------------------------------------------

verify_endpoints() {
  local failures=0 rc banner
  if [ -n "$SSH_PORT" ]; then
    if banner=$(mee_probe_endpoint_retry "$MEE_RELAY" "$SSH_PORT" "SSH-2.0-"); then
      mee_note "verified the SSH endpoint: $MEE_RELAY:$SSH_PORT answered '$banner'"
    else
      rc=$?
      failures=$((failures + 1))
      if [ "$rc" -eq 2 ]; then
        mee_warn "port $SSH_PORT is reachable but did not speak SSH (saw: ${banner:-nothing})"
        mee_warn "is local port $MEE_SSH_LOCAL_PORT really the SSH daemon?"
      else
        mee_warn "the SSH endpoint $MEE_RELAY:$SSH_PORT did not answer"
      fi
    fi
  fi
  if [ -n "$VNC_PORT" ]; then
    if banner=$(mee_probe_endpoint_retry "$MEE_RELAY" "$VNC_PORT" "RFB "); then
      mee_note "verified the VNC endpoint: $MEE_RELAY:$VNC_PORT answered '$banner'"
    else
      rc=$?
      failures=$((failures + 1))
      if [ "$rc" -eq 2 ]; then
        mee_warn "port $VNC_PORT is reachable but did not speak RFB (saw: ${banner:-nothing})"
        mee_warn "is local port $MEE_VNC_LOCAL_PORT really the VNC server?"
      else
        mee_warn "the VNC endpoint $MEE_RELAY:$VNC_PORT did not answer"
      fi
    fi
  fi
  VERIFY_FAILURES=$failures
  return 0
}

# Optional and the strongest possible proof: a real SSH login through the relay.
verify_ssh_login() {
  local private_key=""
  [ -n "$SSH_KEY" ] || return 0
  case $SSH_KEY in
    *.pub) [ -r "${SSH_KEY%.pub}" ] && private_key=${SSH_KEY%.pub} ;;
    *) [ -r "$SSH_KEY" ] && private_key=$SSH_KEY ;;
  esac
  [ -n "$private_key" ] || return 0
  mee_have ssh || return 0
  [ -n "$SSH_PORT" ] || return 0
  if timeout 20 ssh -i "$private_key" -p "$SSH_PORT" \
    -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o ConnectTimeout=10 -o LogLevel=ERROR root@"$MEE_RELAY" true 2>/dev/null; then
    mee_note "verified a real SSH login through the relay using $private_key"
  else
    mee_warn "the SSH login test with $private_key failed; the key may not be authorized for root"
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Step: persistence
# ---------------------------------------------------------------------------

persist_state() {
  mee_state_ready || true
  mee_state_set RELAY "$MEE_RELAY" || true
  mee_state_set SSH_LOCAL_PORT "$MEE_SSH_LOCAL_PORT" || true
  mee_state_set VNC_LOCAL_PORT "$MEE_VNC_LOCAL_PORT" || true
  mee_state_set SUPERVISOR "$SUPERVISOR" || true
  mee_state_set SSH_PORT "$SSH_PORT" || true
  mee_state_set VNC_PORT "$VNC_PORT" || true
  mee_state_set PIN_SSH "$PIN_SSH" || true
  mee_state_set PIN_VNC "$PIN_VNC" || true
  mee_state_set KEY_ONLY "$KEY_ONLY" || true
  mee_state_set NO_VNC "$NO_VNC" || true
  mee_state_set SSH_VERIFIED "$SSH_VERIFIED" || true
  mee_state_set VNC_VERIFIED "$VNC_VERIFIED" || true
  mee_state_set STARTED_AT "$(mee_utc)" || true
}

# ---------------------------------------------------------------------------
# Report
# ---------------------------------------------------------------------------

print_report() {
  local supervisor_note
  case $SUPERVISOR in
    systemd)
      supervisor_note="$MEE_SSH_SERVICE, $MEE_VNC_SERVICE, $MEE_WATCHDOG_SERVICE (systemd, Restart=always)"
      ;;
    *)
      supervisor_note="$MEE_SUPERVISE_BIN (fallback: no systemd; restarts bore, not the sandbox)"
      ;;
  esac

  printf '\n%s\n' "============================================================"
  printf '  MANUS PUBLIC SSH AND VNC ENDPOINTS READY\n'
  printf '%s\n' "============================================================"
  printf '  SSH hostname        : %s\n' "$MEE_RELAY"
  printf '  SSH port            : %s%s\n' "$SSH_PORT" "$([ "$PIN_APPLIED_SSH" -eq 1 ] && printf ' (pinned)')"
  printf '  SSH username        : root\n'
  if [ -n "$PASSWORD" ]; then
    printf '  SSH password        : %s\n' "$PASSWORD"
  else
    printf '  SSH password        : not enabled (key-only)\n'
  fi
  printf '  SSH command         : ssh -p %s root@%s\n' "$SSH_PORT" "$MEE_RELAY"
  printf '\n'
  if [ "$NO_VNC" -eq 0 ] && [ -n "$VNC_PORT" ]; then
    printf '  VNC hostname        : %s\n' "$MEE_RELAY"
    printf '  VNC port            : %s%s\n' "$VNC_PORT" "$([ "$PIN_APPLIED_VNC" -eq 1 ] && printf ' (pinned)')"
    printf '  VNC local port      : %s\n' "$MEE_VNC_LOCAL_PORT"
    printf '  VNC authentication  : %s\n' "$(detect_vnc_auth)"
    printf '  VNC username        : not used by the RFB protocol\n'
  else
    printf '  VNC                 : not published (--no-vnc)\n'
  fi
  printf '%s\n' "============================================================"
  printf '  reachability        : %s\n' "$VERIFY_SUMMARY"
  printf '  supervisor          : %s\n' "$supervisor_note"
  printf '  SSH tunnel log      : %s\n' "$MEE_SSH_LOG"
  if [ "$NO_VNC" -eq 0 ]; then
    printf '  VNC tunnel log      : %s\n' "$MEE_VNC_LOG"
  fi
  if [ -n "$PASSWORD" ]; then
    printf '  password file       : %s (mode 600)\n' "$MEE_PASSWORD_FILE"
  fi
  printf '  next                : %s status | %s doctor | %s down --purge\n' \
    "$PROGRAM" "$PROGRAM" "$PROGRAM"
  printf '%s\n' "============================================================"
  if [ "$VERIFY_FAILURES" -ne 0 ]; then
    printf '[!] The endpoints are configured but NOT confirmed reachable.\n'
    printf '[!] Run "%s doctor" before relying on these ports.\n' "$PROGRAM"
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Command: up
# ---------------------------------------------------------------------------

cmd_up() {
  # A dry run changes nothing, so it is safe (and useful) to allow it without
  # root and without taking the setup lock.
  if [ "$DRY_RUN" -eq 1 ]; then
    mee_info "dry run: nothing will be changed and root is not required"
  else
    mee_require_root
    take_lock
  fi
  trap on_failure ERR

  if [ "$NO_VNC" -eq 1 ]; then
    mee_info "publishing local SSH :$MEE_SSH_LOCAL_PORT via relay $MEE_RELAY (VNC skipped)"
  else
    mee_info "publishing local SSH :$MEE_SSH_LOCAL_PORT and VNC :$MEE_VNC_LOCAL_PORT via relay $MEE_RELAY"
  fi

  detect_supervisor
  require_tools
  planned_kinds

  [ "$NO_VNC" -eq 1 ] || check_vnc_listener
  check_relay

  if [ "$DRY_RUN" -eq 0 ]; then
    install_bore
    install_skill_binaries
  else
    mee_info "would ensure the bore client is installed at $MEE_BORE_BIN"
  fi

  prepare_sshd_dropin
  if [ "$DRY_RUN" -eq 0 ]; then
    ensure_sshd_running || fail_setup "sshd is not listening on port $MEE_SSH_LOCAL_PORT"
    verify_effective_sshd_config ||
      fail_setup "the effective sshd configuration does not allow the requested login"
  fi
  prepare_credentials

  resolve_pins
  stop_existing
  write_units
  # Snapshot the log sizes BEFORE starting: bore announces its port within
  # milliseconds, and an offset taken afterwards would hide that first line.
  OFFSET_SSH=$(mee_file_size "$MEE_SSH_LOG" 2>/dev/null || printf '0')
  OFFSET_VNC=$(mee_file_size "$MEE_VNC_LOG" 2>/dev/null || printf '0')
  # Whether this run actually asked the relay for a specific port; used by the
  # report so a remembered pin is not misreported as applied.
  [ -n "$PIN_SSH" ] && PIN_APPLIED_SSH=1 || PIN_APPLIED_SSH=0
  [ -n "$PIN_VNC" ] && PIN_APPLIED_VNC=1 || PIN_APPLIED_VNC=0
  start_tunnels

  if [ "$DRY_RUN" -eq 1 ]; then
    mee_note "dry run complete; nothing was changed"
    trap - ERR
    return 0
  fi

  await_ports || fail_setup "the relay did not assign the public ports"

  verify_endpoints
  if [ "$VERIFY_FAILURES" -eq 0 ]; then
    SSH_VERIFIED=verified
    VNC_VERIFIED=verified
    if [ "$NO_VNC" -eq 0 ]; then
      VERIFY_SUMMARY="verified end to end through $MEE_RELAY (SSH and VNC banners)"
    else
      VERIFY_SUMMARY="verified end to end through $MEE_RELAY (SSH banner)"
    fi
  else
    SSH_VERIFIED=unverified
    VNC_VERIFIED=unverified
    VERIFY_SUMMARY="NOT verified ($VERIFY_FAILURES endpoint(s) did not answer)"
  fi
  verify_ssh_login
  # Remember the ports that worked so a refresh can ask the relay for the same
  # ones. --no-pin means "forget them".
  if [ "$NO_PIN" -eq 0 ]; then
    [ -n "$SSH_PORT" ] && PIN_SSH=$SSH_PORT
    [ -n "$VNC_PORT" ] && PIN_VNC=$VNC_PORT
  fi
  persist_state

  print_report
  trap - ERR
  [ "$VERIFY_FAILURES" -eq 0 ] || return 3
  return 0
}

# ---------------------------------------------------------------------------
# Command: status
# ---------------------------------------------------------------------------

json_escape() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/ }
  s=${s//$'\t'/ }
  printf '%s' "$s"
}

pidfile_value() { # pidfile -> pid or 'none'
  local file=$1
  [ -r "$file" ] || { printf 'none'; return 0; }
  local pid
  pid=$(tr -d '[:space:]' <"$file" 2>/dev/null || true)
  case $pid in
    '' | *[!0-9]*) printf 'none' ;;
    *) printf '%s' "$pid" ;;
  esac
}

svc_state_description() { # unit | "fallback"
  local unit=$1 state sub
  case $unit in
    fallback) printf 'fallback supervisor (no systemd)'; return 0 ;;
  esac
  if ! mee_systemd_available; then
    printf 'systemd not available'
    return 0
  fi
  state=$(mee_svc_active_state "$unit")
  sub=$(mee_svc_sub_state "$unit")
  printf '%s (%s)' "${state:-unknown}" "${sub:-unknown}"
}

cmd_status() {
  local relay ssh_port vnc_port supervisor dropin_present password_present
  relay=$(mee_state_get RELAY 2>/dev/null || printf '%s' "$MEE_RELAY")
  supervisor=$(mee_state_get SUPERVISOR 2>/dev/null || true)
  # No recorded state yet: report what this host would actually use rather than
  # the default.
  [ -n "$supervisor" ] || supervisor=$(mee_supervisor_mode)
  ssh_port=$(mee_parse_public_port "$MEE_SSH_LOG" 0 2>/dev/null || true)
  vnc_port=$(mee_parse_public_port "$MEE_VNC_LOG" 0 2>/dev/null || true)
  [ -n "$ssh_port" ] || ssh_port=$(mee_state_get SSH_PORT 2>/dev/null || true)
  [ -n "$vnc_port" ] || vnc_port=$(mee_state_get VNC_PORT 2>/dev/null || true)
  if [ -f "$MEE_SSHD_DROPIN" ]; then dropin_present=yes; else dropin_present=no; fi
  if [ -s "$MEE_PASSWORD_FILE" ]; then password_present=yes; else password_present=no; fi

  local ssh_listener=no vnc_listener=no
  mee_port_listening "$MEE_SSH_LOCAL_PORT" && ssh_listener=yes
  mee_port_listening "$MEE_VNC_LOCAL_PORT" && vnc_listener=yes

  local ssh_reach=unknown vnc_reach=unknown
  if [ -n "$ssh_port" ]; then
    if mee_probe_endpoint "$relay" "$ssh_port" "SSH-2.0-"; then ssh_reach=reachable; else ssh_reach=unreachable; fi
  fi
  if [ -n "$vnc_port" ]; then
    if mee_probe_endpoint "$relay" "$vnc_port" "RFB "; then vnc_reach=reachable; else vnc_reach=unreachable; fi
  fi

  local unit_state
  if [ "$supervisor" = "systemd" ]; then
    unit_state=$(svc_state_description "$MEE_SSH_SERVICE")
  else
    unit_state="no systemd on this host"
  fi

  if [ "$JSON" -eq 1 ]; then
    printf '{\n'
    printf '  "relay": "%s",\n' "$(json_escape "$relay")"
    printf '  "supervisor": "%s",\n' "$(json_escape "$supervisor")"
    printf '  "ssh": {"public_port": %s, "local_port": %s, "local_listener": "%s", "reachable": "%s"},\n' \
      "${ssh_port:-null}" "$MEE_SSH_LOCAL_PORT" "$ssh_listener" "$ssh_reach"
    printf '  "vnc": {"public_port": %s, "local_port": %s, "local_listener": "%s", "reachable": "%s"},\n' \
      "${vnc_port:-null}" "$MEE_VNC_LOCAL_PORT" "$vnc_listener" "$vnc_reach"
    printf '  "sshd_dropin_present": "%s",\n' "$dropin_present"
    printf '  "password_file_present": "%s",\n' "$password_present"
    printf '  "watchdog": "%s"\n' "$(json_escape "$(svc_state_description "$MEE_WATCHDOG_SERVICE")")"
    printf '}\n'
    return 0
  fi

  printf '%s\n' "manus-expose-endpoints status"
  printf '%s\n' "============================================================"
  printf '  relay                : %s\n' "$relay"
  printf '  supervisor           : %s (%s)\n' "$supervisor" "$unit_state"
  printf '  sshd drop-in present : %s (%s)\n' "$dropin_present" "$MEE_SSHD_DROPIN"
  printf '  password file        : %s (%s)\n' "$password_present" "$MEE_PASSWORD_FILE"
  printf '%s\n' "------------------------------------------------------------"
  printf '  local listener :%-6s : %s\n' "$MEE_SSH_LOCAL_PORT" "$ssh_listener"
  printf '  local listener :%-6s : %s\n' "$MEE_VNC_LOCAL_PORT" "$vnc_listener"
  if [ "$supervisor" = "systemd" ] && mee_systemd_available; then
    printf '  %s : %s\n' "$MEE_SSH_SERVICE" "$(svc_state_description "$MEE_SSH_SERVICE")"
    printf '  %s : %s\n' "$MEE_VNC_SERVICE" "$(svc_state_description "$MEE_VNC_SERVICE")"
    printf '  %s : %s\n' "$MEE_WATCHDOG_SERVICE" "$(svc_state_description "$MEE_WATCHDOG_SERVICE")"
  else
    printf '  ssh supervisor pid   : %s\n' "$(pidfile_value "$MEE_SSH_PID_FILE")"
    printf '  vnc supervisor pid   : %s\n' "$(pidfile_value "$MEE_VNC_PID_FILE")"
  fi
  printf '%s\n' "------------------------------------------------------------"
  if [ -n "$ssh_port" ]; then
    printf '  public SSH           : %s:%s -> localhost:%s\n' "$relay" "$ssh_port" "$MEE_SSH_LOCAL_PORT"
    printf '  public SSH reachable : %s\n' "$ssh_reach"
  else
    printf '  public SSH           : not published\n'
  fi
  if [ -n "$vnc_port" ]; then
    printf '  public VNC           : %s:%s -> localhost:%s\n' "$relay" "$vnc_port" "$MEE_VNC_LOCAL_PORT"
    printf '  public VNC reachable : %s\n' "$vnc_reach"
  else
    printf '  public VNC           : not published\n'
  fi
  if [ -z "$ssh_port" ] && [ -z "$vnc_port" ]; then
    printf '%s\n' "------------------------------------------------------------"
    printf '  No endpoint is published. Create one with: %s up\n' "$PROGRAM"
  fi
  printf '%s\n' "============================================================"
  return 0
}

# ---------------------------------------------------------------------------
# Command: down
# ---------------------------------------------------------------------------

cmd_down() {
  if [ "$DRY_RUN" -eq 1 ]; then
    mee_info "dry run: nothing will be changed and root is not required"
  else
    mee_require_root
    take_lock
  fi
  local supervisor
  supervisor=$(mee_state_get SUPERVISOR 2>/dev/null || printf 'systemd')
  CLOSE_RELAY=$(mee_state_get RELAY 2>/dev/null || printf '%s' "$MEE_RELAY")
  CLOSE_SSH_PORT=$(mee_state_get SSH_PORT 2>/dev/null || true)
  CLOSE_VNC_PORT=$(mee_state_get VNC_PORT 2>/dev/null || true)

  mee_info "closing the public endpoints"
  if [ "$DRY_RUN" -eq 1 ]; then
    mee_info "would stop $MEE_WATCHDOG_SERVICE, $MEE_SSH_SERVICE, $MEE_VNC_SERVICE"
    if [ "$PURGE" -eq 1 ]; then
      mee_info "would purge $MEE_SSHD_DROPIN, $MEE_PASSWORD_FILE, the logs and the state"
    fi
    mee_note "dry run complete; nothing was changed"
    return 0
  fi

  if mee_systemd_available; then
    "$MEE_SYSTEMCTL" disable --now "$MEE_WATCHDOG_SERVICE" >/dev/null 2>&1 || true
    "$MEE_SYSTEMCTL" disable --now "$MEE_SSH_SERVICE" >/dev/null 2>&1 || true
    "$MEE_SYSTEMCTL" disable --now "$MEE_VNC_SERVICE" >/dev/null 2>&1 || true
    mee_note "stopped and disabled the skill's systemd units"
  fi
  if [ "${supervisor:-systemd}" != "systemd" ] || ! mee_systemd_available; then
    stop_fallback_supervisor
  fi
  rm -f "$MEE_SSH_PID_FILE" "$MEE_VNC_PID_FILE" 2>/dev/null || true

  if [ "$PURGE" -eq 1 ]; then
    restore_root_password
    rm -f "$MEE_SSHD_DROPIN" 2>/dev/null || true
    mee_note "removed $MEE_SSHD_DROPIN"
    reload_sshd quiet || true
    rm -f "$MEE_PASSWORD_FILE" "$MEE_SSH_LOG" "$MEE_VNC_LOG" "$MEE_WATCHDOG_LOG" 2>/dev/null || true
    if mee_systemd_available; then
      "$MEE_SYSTEMCTL" daemon-reload >/dev/null 2>&1 || true
    fi
    rm -rf "$MEE_RUN_DIR" 2>/dev/null || true
    mee_note "purged the generated password, both logs, the state and the SSH drop-in"
  else
    rm -f "$MEE_SSH_LOG" "$MEE_VNC_LOG" 2>/dev/null || true
    mee_info "kept $MEE_SSHD_DROPIN, $MEE_PASSWORD_FILE and the state; use --purge to remove them"
  fi

  verify_closed
  local rc=$?
  printf '%s\n' "------------------------------------------------------------"
  if [ "$rc" -eq 0 ]; then
    printf '  Endpoints closed and confirmed unreachable.\n'
    printf '  The sandbox-managed VNC server was not touched.\n'
  else
    printf '  Endpoints stopped locally, but a public port still answers.\n'
    printf '  Check for a leftover tunnel process and remove it before assuming\n'
    printf '  the exposure is gone.\n'
  fi
  printf '  Re-open with: %s up\n' "$PROGRAM"
  printf '%s\n' "------------------------------------------------------------"
  return "$rc"
}

# Confirms the exposure is really gone instead of trusting that the stop worked.
verify_closed() {
  local ssh_port vnc_port relay rc=0
  relay=${CLOSE_RELAY:-$MEE_RELAY}
  ssh_port=${CLOSE_SSH_PORT:-}
  vnc_port=${CLOSE_VNC_PORT:-}
  if [ -z "$ssh_port" ] && [ -z "$vnc_port" ]; then
    mee_info "no public port on record, nothing to re-check"
    return 0
  fi
  if [ -n "$ssh_port" ] && mee_probe_endpoint "$relay" "$ssh_port" "SSH-2.0-"; then
    mee_error "public SSH port $relay:$ssh_port STILL answers after shutdown"
    rc=1
  fi
  if [ -n "$vnc_port" ] && mee_probe_endpoint "$relay" "$vnc_port" "RFB "; then
    mee_error "public VNC port $relay:$vnc_port STILL answers after shutdown"
    rc=1
  fi
  [ "$rc" -eq 0 ] && mee_note "confirmed both public ports are closed"
  return "$rc"
}

restore_root_password() {
  local original tmp
  original=$(mee_state_get ORIGINAL_ROOT_HASH 2>/dev/null || true)
  if [ -z "$original" ]; then
    mee_info "no recorded previous root password hash; leaving the root account as it is"
    return 0
  fi
  if [ ! -w "$MEE_SHADOW_FILE" ]; then
    mee_warn "cannot write $MEE_SHADOW_FILE; the root password was left unchanged"
    return 0
  fi
  tmp="$MEE_SHADOW_FILE.mee.$$"
  if ! awk -F: -v h="$original" 'BEGIN{OFS=":"} $1=="root"{$2=h} {print}' \
    "$MEE_SHADOW_FILE" >"$tmp" 2>/dev/null; then
    rm -f "$tmp"
    mee_warn "could not rewrite $MEE_SHADOW_FILE"
    return 0
  fi
  chmod --reference="$MEE_SHADOW_FILE" "$tmp" 2>/dev/null ||
    chmod 640 "$tmp" 2>/dev/null || true
  if cmp -s "$tmp" "$MEE_SHADOW_FILE"; then
    rm -f "$tmp"
    return 0
  fi
  if mv -f "$tmp" "$MEE_SHADOW_FILE"; then
    mee_note "restored the previous root password hash; root password login is back to how it was"
  else
    rm -f "$tmp"
    mee_warn "could not restore the previous root password hash"
  fi
}

# ---------------------------------------------------------------------------
# Command: doctor
# ---------------------------------------------------------------------------

cmd_doctor() {
  local failures=0 description
  printf '%s\n' "manus-expose-endpoints doctor"
  printf '%s\n' "============================================================"

  printf '%s\n' "Environment"
  printf '  root                 : %s\n' "$([ "$(id -u)" -eq 0 ] && printf yes || printf no)"
  if [ "$(mee_supervisor_mode)" = "systemd" ]; then
    printf '  systemd              : yes\n'
  else
    printf '  systemd              : no (fallback supervisor)\n'
  fi
  if [ -x "$MEE_BORE_BIN" ]; then
    printf '  bore binary          : %s\n' "$("$MEE_BORE_BIN" --version 2>/dev/null || printf installed)"
  else
    printf '  bore binary          : missing (%s)\n' "$MEE_BORE_BIN"
  fi
  printf '  relay                : %s\n' "$MEE_RELAY"
  if mee_tcp_connect "$MEE_RELAY" 7835 "$MEE_PROBE_TIMEOUT"; then
    printf '  [ ok ] relay control port %s:7835 reachable\n' "$MEE_RELAY"
  else
    printf '  [FAIL] relay control port %s:7835 unreachable\n' "$MEE_RELAY"
    failures=$((failures + 1))
  fi
  if mee_port_listening "$MEE_SSH_LOCAL_PORT"; then
    printf '  [ ok ] local SSH port %s is listening\n' "$MEE_SSH_LOCAL_PORT"
  else
    printf '  [FAIL] local SSH port %s is not listening\n' "$MEE_SSH_LOCAL_PORT"
    failures=$((failures + 1))
  fi
  if mee_port_listening "$MEE_VNC_LOCAL_PORT"; then
    printf '  [ ok ] local VNC port %s is listening\n' "$MEE_VNC_LOCAL_PORT"
  else
    printf '  [FAIL] local VNC port %s is not listening\n' "$MEE_VNC_LOCAL_PORT"
    failures=$((failures + 1))
  fi
  if [ -f "$MEE_SSHD_DROPIN" ]; then
    printf '  [ ok ] sshd drop-in present (%s)\n' "$MEE_SSHD_DROPIN"
  else
    printf '  [FAIL] sshd drop-in missing (%s)\n' "$MEE_SSHD_DROPIN"
    failures=$((failures + 1))
  fi

  printf '%s\n' "------------------------------------------------------------"
  printf '%s\n' "Endpoints"
  local relay ssh_port vnc_port
  relay=$(mee_state_get RELAY 2>/dev/null || printf '%s' "$MEE_RELAY")
  ssh_port=$(mee_parse_public_port "$MEE_SSH_LOG" 0 2>/dev/null || true)
  vnc_port=$(mee_parse_public_port "$MEE_VNC_LOG" 0 2>/dev/null || true)
  if [ -n "$ssh_port" ] && mee_probe_endpoint "$relay" "$ssh_port" "SSH-2.0-"; then
    printf '  [ ok ] public SSH %s:%s answers an SSH banner\n' "$relay" "$ssh_port"
  elif [ -n "$ssh_port" ]; then
    printf '  [FAIL] public SSH %s:%s does not answer\n' "$relay" "$ssh_port"
    failures=$((failures + 1))
  else
    printf '  [FAIL] no SSH public port found in %s\n' "$MEE_SSH_LOG"
    failures=$((failures + 1))
  fi
  if [ -n "$vnc_port" ] && mee_probe_endpoint "$relay" "$vnc_port" "RFB "; then
    printf '  [ ok ] public VNC %s:%s answers an RFB banner\n' "$relay" "$vnc_port"
  elif [ -n "$vnc_port" ]; then
    printf '  [FAIL] public VNC %s:%s does not answer\n' "$relay" "$vnc_port"
    failures=$((failures + 1))
  else
    printf '  [FAIL] no VNC public port found in %s\n' "$MEE_VNC_LOG"
    failures=$((failures + 1))
  fi

  printf '%s\n' "------------------------------------------------------------"
  printf '%s\n' "Last tunnel log lines"
  if [ -r "$MEE_SSH_LOG" ]; then
    tail -n 5 -- "$MEE_SSH_LOG" | sed 's/^/  ssh| /'
  else
    printf '  ssh| (no log)\n'
  fi
  if [ -r "$MEE_VNC_LOG" ]; then
    tail -n 5 -- "$MEE_VNC_LOG" | sed 's/^/  vnc| /'
  else
    printf '  vnc| (no log)\n'
  fi
  if [ -r "$MEE_WATCHDOG_LOG" ]; then
    tail -n 5 -- "$MEE_WATCHDOG_LOG" | sed 's/^/  dog| /'
  fi

  printf '%s\n' "------------------------------------------------------------"
  if [ "$failures" -eq 0 ]; then
    printf '  Result: no problems detected.\n'
    return 0
  fi
  printf '  Result: %s check(s) failed. Most likely causes:\n' "$failures"
  printf '    - no outbound internet access, so the relay cannot be reached\n'
  printf '    - the local service (sshd / VNC) is not running, so there is nothing to forward\n'
  printf '    - a conflicting sshd drop-in wins over this skill (see the grep output of "up")\n'
  printf '    - the relay dropped the tunnel: run "%s up" to refresh it\n' "$PROGRAM"
  return 0
}

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

main() {
  parse_args "$@"
  case $COMMAND in
    up) cmd_up ;;
    status) cmd_status ;;
    down) cmd_down ;;
    doctor) cmd_doctor ;;
    *) usage_error "unknown command: $COMMAND" ;;
  esac
}

main "$@"
