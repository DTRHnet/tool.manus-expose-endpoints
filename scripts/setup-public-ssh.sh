#!/usr/bin/env bash
set -euo pipefail

SSH_LOG_FILE="/tmp/public-ssh-tunnel.log"
SSH_PID_FILE="/tmp/public-ssh-tunnel.pid"
SSH_SERVICE_NAME="public-ssh-bore.service"
SSH_SERVICE_FILE="/etc/systemd/system/${SSH_SERVICE_NAME}"
VNC_LOG_FILE="/tmp/public-vnc-tunnel.log"
VNC_PID_FILE="/tmp/public-vnc-tunnel.pid"
VNC_SERVICE_NAME="public-vnc-bore.service"
VNC_SERVICE_FILE="/etc/systemd/system/${VNC_SERVICE_NAME}"
PASSWORD_FILE="/tmp/public-ssh-password.txt"
BORE_BIN="/usr/local/bin/bore"
MAX_WAIT=30

WATCHDOG_SERVICE_NAME="public-ssh-watchdog.service"
WATCHDOG_SERVICE_FILE="/etc/systemd/system/${WATCHDOG_SERVICE_NAME}"
WATCHDOG_BIN="/usr/local/bin/public-ssh-watchdog"
WATCHDOG_LOG_FILE="/tmp/public-ssh-watchdog.log"

if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: run this script as root (for example: sudo bash $0)" >&2
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive
echo "=== Manus Public SSH and VNC Endpoint Setup ==="

if ! command -v sshd >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1 || ! command -v openssl >/dev/null 2>&1; then
  echo "[*] Installing required packages..."
  apt-get update -qq
  apt-get install -y -qq openssh-server curl ca-certificates openssl tar >/dev/null
fi

if [ ! -x "$BORE_BIN" ]; then
  echo "[*] Installing bore (TCP tunnel)..."
  case "$(uname -m)" in
    x86_64) BORE_ARCH="x86_64-unknown-linux-musl" ;;
    aarch64) BORE_ARCH="aarch64-unknown-linux-musl" ;;
    *) echo "ERROR: unsupported architecture $(uname -m)" >&2; exit 1 ;;
  esac
  BORE_VERSION="$(curl -fsSL https://api.github.com/repos/ekzhang/bore/releases/latest | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1 || true)"
  [ -n "$BORE_VERSION" ] || BORE_VERSION="v0.5.2"
  TMP_TAR="$(mktemp /tmp/bore.XXXXXX.tar.gz)"
  trap 'rm -f "$TMP_TAR"' EXIT
  curl -fsSL -o "$TMP_TAR" "https://github.com/ekzhang/bore/releases/download/${BORE_VERSION}/bore-${BORE_VERSION}-${BORE_ARCH}.tar.gz"
  tar -xzf "$TMP_TAR" -C /usr/local/bin bore
  chmod 755 "$BORE_BIN"
  rm -f "$TMP_TAR"
  trap - EXIT
  echo "[*] bore ${BORE_VERSION} installed"
fi

SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
if [ ! -x "$WATCHDOG_BIN" ] || [ "$SCRIPT_DIR/public-ssh-watchdog.sh" -nt "$WATCHDOG_BIN" ]; then
  install -m 0755 "$SCRIPT_DIR/public-ssh-watchdog.sh" "$WATCHDOG_BIN"
fi

SSHD_DROPIN_DIR="/etc/ssh/sshd_config.d"
SSHD_DROPIN="$SSHD_DROPIN_DIR/99-manus-expose-endpoints.conf"
mkdir -p "$SSHD_DROPIN_DIR"
cat > "$SSHD_DROPIN" <<'EOF'
# Temporary public SSH endpoint; remove this file when no longer needed.
PermitRootLogin yes
PasswordAuthentication yes
PubkeyAuthentication yes
EOF
chmod 644 "$SSHD_DROPIN"
mkdir -p /run/sshd
chmod 755 /run/sshd
sshd -t

if [ ! -s "$PASSWORD_FILE" ]; then
  PASSWORD="$(openssl rand -hex 24)"
  PASSWORD="${PASSWORD:0:24}"
  [ "${#PASSWORD}" -ge 20 ] || { echo "ERROR: failed to generate password" >&2; exit 1; }
  printf '%s\n' "$PASSWORD" > "$PASSWORD_FILE"
  chmod 600 "$PASSWORD_FILE"
  printf 'root:%s\n' "$PASSWORD" | chpasswd
  echo "[*] Generated new root password"
else
  PASSWORD="$(cat "$PASSWORD_FILE")"
  chmod 600 "$PASSWORD_FILE"
  echo "[*] Reusing existing root password"
fi

if systemctl is-active --quiet ssh.socket 2>/dev/null; then
  echo "[*] Starting socket-activated ssh.service..."
  systemctl restart ssh.service
elif ! pgrep -x sshd >/dev/null 2>&1; then
  echo "[*] Starting sshd..."
  /usr/sbin/sshd
else
  echo "[*] Reloading sshd configuration..."
  pkill -HUP -x sshd 2>/dev/null || true
fi
sleep 1
pgrep -x sshd >/dev/null 2>&1 || { echo "ERROR: sshd failed to start" >&2; exit 1; }
echo "[*] sshd is running on port 22"

if ! ss -ltn '( sport = :5900 )' 2>/dev/null | grep -q ':5900'; then
  echo "ERROR: no VNC server is listening on local port 5900" >&2
  exit 1
fi
echo "[*] VNC server is listening on port 5900"

# The Manus sandbox's existing x11vnc process owns VNC authentication. Do not
# claim a password unless the running server was explicitly configured with one.
VNC_AUTH="none"
if ps -eo args= | grep -E '[x]11vnc.*(-rfbauth|-passwd)' >/dev/null 2>&1; then
  VNC_AUTH="configured by the existing Manus VNC server; use that server's credential"
fi

for SERVICE_NAME in "$SSH_SERVICE_NAME" "$VNC_SERVICE_NAME" "$WATCHDOG_SERVICE_NAME"; do
  if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
    echo "[*] Stopping previous supervised tunnel ($SERVICE_NAME)..."
    systemctl stop "$SERVICE_NAME"
  fi
done
rm -f "$SSH_PID_FILE" "$VNC_PID_FILE" "$SSH_LOG_FILE" "$VNC_LOG_FILE"

cat > "$SSH_SERVICE_FILE" <<EOF
[Unit]
Description=Temporary Manus public SSH bore tunnel
After=network-online.target ssh.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=$BORE_BIN local 22 --to bore.pub
Restart=always
RestartSec=2
KillMode=control-group
StandardOutput=append:$SSH_LOG_FILE
StandardError=append:$SSH_LOG_FILE

[Install]
WantedBy=multi-user.target
EOF

cat > "$VNC_SERVICE_FILE" <<EOF
[Unit]
Description=Temporary Manus public VNC bore tunnel
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=$BORE_BIN local 5900 --to bore.pub
Restart=always
RestartSec=2
KillMode=control-group
StandardOutput=append:$VNC_LOG_FILE
StandardError=append:$VNC_LOG_FILE

[Install]
WantedBy=multi-user.target
EOF
cat > "$WATCHDOG_SERVICE_FILE" <<EOF
[Unit]
Description=Watch public SSH and VNC bore tunnel services
After=$SSH_SERVICE_NAME $VNC_SERVICE_NAME

[Service]
Type=simple
ExecStart=$WATCHDOG_BIN
Restart=always
RestartSec=2
KillSignal=SIGTERM
TimeoutStopSec=10
KillMode=control-group
Environment=WATCHDOG_INTERVAL=10 WATCHDOG_STOP_TIMEOUT=10 WATCHDOG_LOG_FILE=$WATCHDOG_LOG_FILE
StandardOutput=append:$WATCHDOG_LOG_FILE
StandardError=append:$WATCHDOG_LOG_FILE

[Install]
WantedBy=multi-user.target
EOF
chmod 644 "$SSH_SERVICE_FILE" "$VNC_SERVICE_FILE" "$WATCHDOG_SERVICE_FILE"
systemctl daemon-reload
systemctl enable "$SSH_SERVICE_NAME" "$VNC_SERVICE_NAME" "$WATCHDOG_SERVICE_NAME" >/dev/null

echo "[*] Starting supervised public SSH tunnel via bore.pub..."
systemctl start "$SSH_SERVICE_NAME"
echo "[*] Starting supervised public VNC tunnel via bore.pub..."
systemctl start "$VNC_SERVICE_NAME"
echo "[*] Starting public endpoint watchdog..."
systemctl start "$WATCHDOG_SERVICE_NAME"

SSH_PID="$(systemctl show -p MainPID --value "$SSH_SERVICE_NAME")"
VNC_PID="$(systemctl show -p MainPID --value "$VNC_SERVICE_NAME")"
printf '%s\n' "$SSH_PID" > "$SSH_PID_FILE"
printf '%s\n' "$VNC_PID" > "$VNC_PID_FILE"
chmod 600 "$SSH_PID_FILE" "$VNC_PID_FILE"
echo "[*] SSH supervisor started (service $SSH_SERVICE_NAME, PID $SSH_PID)"
echo "[*] VNC supervisor started (service $VNC_SERVICE_NAME, PID $VNC_PID)"
echo "[*] Watchdog started (service $WATCHDOG_SERVICE_NAME, log $WATCHDOG_LOG_FILE)"

echo "[*] Waiting for public SSH and VNC endpoints (up to ${MAX_WAIT}s)..."
SSH_PORT=""
VNC_PORT=""
for _ in $(seq 1 "$MAX_WAIT"); do
  if [ -f "$SSH_LOG_FILE" ]; then
    LINE="$(grep -oE 'bore\.pub:[0-9]+' "$SSH_LOG_FILE" 2>/dev/null | tail -1 || true)"
    [ -n "$LINE" ] && SSH_PORT="${LINE##*:}"
  fi
  if [ -f "$VNC_LOG_FILE" ]; then
    LINE="$(grep -oE 'bore\.pub:[0-9]+' "$VNC_LOG_FILE" 2>/dev/null | tail -1 || true)"
    [ -n "$LINE" ] && VNC_PORT="${LINE##*:}"
  fi
  if [ -n "$SSH_PORT" ] && [ -n "$VNC_PORT" ]; then
    break
  fi
  if ! systemctl is-active --quiet "$SSH_SERVICE_NAME" || ! systemctl is-active --quiet "$VNC_SERVICE_NAME"; then
    echo "ERROR: a supervised tunnel service stopped unexpectedly" >&2
    echo "----- SSH tunnel log -----" >&2
    cat "$SSH_LOG_FILE" 2>/dev/null || echo "(empty)" >&2
    echo "----- VNC tunnel log -----" >&2
    cat "$VNC_LOG_FILE" 2>/dev/null || echo "(empty)" >&2
    exit 1
  fi
  sleep 1
done

if [ -z "$SSH_PORT" ] || [ -z "$VNC_PORT" ]; then
  echo "ERROR: could not detect both public ports after ${MAX_WAIT}s." >&2
  echo "----- SSH tunnel log -----" >&2
  cat "$SSH_LOG_FILE" 2>/dev/null || echo "(empty)" >&2
  echo "----- VNC tunnel log -----" >&2
  cat "$VNC_LOG_FILE" 2>/dev/null || echo "(empty)" >&2
  exit 1
fi

echo
echo "============================================================"
echo "  MANUS PUBLIC SSH AND VNC ENDPOINTS READY"
echo "============================================================"
echo "  SSH hostname       : bore.pub"
echo "  SSH port            : $SSH_PORT"
echo "  SSH username        : root"
echo "  SSH password        : $PASSWORD"
echo "  SSH command         : ssh -p $SSH_PORT root@bore.pub"
echo
echo "  VNC hostname        : bore.pub"
echo "  VNC port            : $VNC_PORT"
echo "  VNC local port      : 5900"
echo "  VNC authentication  : $VNC_AUTH"
echo "  VNC username        : not used by the RFB protocol"
echo "============================================================"
echo "SSH supervisor: $SSH_SERVICE_NAME (Restart=always; log: $SSH_LOG_FILE)"
echo "VNC supervisor: $VNC_SERVICE_NAME (Restart=always; log: $VNC_LOG_FILE)"
echo "Endpoint watchdog: $WATCHDOG_SERVICE_NAME (TERM; 10s stop timeout; log: $WATCHDOG_LOG_FILE)"
echo "SSH password saved at: $PASSWORD_FILE"
echo "============================================================"
