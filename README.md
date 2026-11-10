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
  <b><i>Credits are exhausted, yet the session persists</i></b>
</p>

---

## What this is

A skill that publishes the sandbox it runs in to the public internet through an
outbound-only tunnel:

| Local service | Default local port | Published as |
|---|---:|---|
| SSH (`sshd`) | `22` | `<relay>:<assigned-port>` |
| VNC (the sandbox's existing server) | `5900` | `<relay>:<assigned-port>` |

Two things separate this from "open the ports and hope":

1. **It verifies before it reports.** A public port is only announced after a
   protocol probe has come back *through the relay* — an SSH banner for `22`, an
   RFB banner for `5900`. If the probe does not answer, the run exits `3` and
   says the endpoint is unverified instead of printing a port as if it worked.
2. **It supervises and repairs.** Tunnels run under systemd (or a fallback
   supervisor where systemd is absent), a health watchdog notices stale
   tunnels, a rejected public port and log growth, and every shutdown is
   re-checked rather than assumed.

## What this is not

- Not a production remote-access service, not a permanent host, not a VPS
  replacement.
- Not private. The endpoint is a public TCP port on a shared third-party relay
  (`bore.pub` by default). Anyone who knows the host and port can connect, and
  the SSH endpoint accepts root logins while it is up.
- Not a way to keep a sandbox alive. A sandbox shutdown, reset, or replacement
  ends both endpoints, and no in-guest process can prevent that.

> **Security warning:** this exposes a root SSH login and possibly an
> unauthenticated desktop to the internet. Read [Security model](#security-model)
> before you run it, and close the endpoints when you are done:
> `setup-public-ssh.sh down`.

## Quick start

```bash
# 1. Publish both endpoints and print verified connection details
sudo bash /home/ubuntu/skills/manus-expose-endpoints/scripts/setup-public-ssh.sh up

# 2. Check what is running right now (current ports, reachability)
sudo bash /home/ubuntu/skills/manus-expose-endpoints/scripts/setup-public-ssh.sh status

# 3. Close them, and confirm they stopped answering
sudo bash /home/ubuntu/skills/manus-expose-endpoints/scripts/setup-public-ssh.sh down
```

A successful run ends with:

```text
============================================================
  MANUS PUBLIC SSH AND VNC ENDPOINTS READY
============================================================
  SSH hostname        : bore.pub
  SSH port            : 51843
  SSH username        : root
  SSH password        : <generated, shown only here>
  SSH command         : ssh -p 51843 root@bore.pub

  VNC hostname        : bore.pub
  VNC port            : 60421
  VNC local port      : 5900
  VNC authentication  : configured by the existing VNC server; use that server's credential
  VNC username        : not used by the RFB protocol
============================================================
  reachability        : verified end to end through bore.pub (SSH and VNC banners)
  supervisor          : public-ssh-bore.service, public-vnc-bore.service, public-ssh-watchdog.service (systemd, Restart=always)
  ...
============================================================
```

Everything in that block is taken from the current run. Ports are assigned by
the relay and can change; never reuse a block from an earlier run.

## Requirements

- Linux with `bash`, `tar`, `openssl`, and either `curl` or `wget`.
- Outbound TCP to the relay (port `7835` for the default `bore.pub`) and HTTPS
  to GitHub for the `bore` client download. Both are preflighted.
- `systemd` is preferred but not required: without it the script falls back to a
  self-restarting supervisor and says so.
- Root (`sudo`). The script installs packages, writes a systemd unit, edits an
  `sshd` drop-in and sets a root password.

## Commands

```text
setup-public-ssh.sh [command] [options]

Commands
  up        Create or refresh the endpoints (default)
  status    Unit state, local listeners, current public ports, reachability
  down      Stop the endpoints; verifies they stopped answering
  doctor    Diagnostics with a plain-language conclusion
  help      Usage
```

### Options for `up`

| Option | Effect |
|---|---|
| `--ssh-port PORT` | Publish this local SSH port instead of `22` |
| `--vnc-port PORT` | Publish this local VNC port instead of `5900` |
| `--no-vnc` | Publish SSH only |
| `--relay HOST` | Use another bore server instead of `bore.pub` |
| `--preferred-ssh-port N` | Ask the relay for this public port |
| `--preferred-vnc-port N` | Ask the relay for this public port |
| `--no-pin` | Do not reuse the previously assigned public port |
| `--timeout SECONDS` | How long to wait for a port assignment (default `30`) |
| `--rotate-password` | Generate a new root password even if one is stored |
| `--ssh-key PATH` | Authorize this key (a `.pub`, or a private key whose `.pub` exists) for root |
| `--key-only` | Disable password login; requires `--ssh-key` |
| `--no-install` | Do not install missing packages |
| `--bore-version TAG` | Install this exact `bore` release |
| `--dry-run` | Print the units and planned actions, change nothing (works without root) |

### Options for `status` and `down`

| Option | Command | Effect |
|---|---|---|
| `--json` | `status` | Machine-readable summary |
| `--purge` | `down` | Also remove the SSH drop-in, generated password (restoring the previous root hash), logs and state |
| `--dry-run` | both | Show what would happen |

### Exit codes

| Code | Meaning |
|---:|---|
| `0` | Endpoints created and verified reachable (or the command succeeded) |
| `3` | Endpoints created, but the reachability probe did not answer — treat as unverified |
| `1` | Failure. Either nothing new was exposed, or a partially started tunnel is left running and the message says so |
| `2` | Usage error |

## Environment variables

Every flag has an environment equivalent, and every path the skill touches can be
redirected. That is what makes the offline test suite possible, and it is handy
for CI:

| Variable | Default | Purpose |
|---|---|---|
| `MEE_RELAY` | `bore.pub` | Relay host |
| `MEE_SSH_LOCAL_PORT`, `MEE_VNC_LOCAL_PORT` | `22`, `5900` | Local ports to publish |
| `MEE_MAX_WAIT` | `30` | Seconds to wait for a port assignment |
| `MEE_PROBE_TIMEOUT`, `MEE_PROBE_ATTEMPTS` | `6`, `3` | Reachability probe tuning |
| `MEE_LOG_MAX_BYTES` | `1048576` | Tunnel log truncation threshold |
| `MEE_WATCHDOG_INTERVAL` | `10` | Seconds between watchdog checks |
| `MEE_WATCHDOG_PROBE_EVERY` | `6` | Probe after this many idle checks (60 s) |
| `MEE_WATCHDOG_RESTART_BURST`, `MEE_WATCHDOG_RESTART_WINDOW` | `5`, `1800` | Restart budget and its window |
| `MEE_WATCHDOG_ONCE` | unset | Run a single check and exit (cron-style use, tests) |
| `MEE_SSH_PERMIT_ROOT_LOGIN` | `yes` | `PermitRootLogin` value for the drop-in |
| `MEE_SKIP_RELAY_CHECK` | `0` | Skip the outbound relay preflight probe |
| `MEE_ETC_DIR`, `MEE_SYSTEMD_DIR`, `MEE_SHADOW_FILE`, `MEE_SSHD_CONFIG_DIR`, `MEE_BIN_DIR`, `MEE_LIB_DIR`, `MEE_RUN_DIR`, `MEE_TMP_DIR` | real system paths | Redirect everything into a scratch tree |
| `MEE_SYSTEMCTL`, `MEE_SSHD_BIN`, `MEE_SS` | `systemctl`, `sshd`, `ss` | Command overrides |
| `MEE_TEST_MODE` | `0` | Test-only: skip the root check |

## How it works

```text
SSH client                              VNC client
     |                                        |
     | ssh -p <ssh-port> root@bore.pub        | vncviewer bore.pub:<vnc-port>
     v                                        v
+----------------------- bore.pub relay ------------------------+
                       ^                          ^
                       | outbound connections only |
        +--------------+--------------------------+--------------+
        |                    this sandbox                       |
        |                                                       |
        |  public-ssh-bore.service        public-vnc-bore.service
        |    bore local 22 --to bore.pub    bore local 5900 --to bore.pub
        |            |                              |
        |        sshd :22                     VNC server :5900
        |                                                       |
        |  public-ssh-watchdog.service  (health, port tracking) |
        +-------------------------------------------------------+
```

No inbound port is opened and no firewall rule is added: each `bore` client dials
*out* to the relay, and the relay forwards the public port back down that
connection. That is why the endpoint works from behind NAT and why nothing on
the sandbox needs a public address.

### Port stability (pinning)

`bore.pub` assigns a random public port unless you ask for a specific one. The
script therefore remembers the port it got (`-p <port>` on the next run), so a
refresh usually comes back on the *same* public port instead of a new one.

This is best effort, because the port is a shared resource:

- If the relay still considers the old port in use (the previous tunnel has only
  just disconnected), the request is retried once after a delay.
- If it is still refused, the script drops the pin, gets a random port, and says
  so. The watchdog does the same if a later restart is refused.
- `--no-pin` forgets the remembered port; `--preferred-ssh-port N` asks for a
  specific one.

### Verification: why a printed port is not proof

In a lab test against `bore.pub`, `bore local <port> --to bore.pub` printed
`listening at bore.pub:<port>` **while nothing was listening on the local port at
all**. The relay had assigned and published a port; every connection to it simply
failed. A script that scrapes the port out of the log and prints it as a working
endpoint is therefore reporting a guess.

This skill closes that gap:

1. The port is parsed only from log bytes written *after* the tunnel started, so
   a stale line from a previous run can never be reported as current.
2. The script then connects to `<relay>:<port>` itself and reads the first
   protocol banner: `SSH-2.0-…` for the SSH endpoint, `RFB …` for VNC. A correct
   banner proves the whole path — relay mapping, tunnel process, local listener,
   and the right protocol on that port.
3. Only then does it print `reachability : verified end to end …`. If the probe
   fails it prints `NOT verified` and exits `3`.
4. With `--ssh-key`, it goes one step further and performs a real SSH login
   through the relay (`ssh -i <key> -p <port> root@<relay> true`).

The probe is a real connection: the SSH probe reads the banner and disconnects
before authentication, so `sshd` logs one `[preauth]` disconnect per probe
attempt.

## Supervision and failure handling

| Failure | Handled by | Result |
|---|---|---|
| `bore` crashes | systemd `Restart=always` (or the fallback supervisor) | Reconnected, possibly on a new public port |
| 5 crashes in 10 seconds | `StartLimitIntervalSec=0` on the units | systemd never gives up on a flapping relay |
| Watchdog tries to restart a unit while `up` is running | `up` stops the watchdog **first** | No race between the two supervisors |
| Relay rejects the pinned port | `up` retries once, then unpins; watchdog unpins and restarts | Tunnel comes back instead of crash-looping |
| `bore` alive but the relay path is dead | Watchdog: TCP/banner probe after a quiet period | Unit restarted, event logged |
| Relay assigns a new public port | Watchdog writes it to the state file | `status` always shows the current port |
| Tunnel log grows without bound | Setup and watchdog truncate above 1 MiB | `/tmp` does not fill |
| Watchdog restarts too often | Persistent restart budget (5 per 30 min) | Logs `restart_throttled` instead of storming |
| `sshd` refuses the login settings | `up` reads `sshd -T` and refuses to publish | Nothing is exposed with a broken login |
| `systemd` answers but cannot start units | `up` switches to the fallback supervisor | The run still produces a working endpoint, and says so |
| Something holds the setup lock | `flock` | A second `up`/`down` cannot interleave |
| Sandbox shut down / replaced | Nothing | The endpoint is gone; that is outside the guest |

Every recovery action is logged with a timestamp in
`/tmp/public-ssh-watchdog.log` as `event=…` records.

## Security model

**What you are exposing.** While the endpoint is up:

- `sshd` on this host accepts **root** logins with a generated password over the
  public internet, for as long as the endpoint exists.
- The existing VNC server becomes reachable by anyone who has the host and port.
  This skill does not add VNC authentication and does not claim any: it reports
  whether the running server was started with a password option and otherwise
  tells you the endpoint is unauthenticated.
- There is no allow-list, no rate limiting and no fail2ban integration. If you
  need those, put them in front yourself, or keep the endpoint short-lived.

**Recommended posture.**

```bash
# Key-only access: no root password over the internet at all.
sudo bash setup-public-ssh.sh up --ssh-key ~/.ssh/id_ed25519.pub --key-only
```

- Prefer `--ssh-key … --key-only` for anything unattended.
- Keep the exposure window short: `down` when you are done. `down` re-probes the
  public ports and exits non-zero if one still answers.
- Never place the password or endpoint details in a URL, a repository, a commit,
  a ticket, or a screenshot. The password file is mode `600` and lives in `/tmp`.
- Do not run with private keys, cloud credentials, API tokens or session cookies
  on the box unless you accept that they are internet-reachable.
- `--purge` puts `/etc/shadow` back the way it was found (the original root hash
  is recorded before the first change).

**What this skill deliberately does not do.** It does not silently change the
VNC server's authentication, does not weaken `sshd` beyond the two drop-in keys
it prints, does not touch the sandbox's own service manager, and does not kill
processes it did not start.

## Monitor and diagnose

```bash
# Everything at a glance, including live reachability
sudo bash setup-public-ssh.sh status
sudo bash setup-public-ssh.sh status --json

# Plain-language diagnosis
sudo bash setup-public-ssh.sh doctor

# What the supervisor sees
sudo systemctl status public-ssh-bore.service public-vnc-bore.service \
  public-ssh-watchdog.service --no-pager
sudo journalctl -u public-ssh-bore.service -n 50 --no-pager

# Tunnel and watchdog logs
sudo tail -n 100 /tmp/public-ssh-tunnel.log
sudo tail -n 100 /tmp/public-vnc-tunnel.log
sudo tail -n 100 /tmp/public-ssh-watchdog.log

# Local listeners
sudo ss -ltnp '( sport = :22 or sport = :5900 )'

# The units actually installed, including everything generated above
sudo systemctl cat public-ssh-bore.service public-vnc-bore.service \
  public-ssh-watchdog.service
```

A healthy tunnel log contains a pair of lines like:

```text
INFO bore_cli::client: connected to server remote_port=51843
INFO bore_cli::client: listening at bore.pub:51843
```

`new connection` / `connection exited` describe individual proxied client
sessions. They are not evidence that the tunnel itself dropped.

## Troubleshooting

| Symptom | Likely cause | What to do |
|---|---|---|
| `no VNC server is listening on local port 5900` | Desktop/VNC not started, or on another port | Start it, or `--vnc-port N`, or `--no-vnc` |
| `the effective sshd configuration would not allow…` | Another `sshd_config.d/*.conf` sorts before ours and wins | The script prints the offending lines; remove or fix them |
| `no public port was assigned… within 30s` | No outbound access, relay down, or a refused pinned port | Read the tunnel log path it prints; try `--no-pin` |
| `reachability : NOT verified` | Local service is not the expected protocol, or the relay dropped the tunnel | `doctor`; confirm the local port really is `sshd`/VNC |
| Worked, then stopped | Relay reallocated the port or dropped the tunnel | `status` for the current port; `up` to refresh |
| Only idle SSH sessions drop | NAT/gateway idle timeout | Client `ServerAliveInterval`, server `ClientAliveInterval`, `tmux` |
| Everything drops at once | Sandbox suspended, reset or replaced | Out of scope; wait for the sandbox and re-run `up` |
| `down` reports a port still answers | A tunnel process survived | The message and `status` show which one; `down --purge` |
| `another setup run is already in progress` | A `up`/`down` is already running | Wait for it, or remove `/run/manus-expose-endpoints/setup.lock` if it is stale |

Server-side SSH keepalives help with idle NAT paths. They do not make the sandbox
persistent and do not repair a dropped relay:

```bash
sudo tee /etc/ssh/sshd_config.d/90-ssh-keepalive.conf >/dev/null <<'EOF'
TCPKeepAlive yes
ClientAliveInterval 30
ClientAliveCountMax 6
EOF
sudo sshd -t && sudo systemctl reload ssh.service
```

`tmux` (not keepalives) is what keeps *work* alive across a dropped connection:
`tmux new -s work`, detach with `Ctrl-b` `d`, reattach with `tmux attach -t work`.

## Preserving work across a disconnect

An SSH connection and the processes started inside it are different things.
Keepalives help the connection; `tmux` keeps the shell and its children:

```bash
sudo apt-get install -y tmux
tmux new -s work      # run long jobs here
tmux ls               # after reconnecting
tmux attach -t work
```

`tmux` survives a client disconnect, laptop sleep, and most network
interruptions. It does not survive a sandbox shutdown, reset, replacement, OOM
kill, or the process exiting on its own.

## What the script changes

| Path | What |
|---|---|
| `/etc/ssh/sshd_config.d/00-manus-expose-endpoints.conf` | `PermitRootLogin`, `PasswordAuthentication`, `PubkeyAuthentication` |
| `/etc/systemd/system/public-ssh-bore.service` | SSH tunnel unit |
| `/etc/systemd/system/public-vnc-bore.service` | VNC tunnel unit |
| `/etc/systemd/system/public-ssh-watchdog.service` | Health watchdog unit |
| `/usr/local/bin/bore` | `bore` client (only if missing) |
| `/usr/local/bin/public-ssh-watchdog` | Watchdog (only used with systemd) |
| `/usr/local/bin/mee-supervise` | Fallback supervisor (only used without systemd) |
| `/usr/local/lib/manus-expose-endpoints/common.sh` | Shared library for both scripts |
| `/run/manus-expose-endpoints/state`, `setup.lock` | Runtime state: ports, pins, pauses, restart budget |
| `/tmp/public-ssh-tunnel.log`, `/tmp/public-vnc-tunnel.log`, `/tmp/public-ssh-watchdog.log` | Logs (truncated above 1 MiB) |
| `/tmp/public-ssh-password.txt` | Generated root password, mode `600` |
| `/tmp/public-ssh-tunnel.pid`, `/tmp/public-vnc-tunnel.pid` | Diagnostic pid files (not authoritative) |
| `/root/.ssh/authorized_keys` | One added line, only with `--ssh-key` |
| `/etc/shadow` | The root password hash (original hash recorded and restorable) |
| Packages | `openssh-server`, `openssh-client`, `curl`, `ca-certificates`, `openssl`, `tar` — only if missing |

`down` stops the endpoint and keeps the configuration. `down --purge` also
removes the drop-in, the password file, the logs and the state, and restores the
previous root password hash.

The drop-in is named `00-…` on purpose: `sshd_config` uses the **first** value it
reads for a keyword and includes the drop-in directory in lexical order, so a
later-sorted file (for example Ubuntu's `50-cloud-init.conf` with
`PasswordAuthentication no`) would otherwise silently win. The script does not
assume this worked: it re-reads the effective configuration with `sshd -T` and
refuses to publish if the result is not what it needs.

## Limitations (read this before trusting the endpoint)

- `bore.pub` is a best-effort third-party relay. It can drop, reassign ports,
  rate-limit, or disappear. Port continuity is never guaranteed.
- Public ports can be reassigned by the relay; only the newest assignment is
  valid. `status` reads it from the live log/state.
- Nothing here survives a sandbox shutdown, reset, replacement, suspension, or a
  provider-side network teardown.
- The health probe runs *from the sandbox* to the relay. It proves the relay path
  and the local service; it cannot prove that a given client's own network can
  reach the relay.
- VNC authentication belongs to the sandbox's VNC server. This skill reports what
  it can see and never claims a VNC password it did not verify.
- The generated root password is stored in `/tmp` (mode `600`) for reuse across
  refreshes. Root-owned `/tmp` files are readable by root only, but any process
  that can read them can read the password.

## Testing

The repository ships a suite that runs the real scripts against a scratch
filesystem and stubbed `systemctl`, `sshd`, `ss`, `chpasswd` and `bore`, so the
success *and* failure paths are exercised without touching the host or the
network:

```bash
tests/run-tests.sh                  # 20 cases, 128 assertions
tests/run-tests.sh watchdog         # only cases whose name matches
VERBOSE=1 tests/run-tests.sh happy  # show the script output
tests/verify-units.sh               # systemd-analyze on the generated units
RUN_NETWORK_TESTS=1 tests/integration-relay.sh   # live bore.pub round trip
```

The suite covers: port parsing (including stale log lines), log rotation, state
round-trips, dry runs, the full happy path, pin reuse/rejection/preference, VNC
preflight failure, an `sshd_config` precedence conflict, `status` and `--json`,
`down` and `--purge` (including the shadow restore), the no-systemd fallback
supervisor, and four watchdog behaviours (dead unit, rejected pin, dead public
path, restart rate limiting).

The network test publishes two local banner servers through the real relay with
the real `bore` client, then checks the assigned port, the banner through the
relay, pin stability across a refresh, the watchdog's healthy state, and that
`down` really closes the port.

**What has not been tested here:** these scripts were developed and tested
outside a Manus sandbox (no `systemd`, no Manus runtime). The systemd-specific
behaviour is covered by unit-content tests plus `systemd-analyze verify`, and the
fallback supervisor was exercised against the live relay, but the first run on a
real Manus sandbox is still the first run with a real `systemd` manager, a real
`sshd`, and a real Manus VNC server. `doctor` exists for exactly that case.

## Repository layout

```text
SKILL.md                        agent-facing instructions
README.md                       this document
scripts/setup-public-ssh.sh     up / status / down / doctor
scripts/public-ssh-watchdog.sh  health supervisor for the tunnels
scripts/mee-supervise.sh        restart supervisor used when systemd is absent
scripts/lib/common.sh           shared paths, unit rendering, probing, state
tests/run-tests.sh              offline suite with stubs
tests/integration-relay.sh      live relay round trip
tests/verify-units.sh           systemd-analyze verification
tests/stubs/                    systemctl, sshd, ss, chpasswd, bore stand-ins
```

## References

[1]: https://github.com/ekzhang/bore "bore TCP tunnelling project"
[2]: https://www.openssh.com/manual.html "OpenSSH manuals"
[3]: https://man.openbsd.org/sshd_config "sshd_config manual (first-value-wins, Include order)"
[4]: https://www.freedesktop.org/software/systemd/man/latest/systemd.service.html "systemd.service"
[5]: https://www.freedesktop.org/software/systemd/man/latest/systemd.unit.html "systemd.unit (StartLimitIntervalSec)"
[6]: https://github.com/LibVNC/x11vnc "x11vnc"
[7]: https://datatracker.ietf.org/doc/html/rfc6143 "RFC 6143, the RFB protocol"

**Maintainer credit:** `admin@dtrh.net`

**Document status:** operational guidance. Public ports, passwords, relay state
and service state are intentionally absent: they change at runtime and must be
read from the script's own output.
