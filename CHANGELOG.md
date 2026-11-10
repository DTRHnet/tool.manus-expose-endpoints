# Changelog

## 2.0.0 — rewrite for reliability

The previous version worked when everything went right. This release is about
what happens when something does not: it verifies before it reports, recovers
without an operator, and refuses to leave a broken configuration behind.

### Added

- **Reachability verification.** The public port is probed through the relay and
  the first protocol banner (`SSH-2.0-…`, `RFB …`) is checked before the run is
  called successful. Exits `3` and prints `NOT verified` when it is not. An
  optional `--ssh-key` mode performs a real SSH login through the relay.
- **`status`, `down`, `doctor` subcommands**, plus `--json`, `--dry-run`,
  `--purge`, `--no-vnc`, `--relay`, `--ssh-port`, `--vnc-port`, `--timeout`,
  `--rotate-password`, `--ssh-key`, `--key-only`, `--no-install`,
  `--bore-version`, `--preferred-ssh-port`, `--preferred-vnc-port`, `--no-pin`.
- **Port pinning with automatic fallback.** The assigned public port is
  remembered and requested again on the next run, so a refresh usually keeps the
  same endpoint. A refused pin is retried once, then dropped.
- **A watchdog that does real work:** stale-tunnel detection via probe,
  rejected-pin healing, public-port change tracking, log rotation, and a
  persistent restart budget (no restart storms).
- **Fallback supervisor** for hosts without a working systemd manager.
- **Offline test suite** (20 cases, 128 assertions) with stubs for `systemctl`,
  `sshd`, `ss`, `chpasswd` and `bore`; a `systemd-analyze verify` check; and a
  live-relay integration test. New cases cover the unverified exit path, a
  key-only setup, `doctor`, and the rule that a recorded pid is never signalled
  unless its command line matches.
- **CI**: shellcheck, parser checks, the offline suite, and unit verification
  (the network test is opt-in).

### Fixed

- **Silent `sshd` precedence bug.** The drop-in is now `00-…` (sshd takes the
  *first* value it reads, and the drop-in directory is included in lexical
  order), and the effective configuration is re-read with `sshd -T`. A vendor
  file such as `50-cloud-init.conf` with `PasswordAuthentication no` used to
  leave the endpoint unreachable with no error; it is now detected and reported.
- **Socket-activated `sshd`.** Listening is checked on the port instead of by
  looking for an `sshd` process, which socket activation never keeps running.
- **`pkill -HUP -x sshd` removed.** With no systemd, only the process actually
  listening on the SSH port is signalled, after its command line is checked —
  this no longer risks hitting interactive session processes.
- **Setup-vs-watchdog race.** `up` now stops the watchdog before stopping the
  tunnels; previously the watchdog could restart a tunnel mid-refresh.
- **Missing rate limiting in the units.** `StartLimitIntervalSec=0` prevents
  systemd from giving up on a flapping relay after 5 restarts in 10 seconds.
- **Stale ports from previous runs.** Ports are parsed only from log bytes
  written after the tunnel started, so an old `listening at` line can no longer
  be reported as the current port.
- **Lock held forever.** The setup lock is no longer inherited by detached
  tunnel processes (`9>&-`), which used to make every later `up`/`down` fail
  with "another setup run is already in progress".
- **Pid-file race.** The fallback supervisor no longer deletes a pid file that
  belongs to its own replacement, which could leave an unstoppable tunnel.
- **A half-alive systemd no longer wastes the run.** If the manager answers but
  cannot start the units, `up` switches to the built-in supervisor instead of
  aborting.
- **`down` could report success while a tunnel stayed up.** It now re-probes the
  public ports and exits non-zero if one still answers.
- **Password reuse without verification.** The stored password is re-applied on
  every run and compared against `/etc/shadow`, so the printed password is the
  one `sshd` will accept.
- **Unbounded checksum-free downloads.** `bore` downloads retry, fall back
  across known releases, and record the binary's sha256 (upstream publishes no
  checksum file — the hash is recorded, not verified).
- **Unbounded logs.** Tunnel and watchdog logs are truncated above 1 MiB.
- **Failed runs left password auth enabled.** A run that fails before publishing
  anything now rolls the `sshd` drop-in back.
- **`sshd -t` without `/run/sshd`**, **missing host keys** (`ssh-keygen -A`),
  **`grep ':5900'` matching `:59000`**, and several log-parsing edge cases.

### Changed

- Both scripts share `scripts/lib/common.sh`, so paths, unit contents, port
  parsing and probes exist in exactly one place.
- The report block gained `reachability`, `supervisor` and `next` lines and
  keeps the original field names.
- Documentation rewritten: what it changes, how verification works, what is and
  is not supervised, the security model, and an honest limitations section.

## 1.1

Documentation updates and screenshots.

## 1.0

Initial release: systemd-supervised `bore` tunnels for SSH and VNC.
