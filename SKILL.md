---
name: manus-expose-endpoints
description: Publish the current disposable Linux sandbox's SSH (port 22) and VNC (port 5900) services through a bore relay (bore.pub by default), verify the public endpoints with protocol probes, and report only what was actually confirmed. Use when the user explicitly asks for public SSH access, public VNC access, remote sandbox access, or an exposed SSH/VNC tunnel.
---

# Public SSH and VNC endpoint for the current sandbox

This skill publishes two local services of the sandbox it runs in through an
outbound TCP tunnel:

| Local service | Default port | Published as |
|---|---|---|
| SSH (`sshd`) | `22` | `<relay>:<assigned-port>` |
| VNC (existing server) | `5900` | `<relay>:<assigned-port>` |

It is for explicitly requested, temporary remote access to a disposable
sandbox. It is not a production remote-access service, not a permanent host, and
not a way to keep a sandbox alive.

## When to use it

Use it only when the user explicitly asks for one of:

- public SSH access to the sandbox,
- public VNC/desktop access to the sandbox,
- an exposed tunnel on ports `22` and/or `5900`.

Do not use it for production systems, for hosts the user does not control, or
for data that must not become internet-reachable.

## Procedure

1. Confirm the user asked for this and that the current machine is the intended
   disposable sandbox (this script publishes **its own** host only).
2. Run the setup:

   ```bash
   sudo bash <skill-dir>/scripts/setup-public-ssh.sh up
   ```

   `<skill-dir>` is normally `/home/ubuntu/skills/manus-expose-endpoints`. If the
   skill is installed elsewhere, locate it first and use the absolute path.

3. Read the exit code:

   | Exit | Meaning | What to do |
   |---:|---|---|
   | `0` | Both endpoints were created **and** verified reachable | Report the block |
   | `3` | Endpoints were created but a probe did not answer | Report that it is unverified, run `doctor` |
   | `1` | Setup failed; nothing new was exposed (or the old config was restored) | Report stderr and the log paths |
   | `2` | Usage error | Fix the invocation |

4. Report the printed block **exactly as printed**: relay host, SSH port,
   username, password, command; VNC host, port, local port, and the printed VNC
   authentication status; and the `reachability` line.

## Reporting rules

- Never invent or "tidy" a host, port, password, command, or VNC status. Copy
  them from the output of this run.
- If `reachability` says `NOT verified`, say so plainly and do not present the
  endpoints as usable. Give the user the `doctor` output instead of a guess.
- The SSH password is a secret: never place it in a URL, a file in the
  repository, a commit, an issue, or a shared summary. Report it once, to the
  requester, and suggest `--ssh-key … --key-only` for anything unattended.
- The RFB (VNC) protocol has no username. Do not report one.
- Do not describe the endpoint as secure, permanent, or private. It is a
  public port on a shared third-party relay for as long as the sandbox lives.

## Lifecycle

```bash
# What is running right now, including the current public ports and whether
# they answer:
sudo bash <skill-dir>/scripts/setup-public-ssh.sh status
sudo bash <skill-dir>/scripts/setup-public-ssh.sh status --json   # machine-readable

# Diagnose a problem:
sudo bash <skill-dir>/scripts/setup-public-ssh.sh doctor

# Close the endpoints (verifies they really stopped answering):
sudo bash <skill-dir>/scripts/setup-public-ssh.sh down

# Close and undo everything: SSH drop-in, generated password (restored root
# hash), logs, state, units:
sudo bash <skill-dir>/scripts/setup-public-ssh.sh down --purge
```

Leave the endpoints running until the user asks to close them. A sandbox
shutdown, reset, or replacement ends them regardless of what any service tries
to do.

If the relay reconnects and assigns a new public port, the printed port becomes
stale: `status` reports the current one, and re-running `up` (which reuses the
previous port when the relay allows it) prints a fresh block.

## Rules for editing or extending this skill

- Do not hand-edit the generated units or the sshd drop-in; re-run the script,
  which rewrites them from `scripts/lib/common.sh`.
- Do not add broad `pkill`, `kill -9`, `kill -- -1`, or `pgrep -f` cleanup.
  systemd owns the tunnel processes; the fallback supervisor is signalled only
  through its own pid file, after the recorded command line is checked.
- Do not widen the watchdog to monitor or kill `sshd`, systemd, the sandbox
  runtime, the VNC server, or the interactive SSH session.
- Do not weaken `verify_endpoints()`: an assigned port is not proof that
  anything works (the relay assigns a port even when nothing listens locally).
- Do not claim the endpoints are reachable before the probe passes.

## Troubleshooting quick reference

| Symptom | First check |
|---|---|
| `no VNC server is listening on local port 5900` | Start the desktop/VNC server, or use `--vnc-port N`, or `--no-vnc` |
| `the effective sshd configuration would not allow …` | Another `sshd_config.d/*.conf` sorts earlier and wins; the script prints the offending lines |
| `no public port was assigned … within 30s` | Outbound internet access, relay availability, or a rejected pinned port; read the tunnel log path printed above |
| `NOT verified (…)` | `doctor`; the local service may not be the protocol expected on that port |
| Endpoint worked, then stopped | `status`; a new public port may have been assigned |
| `down` reports a port still answers | A tunnel process survived; inspect the units/pid file it names |

## Files this skill touches

Created or replaced: `00-manus-expose-endpoints.conf` in the sshd drop-in
directory, `public-ssh-bore.service`, `public-vnc-bore.service`,
`public-ssh-watchdog.service`, `/usr/local/bin/bore`,
`/usr/local/bin/public-ssh-watchdog`, `/usr/local/bin/mee-supervise`,
`/usr/local/lib/manus-expose-endpoints/common.sh`,
`/run/manus-expose-endpoints/`, and the tunnel logs, pid files and password file
under `/tmp`. It also sets a root password and, with `--ssh-key`, appends one
line to `/root/.ssh/authorized_keys`. `down --purge` reverses all of it except
the installed packages.
