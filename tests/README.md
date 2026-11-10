# Test suite

Three levels of testing, all runnable locally:

| Script | Network | What it proves |
|---|---|---|
| `tests/run-tests.sh` | no | The real `setup-public-ssh.sh` and `public-ssh-watchdog.sh` behave correctly against a scratch filesystem and stubbed system tools, including the failure paths |
| `tests/verify-units.sh` | no | The generated systemd units pass `systemd-analyze verify` |
| `tests/integration-relay.sh` | yes | The full path works against the real `bore.pub` relay with the real `bore` client |

```bash
tests/run-tests.sh                          # everything offline (~60s)
tests/run-tests.sh watchdog                 # cases whose name matches
VERBOSE=1 tests/run-tests.sh happy_path     # show each script's output
tests/verify-units.sh
RUN_NETWORK_TESTS=1 tests/integration-relay.sh
```

`run-tests.sh` exits non-zero when any assertion fails; failures print the
expected and actual values. Working files are left in `tests/.work/<case>/`
(`out.log`, `err.log`, generated units, state) for inspection.

## How the offline suite works

Each case builds a fake root under `tests/.work/<case>/` and points every
`MEE_*` path variable at it, so the scripts run unmodified:

- `MEE_TEST_MODE=1` skips the root check (this is the only reason that variable
  exists).
- `MEE_ETC_DIR`, `MEE_SYSTEMD_DIR`, `MEE_SHADOW_FILE`, `MEE_RUN_DIR`,
  `MEE_TMP_DIR`, the log paths and `MEE_*_BIN` redirect every file the scripts
  read or write.
- `MEE_SYSTEMCTL`, `MEE_SSHD_BIN` and `MEE_SS` point at the stubs in
  `tests/stubs/`.
- `MEE_SKIP_RELAY_CHECK=1` avoids the outbound preflight probe.
- `MEE_SYSTEMD_RUNTIME_DIR` decides whether the scripts believe systemd is
  available; pointing it at a real directory runs the systemd path, pointing it
  at a missing one runs the fallback supervisor path.

## Stubs

| Stub | Behaviour |
|---|---|
| `systemctl` | Real unit state machine: parses `ExecStart=`/`StandardOutput=`, actually runs the command, tracks active/pids, implements `is-active`, `is-enabled`, `show -p …`, `enable`, `disable --now`, `start`, `restart`, `stop`, `reload`, `daemon-reload`. `FAKE_SYSTEMD_UNAVAILABLE=1` makes it behave like a host without systemd; `FAKE_SYSTEMD_NOEXEC_UNITS` marks units active without running anything. |
| `bore` | Prints the same log lines as `bore` v0.6.0, honours `-p`, and answers `Error: server error: port already in use` when `FAKE_BORE_REJECT_PIN=1`. `FAKE_BORE_MAP="22=22201,5900=22401"` maps a local port to the "public" port it claims, which lets a real local banner server stand in for the relay's public port. |
| `sshd` | `-t` succeeds (or fails with `FAKE_SSHD_BAD_CONFIG=1`); `-T` prints the effective configuration by walking the main config plus `sshd_config.d/*.conf` in lexical order with sshd's first-value-wins rule, so config precedence bugs are testable. |
| `ss` | Reads fake listeners from `$FAKE_LISTENERS` (`<port> <pid> <name>`), honours the `sport = :N` filter used by the scripts, and adds `users:(("name",pid=N,fd=3))` under `-p`. |
| `chpasswd` | Writes a real sha512-crypt hash into `$MEE_SHADOW_FILE`, so the script's `openssl passwd` comparison check runs for real. |

Real local TCP listeners (Python) are used for the reachability probes: the fake
`bore` claims their ports, and the scripts then genuinely connect to them.

## Adding a case

1. Write `case_<name>() { ... }` in `tests/run-tests.sh`.
2. Call `begin_case <name>` first; it creates the scratch root and exports the
   environment.
3. Use `run_setup <args…>` / `run_watchdog`, then assert with `check_eq`,
   `check_match`, `check_file_has`, `check_file_lacks`, `check_exists`,
   `check_absent`.
4. Add the function name to the `CASES` array.

Assertions on an *earlier* run are available as `$CASE/out.prev.log` and
`$CASE/err.prev.log`, because each `run_setup` rotates the previous output.

## Notes and gotchas

- `9>&-` appears on purpose in `scripts/lib/common.sh`: the setup lock is held
  on file descriptor 9, and a detached supervisor that inherited it would hold
  the lock forever. The `systemctl` stub closes it for the same reason.
- The banner servers are Python processes holding real sockets; cases that need
  a "dead public path" kill them from `BG_PIDS`.
- `end_case` kills anything left over whose command line mentions the case
  directory, so a failing case cannot poison the next one.
