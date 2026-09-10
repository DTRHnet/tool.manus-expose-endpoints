# Manus Public SSH and VNC Endpoint

**Maintainer credit:** `admin@dtrh.net`

<p align="center">
  <img src="main.png" alt="Main" style="border: 2px solid #30363d; border-radius: 8px; max-width: 100%;">
</p>

<br>

<p align="center">
  <img src="make.png" alt="Main" style="border: 2px solid #30363d; border-radius: 8px; max-width: 100%;">
  <b><i>Compiling 'lshw' using build tools</i></b>
</p>

<br>

<p align="center">
  <img src="use-after-credits.png" alt="Main" style="border: 2px solid #30363d; border-radius: 8px; max-width: 100%;">
  <b><i>Credits are exhausted, yet the session persists</i></br>
</p>


## Purpose

This skill creates temporary public endpoints for the current disposable Manus Linux sandbox. It forwards the sandbox's local SSH service on port `22` and its existing VNC service on port `5900` through the `bore.pub` TCP relay.

The skill is intended for explicitly requested, short-lived remote access to the current sandbox. It is not a production remote-access service, a permanent host, a managed cloud VM, or a substitute for a persistent VPS. The endpoint exists only while the sandbox, its local services, the relay, and the relevant network paths remain available.

> **Security warning:** The endpoints are internet-facing. The SSH endpoint enables root authentication, and VNC may be unauthenticated. Never use this setup with private keys, cloud credentials, API tokens, session cookies, personal data, or other sensitive material unless the exposure is intentional and controlled.

## Workflow

Running the setup script performs the following sequence:

1. Installs prerequisites and the `bore` client when needed.
2. Configures and starts the local SSH daemon on port `22`.
3. Verifies that the Manus-managed VNC server is listening on port `5900`.
4. Starts one supervised `bore` client for SSH and one for VNC.
5. Requests independent public TCP ports from `bore.pub`.
6. Starts a systemd watchdog for the two tunnel units.
7. Prints the current SSH and VNC connection blocks.

The public ports are assigned dynamically. They are not predictable from the task ID, local port, or previous setup run. A refresh or relay reconnect can produce different ports, so always use the most recent successful output.

## Architecture

```text
SSH client                         VNC client
    |                                  |
    | bore.pub:<SSH-port>              | bore.pub:<VNC-port>
    v                                  v
+------------------- bore.pub TCP relay -------------------+
                             ^                              ^
                             | outbound relay connections  |
                    +--------+------------------------------+
                    |       Current Manus sandbox           |
                    |                                        |
                    | public-ssh-bore.service                |
                    |   bore local 22 --to bore.pub          |
                    |        |                               |
                    |       sshd :22                         |
                    |                                        |
                    | public-vnc-bore.service                |
                    |   bore local 5900 --to bore.pub        |
                    |        |                               |
                    |       x11vnc :5900                     |
                    +----------------------------------------+
```

The client-facing connection is not a direct inbound connection to the sandbox. Each local `bore` process creates an outbound connection to the relay. The relay then maps a public TCP port to that process.

The local service, the relay, the external network path, and the Manus control plane are separate failure domains. A healthy local listener does not prove that the public endpoint is reachable. A failed client connection does not necessarily mean that the persistent relay tunnel is down.

## Environment and ownership

| Component | Value or responsibility |
|---|---|
| Operating system | Current Ubuntu Manus sandbox |
| Default administrative method | `sudo` |
| Local SSH listener | TCP `22`, normally provided by socket-activated `sshd` |
| Local VNC listener | TCP `5900`, normally provided by Manus-managed `x11vnc` |
| Public relay | `bore.pub` |
| SSH tunnel unit | `public-ssh-bore.service` |
| VNC tunnel unit | `public-vnc-bore.service` |
| Watchdog unit | `public-ssh-watchdog.service` |
| SSH tunnel log | `/tmp/public-ssh-tunnel.log` |
| VNC tunnel log | `/tmp/public-vnc-tunnel.log` |
| Watchdog log | `/tmp/public-ssh-watchdog.log` |
| Setup script | `/home/ubuntu/skills/manus-expose-endpoints/scripts/setup-public-ssh.sh` |
| Watchdog executable | `/usr/local/bin/public-ssh-watchdog` |
| Temporary SSH password file | `/tmp/public-ssh-password.txt` |

Systemd owns the tunnel processes. Diagnostic PID files, when present, are not authoritative process identities and must not be used for arbitrary process killing.

## Invocation

The usual Manus invocation is:

```text
/manus-expose-endpoints
```

The underlying setup command is:

```bash
sudo bash /home/ubuntu/skills/manus-expose-endpoints/scripts/setup-public-ssh.sh
```

The script must be run in the intended disposable Manus sandbox. It does not connect to the user's laptop, another server, another project, or a persistent virtual machine.

## Connection output

A successful run prints a block with this structure:

```text
============================================================
  MANUS PUBLIC SSH AND VNC ENDPOINTS READY
============================================================
  SSH hostname       : bore.pub
  SSH port            : <SSH-port>
  SSH username        : root
  SSH password        : <temporary-password>
  SSH command         : ssh -p <SSH-port> root@bore.pub
  VNC hostname        : bore.pub
  VNC port            : <VNC-port>
  VNC local port      : 5900
  VNC authentication  : <status>
  VNC username        : not used by the RFB protocol
============================================================
```

The exact hostname, ports, password, command, and VNC authentication status must be taken from the current successful run. Do not reuse connection details from an earlier run.

The SSH password is sensitive. It must not be placed in a URL, README, repository, issue, public comment, or unrelated log. The VNC protocol does not use a username. Do not assume that the SSH password is valid for VNC.

## SSH access

Use the command printed by the setup script:

```bash
ssh -p <SSH-port> root@bore.pub
```

For a connection that sends client-side keepalives:

```bash
ssh -p <SSH-port> \
  -o ServerAliveInterval=30 \
  -o ServerAliveCountMax=6 \
  -o TCPKeepAlive=yes \
  root@bore.pub
```

Client-side keepalives can help with idle NAT or gateway behavior. They cannot prevent a relay outage, a sandbox suspension, or a provider-level network removal.

## VNC access

Configure a VNC client with:

```text
Host: bore.pub
Port: <VNC-port>
```

The setup script examines the running VNC command for authentication options such as `-rfbauth` or `-passwd`. If it reports `none`, treat the endpoint as unauthenticated and publicly accessible. Do not expose an unauthenticated VNC endpoint containing sensitive desktop content.

VNC authentication is controlled by the existing Manus-managed VNC server. This skill does not silently change that server's authentication configuration.

## Configure server-side SSH keepalives

Server-side keepalives can help preserve idle SSH paths and allow the server to detect a dead client. They do not make the sandbox persistent and do not repair a dropped `bore.pub` relay.

As `root`, create a dedicated SSH configuration drop-in:

```bash
sudo install -d -m 755 /etc/ssh/sshd_config.d
sudo tee /etc/ssh/sshd_config.d/99-manus-ssh-keepalive.conf >/dev/null <<'EOF'
TCPKeepAlive yes
ClientAliveInterval 30
ClientAliveCountMax 6
EOF
```

The values mean that `sshd` sends an application-level keepalive every 30 seconds and permits six unanswered intervals, approximately three minutes, before declaring the connection dead. Adjust these values only when the risk and operational need are understood. A longer timeout can leave dead sessions registered for longer and does not help if the route is completely unavailable.

Validate the configuration before applying it:

```bash
sudo sshd -t
```

If validation succeeds, reload SSH without intentionally terminating existing sessions:

```bash
sudo systemctl reload ssh.service 2>/dev/null || \
  sudo systemctl reload ssh.socket
```

Inspect effective values when the daemon environment permits it:

```bash
sudo sshd -T | grep -Ei 'tcpkeepalive|clientaliveinterval|clientalivecountmax'
```

If `sshd -T` fails because the sandbox lacks `/run/sshd` or host-key access, do not infer that the configuration is invalid. Use `sudo sshd -t` for syntax validation and inspect the included configuration files. The investigation that accompanies this skill could not prove the final effective `sshd` configuration for precisely this reason.

Server-side keepalives and client-side keepalives are complementary. Configure both when an idle network path is suspected:

```bash
ssh -p <SSH-port> \
  -o ServerAliveInterval=30 \
  -o ServerAliveCountMax=6 \
  root@bore.pub
```


## Preserve work with tmux after a connection drop

An SSH connection and the processes started inside it are different concerns. Keepalives help the connection. `tmux` is a terminal multiplexer that keeps a shell and its child processes in a detached session when the SSH client disappears.

Install `tmux` if needed:

```bash
sudo apt-get update
sudo apt-get install -y tmux
```

Start a named session:

```bash
tmux new -s work
```

Run long-running commands inside the session. Detach without stopping them by pressing `Ctrl-b`, then `d`.

After reconnecting through SSH, list sessions:

```bash
tmux ls
```

Reattach to the previous session:

```bash
tmux attach -t work
```

Create separate sessions for unrelated work:

```bash
tmux new -s server
tmux new -s logs
```

The leading space before the second command should be omitted when typing it; it is shown only to keep the example visually aligned.

Useful `tmux` commands include:

```bash
tmux new -s NAME       # create a named session
tmux ls                # list sessions
tmux attach -t NAME    # reattach to a session
tmux kill-session -t NAME  # intentionally stop a session
```

`tmux` protects against an ordinary SSH client disconnect, a laptop sleep, and many network interruptions. It does not protect against a sandbox shutdown, suspension, reset, replacement, provider-level termination, memory enforcement, or a process being explicitly killed. It also does not preserve work if the process itself exits or if the shell command was not started inside the `tmux` session.

For unattended services, use a service supervisor rather than relying only on `tmux`. The tunnel services in this skill use systemd for precisely that reason. `tmux` is appropriate for interactive shells, administrative work, logs, and commands that should remain attached to a recoverable terminal.

## Tunnel supervision

The setup creates two independent systemd services:

```text
public-ssh-bore.service
  ExecStart=/usr/local/bin/bore local 22 --to bore.pub
  Restart=always

public-vnc-bore.service
  ExecStart=/usr/local/bin/bore local 5900 --to bore.pub
  Restart=always
```

The systemd units are the lifecycle owners. If a `bore` process exits, systemd attempts to restart it. A restarted `bore` client may receive a new public port, so the latest log entry and setup output are authoritative.

The watchdog is intended to check the named SSH and VNC tunnel units periodically. It validates the systemd `MainPID` and command line, and asks systemd to restart a named unit only when that unit is inactive. It does not kill recorded PIDs, `sshd`, SSH sessions, Supervisor, or the Manus-managed VNC process.

The watchdog cannot protect against a stopped or replaced sandbox. It also cannot make a third-party relay available. If the watchdog fails, the two tunnel units remain the primary local supervision mechanism and should be checked independently.

## Manus sandbox lifecycle and disconnect limitations

The attached investigation found several independent layers that can stop processes or terminate connectivity. The guest-side service supervisor is Supervisor. It manages the Manus runtime stack and applies graceful-stop deadlines. The principal runtime service has a 40-second stop window; many other managed services have 10-second windows. If a process does not exit within its deadline, Supervisor can kill its process group.

The sandbox startup and monitoring scripts contain separate health checks. They run approximately every 10 seconds and can restart unhealthy runtime services. Some recovery paths wait for a port to be released and may force-kill processes holding that port. These mechanisms are part of the Manus runtime and are outside this skill's tunnel ownership.

The SSH daemon is socket-activated. The SSH socket can remain listening while `ssh.service` is inactive until a connection triggers it. This is normal and does not by itself indicate an SSH failure.

The investigation did not find a visible shell `TMOUT`, `autologout`, PAM idle-timeout module, or configured `systemd-logind` idle action. The base SSH configuration left `ClientAliveInterval` and `ClientAliveCountMax` commented. Therefore, a fixed disconnect is not explained by the visible guest SSH configuration alone.

The practical diagnosis depends on the symptom pattern:

| Symptom | More likely controller | Interpretation |
|---|---|---|
| Only an idle SSH connection drops while the sandbox remains reachable | External gateway/NAT, client network, or an unobserved effective SSH policy | Keepalives and `tmux` may help |
| The interactive shell exits but port 22 remains reachable | Shell, PAM, logind, forced command, or session wrapper | Inspect session configuration and use `tmux` |
| All SSH sessions drop together and port 22 becomes unreachable | Sandbox suspension, expiration, termination, reset, replacement, or gateway removal | No guest-side keepalive can prevent this |
| SSH drops near a runtime restart while the host remains reachable | Process-group or service restart affecting the session hierarchy | Correlate service and session timestamps |
| SSH drops during severe memory pressure | `earlyoom`, cgroup enforcement, or host resource controls | Inspect memory counters and logs |

The provider's exact expiration or idle policy is not exposed through the guest filesystem. An external observer is required to distinguish a guest SSH timeout from a gateway timeout or provider-level teardown when guest logs stop abruptly.

## Service and listener diagnostics

Check the local listeners:

```bash
sudo ss -ltn '( sport = :22 or sport = :5900 )'
```

Check tunnel services:

```bash
sudo systemctl status \
  public-ssh-bore.service \
  public-vnc-bore.service \
  public-ssh-watchdog.service \
  --no-pager
```

Check concise states:

```bash
sudo systemctl is-active \
  public-ssh-bore.service \
  public-vnc-bore.service \
  public-ssh-watchdog.service
```

Inspect service process identity and start time:

```bash
sudo systemctl show \
  -p ActiveState,SubState,MainPID,ExecMainStartTimestamp \
  public-ssh-bore.service \
  public-vnc-bore.service
```

Read tunnel logs:

```bash
sudo tail -n 100 /tmp/public-ssh-tunnel.log
sudo tail -n 100 /tmp/public-vnc-tunnel.log
sudo tail -n 100 /tmp/public-ssh-watchdog.log
```

Follow a tunnel live:

```bash
sudo journalctl -fu public-ssh-bore.service
```

A healthy relay connection normally includes:

```text
connected to server remote_port=<port>
listening at bore.pub:<port>
```

A line such as `new connection` describes an individual proxied client connection. A later `connection exited with error err=Connection reset by peer` usually describes that client connection being reset; it is not by itself proof that the persistent relay connection dropped.

A relay drop is more strongly indicated by a control-connection error, process exit, systemd restart, or a subsequent `connected to server` line with a new `remote_port`.

## Distinguishing failure types

| Observation | Most likely explanation | Next action |
|---|---|---|
| Local port 22 or 5900 is not listening | Local SSH/VNC service failure | Inspect the listener-owning service and Manus runtime |
| Tunnel unit is inactive and bore log shows process exit | Local tunnel or relay connection failure | Inspect systemd status and restart behavior |
| Tunnel unit is active, logs are stable, external TCP check fails | Relay, gateway, stale port, or external network path | Test from another network and confirm the latest port |
| Log shows `new connection` then `connection reset by peer` | One client session closed or was reset | Diagnose that client/session, not necessarily the relay |
| New `remote_port` appears | Relay reallocated the public port | Use the newest port immediately |
| SSH client drops but port 22 remains reachable | Idle NAT/gateway, client network, or SSH session issue | Use client/server keepalives and `tmux` |
| All sessions disappear and port 22 becomes unreachable | Sandbox suspension, reset, shutdown, or gateway removal | Wait for sandbox availability and rerun setup |
| VNC connects without a password | Existing VNC server is unauthenticated | Treat the endpoint as public and close it when finished |
| Watchdog repeatedly restarts or fails | Watchdog implementation/configuration problem | Inspect its journal and rely on the tunnel units directly |

Test public reachability from a machine outside the sandbox:

```bash
nc -vz -w 5 bore.pub <SSH-port>
nc -vz -w 5 bore.pub <VNC-port>
```

A successful local service check cannot prove public reachability. External testing is required to distinguish a local issue from a relay or gateway issue.

## Relay and sandbox lifecycle limits

`bore.pub` is a best-effort third-party relay. It may drop connections, become unavailable, or allocate different ports after reconnection. The systemd restart policy improves recovery from local process exits but does not guarantee port continuity.

The Manus sandbox may be suspended, reset, destroyed, replaced, or removed from the network. When that happens, all guest processes and both tunnel endpoints disappear together. No root process inside the sandbox can prevent an external lifecycle action.

| Problem | Local root/systemd can help? | Can this setup guarantee prevention? |
|---|---:|---:|
| `bore` process crash | Yes | No, but systemd retries |
| Individual client disconnect | Sometimes | No |
| Idle NAT timeout | Keepalives may help | No |
| `bore.pub` outage | No | No |
| Public-port reassignment | No | No; use latest assignment |
| Manus sandbox suspension | No | No |
| Manus sandbox reset/replacement | No | No |
| Local VNC server failure | Sometimes | No; Manus owns that process |
| Severe resource pressure | Sometimes | No |

For a more stable rendezvous point, use a persistent VPS or always-on computer under your control and establish a reverse SSH, FRP, rathole, WireGuard, or Tailscale connection. That removes dependence on `bore.pub`, but it still cannot keep a stopped Manus sandbox alive.

## Refreshing endpoints

Run the setup command again to refresh both tunnels:

```bash
sudo bash /home/ubuntu/skills/manus-expose-endpoints/scripts/setup-public-ssh.sh
```

The script stops the previous tunnel units, starts new ones, and waits for new relay assignments. The SSH password is normally reused while `/tmp/public-ssh-password.txt` exists. Both public ports may change.

Do not refresh merely because one client connection closed. First inspect the services and logs. Refresh when the tunnel is actually unavailable, the public port is stale, or a new setup is explicitly requested.

## Failure handling

If setup fails:

1. Inspect the exact setup error.
2. Check local listeners and both tunnel services.
3. Read both tunnel logs and the watchdog log.
4. Retry the setup once.
5. If the retry fails, report the actual error and diagnostic log paths without inventing connection details.

The relevant logs are:

```text
/tmp/public-ssh-tunnel.log
/tmp/public-vnc-tunnel.log
/tmp/public-ssh-watchdog.log
```

Do not claim that an endpoint is reachable until the script has printed its public port and local listeners have been verified.

## Closing the endpoints

When the user asks to close the public endpoints, stop only the skill-owned units:

```bash
sudo systemctl disable --now \
  public-ssh-watchdog.service \
  public-ssh-bore.service \
  public-vnc-bore.service 2>/dev/null || true
sudo rm -f \
  /tmp/public-ssh-tunnel.pid \
  /tmp/public-vnc-tunnel.pid
```

Do not stop the Manus-managed VNC server. The local SSH daemon and its configuration may remain available for the current sandbox session.

For additional cleanup after the tunnels are stopped:

```bash
sudo rm -f \
  /etc/ssh/sshd_config.d/99-manus-expose-endpoints.conf \
  /tmp/public-ssh-password.txt \
  /tmp/public-ssh-tunnel.log \
  /tmp/public-vnc-tunnel.log
sudo systemctl reload ssh.service 2>/dev/null || true
```

If the server-side keepalive drop-in was added separately, remove it only when it is no longer wanted:

```bash
sudo rm -f /etc/ssh/sshd_config.d/99-manus-ssh-keepalive.conf
sudo sshd -t && sudo systemctl reload ssh.service
```

## Security checklist

Before enabling the endpoints, confirm that the exposure is intentional and temporary. Keep the generated SSH password private. Prefer SSH keys and a non-root account for routine work when the environment permits it. Treat unauthenticated VNC as equivalent to publishing the sandbox desktop to the internet.

Do not expose credentials or private data through the desktop, shell history, logs, forwarded ports, or applications bound to publicly reachable interfaces. Do not place active credentials, current ports, or live commands in this README. Close the endpoints as soon as remote access is no longer required.

A self-hosted relay or VPN can improve control and stability, but it does not remove the need for authentication, firewall restrictions, least privilege, or sandbox lifecycle awareness.

## Reference service definitions

The expected SSH tunnel service structure is:

```ini
[Unit]
Description=Temporary Manus public SSH bore tunnel
After=network-online.target ssh.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/bore local 22 --to bore.pub
Restart=always
RestartSec=2
KillMode=control-group
StandardOutput=append:/tmp/public-ssh-tunnel.log
StandardError=append:/tmp/public-ssh-tunnel.log
```

The VNC unit is equivalent except that it forwards local port `5900` and writes to `/tmp/public-vnc-tunnel.log`.

Inspect the installed units with:

```bash
sudo systemctl cat public-ssh-bore.service
sudo systemctl cat public-vnc-bore.service
sudo systemctl cat public-ssh-watchdog.service
```

## References

[1]: https://github.com/ekzhang/bore "bore TCP tunneling project"

[2]: https://www.openssh.com/manual.html "OpenSSH manuals"

[3]: https://man.openbsd.org/sshd_config "OpenSSH sshd_config manual"

[4]: https://www.freedesktop.org/software/systemd/man/latest/systemd.service.html "systemd service unit documentation"

[5]: https://github.com/LibVNC/x11vnc "x11vnc project"

**Maintainer credit:** `admin@dtrh.net`

**Document status:** Operational guidance for the current disposable Manus sandbox. Public ports, passwords, relay state, and service state are intentionally omitted because they change at runtime.

**Author:** Manus AI
