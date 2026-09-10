---
name: manus-expose-endpoints
description: Set up temporary public SSH and VNC endpoints for the current Manus Linux sandbox by forwarding local ports 22 and 5900 through bore.pub. Use when the user explicitly requests public SSH access, public VNC access, remote sandbox access, or an exposed SSH/VNC tunnel.
---

# Manus Public SSH and VNC Endpoint

Use this skill only for a user-requested, temporary endpoint in the current disposable Manus sandbox. It exposes SSH and VNC services to the public internet. SSH enables password authentication for the `root` account; VNC authentication is determined by the existing Manus VNC server. Do not use this skill for production systems or sensitive data.

## Workflow

1. Confirm that the current environment is the intended disposable Manus sandbox and that the user explicitly requested public SSH/VNC access.
2. Run the bundled script as root:

   ```bash
   sudo bash /home/ubuntu/skills/manus-expose-endpoints/scripts/setup-public-ssh.sh
   ```

   If the environment does not use `/home/ubuntu`, locate this skill's directory first and use its absolute path.
3. Confirm that local SSH port `22` and local VNC port `5900` are listening before accepting the setup result.
4. Read the script output and report both endpoint blocks exactly as printed. Report the SSH hostname, port, username, password, and command. Report the VNC hostname, port, local port, and the printed VNC authentication status. Do not invent VNC credentials: the RFB protocol does not use a username, and the script reports whether the existing server has authentication configured.
5. Treat the SSH password and any VNC password as sensitive. Never put credentials in URLs, logs, README files, repositories, or unrelated summaries.
6. If setup fails, retry the script once. On the second failure, report the error output and both tunnel log paths (`/tmp/public-ssh-tunnel.log` and `/tmp/public-vnc-tunnel.log`) without inventing connection details.
7. Leave both endpoints active until the user explicitly asks to close them. The script installs and starts `public-ssh-bore.service` and `public-vnc-bore.service`; both supervise `bore` with `Restart=always`.
8. If the user reports a disconnection, inspect both services and both logs. A client disconnect is not evidence that the service stopped.

## Endpoint mapping

| Service | Local sandbox port | Public relay | Supervisor | Log |
|---|---:|---|---|---|
| SSH | `22` | `bore.pub:<assigned-port>` | `public-ssh-bore.service` | `/tmp/public-ssh-tunnel.log` |
| VNC | `5900` | `bore.pub:<assigned-port>` | `public-vnc-bore.service` | `/tmp/public-vnc-tunnel.log` |
| Watchdog | n/a | n/a | `public-ssh-watchdog.service` | `/tmp/public-ssh-watchdog.log` |

The two public ports are independently assigned by `bore.pub` and can change when the tunnels are refreshed or reconnect.

## Keep-alive behavior

The tunnels must be managed by their systemd services, not only by `nohup` or shell background jobs. The SSH service starts `bore local 22 --to bore.pub`; the VNC service starts `bore local 5900 --to bore.pub`. Both restart after relay or client failures.

The setup also installs `public-ssh-watchdog.service`, which checks both named tunnel units every 10 seconds. It validates each unit's `MainPID` and command line before taking any action. It never sends signals directly to a recorded PID, `sshd`, an SSH shell, `supervisord`, or the Manus-managed VNC process. The systemd units remain the lifecycle owners.

The watchdog uses `SIGTERM` for its own shutdown and has `TimeoutStopSec=10`, `KillMode=control-group`, and `Restart=always`. Tunnel units also use `Restart=always`, `RestartSec=2`, and `KillMode=control-group`. These settings provide graceful service shutdown followed by systemd escalation if a tunnel does not exit. A custom application signal such as `SIGUSR1` must not be sent to `bore`: user-defined signals are application-specific and can terminate a process if it has no handler.

The setup script enables both services so they also restart after a systemd restart within the same sandbox. There is no user-configurable lease duration in `bore.pub`; the practical lifetime remains bounded by the current sandbox session and relay availability. A sandbox shutdown, reset, or replacement still terminates the endpoints.

The PID files `/tmp/public-ssh-tunnel.pid` and `/tmp/public-vnc-tunnel.pid` are diagnostic only. Systemd is the lifecycle owner; never kill an arbitrary process using a recorded PID alone.

## Authentication behavior

The script generates or reuses a temporary root password in `/tmp/public-ssh-password.txt` and applies it to the sandbox's SSH root account. Report the exact SSH password printed by the script.

The existing Manus sandbox VNC server owns VNC authentication. The setup script checks the running `x11vnc` command for `-rfbauth` or `-passwd` and prints its status. Do not claim that the SSH password works for VNC, and do not claim that VNC is password-protected unless the script explicitly reports configured authentication. VNC's RFB protocol does not require a username.

## What the setup script does

- Installs `openssh-server` and required utilities when needed.
- Installs the `bore` client from the upstream GitHub release for `x86_64` or `aarch64` when absent.
- Adds a dedicated SSH configuration drop-in enabling root login and password authentication, then validates the configuration.
- Generates a random root password once and stores it with mode `600` at `/tmp/public-ssh-password.txt`.
- Starts or reloads `sshd` on local port `22`.
- Verifies that a VNC server is listening on local port `5900`.
- Creates separate systemd units for the SSH and VNC tunnels.
- Starts both supervised tunnels and waits for both assigned public ports.
- Prints SSH credentials and connection details plus VNC endpoint details and authentication status.

## Monitoring

Use these commands when diagnosing an active endpoint:

```bash
sudo systemctl status public-ssh-bore.service public-vnc-bore.service public-ssh-watchdog.service --no-pager
sudo tail -n 100 /tmp/public-ssh-tunnel.log
sudo tail -n 100 /tmp/public-vnc-tunnel.log
sudo tail -n 100 /tmp/public-ssh-watchdog.log
sudo ss -ltn '( sport = :22 or sport = :5900 )'
```

When a tunnel is reported as disconnected, distinguish a client disconnect from service failure. First inspect the three systemd units and logs. If the tunnel unit remains active, the client, relay, NAT, or external network may have dropped the connection. If the unit restarted, use the watchdog and tunnel timestamps to identify the failure window. If the sandbox endpoint itself becomes unreachable, this watchdog cannot help: provider suspension, expiration, replacement, and external gateway timeouts occur outside the guest and terminate the watchdog too.

If a relay reconnects and assigns a new port, run the setup script again and report the newly printed SSH and VNC connection blocks.

## Stop the endpoints

When the user asks to close the endpoints, stop only the skill-owned services and remove their PID files:

```bash
sudo systemctl disable --now public-ssh-watchdog.service public-ssh-bore.service public-vnc-bore.service 2>/dev/null || true
sudo rm -f /tmp/public-ssh-tunnel.pid /tmp/public-vnc-tunnel.pid
```

Do not stop the Manus-managed VNC server itself. The local SSH daemon and its configuration may remain available for the current sandbox session.

## Operational cautions

- `bore.pub` is a best-effort third-party relay; availability and persistence are not guaranteed.
- Both endpoints are internet-facing. Never expose private keys, cloud credentials, API tokens, session cookies, or sensitive files through them.
- VNC may be unauthenticated if the existing Manus VNC server was started without VNC password options. Treat the endpoint as public unless the setup output explicitly reports configured VNC authentication.
- Do not claim that either endpoint is secure, permanent, or reachable until the script reports its public port.
- Do not change the printed hosts, ports, usernames, passwords, or VNC authentication status when relaying connection details.
- The endpoints remain active until the user asks to close them, but platform shutdowns can still terminate the sandbox and both tunnels.
- The watchdog is intentionally narrow. Do not expand it to monitor or kill `sshd`, `systemd`, `supervisord`, the interactive SSH shell, or the Manus-managed VNC server.
- Do not add broad `pkill`, `kill -9`, `kill -- -1`, or `pgrep -f` cleanup to this skill. Use named systemd units and let systemd own signal escalation.
- Do not interpret `Restart=always` as protection against provider-level shutdown or relay-wide failure. It only restarts the local tunnel process while the guest remains available.
