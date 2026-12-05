# Spec: self-healing without unbounded retries (2026-12-05)

Status: approved by the owner on 2026-12-05 (scope "H1+H2+H3, the hang watchdog on by
default"). Decision record: [ADR 0019](../adr/0019-bounded-self-healing.md).

## Problem

A paper qualification on 2026-12-05 (stable 10.50.1j, `docs/changes.md`) saw IBC end four
seconds after a completed login, with status 0, and the container end with it. Three things
followed from how the image handles that:

1. **The container's exit status was IBC's: 0.** Docker's `restart: unless-stopped` restarts any
   exit, but `on-failure` policies (`docker run --restart on-failure`, a systemd unit with
   `Restart=on-failure`, Kubernetes Jobs) treat 0 as "done": the gateway stays down.
2. **Nothing bounds the restarts.** Every restart is a full IBKR login (on a live account a
   second-factor push to a phone). A gateway that logs in and falls over again, a preflight
   that fails every time (L33) or a JVM that dies at every start loops for ever, at Docker's
   pace of one start a minute.
3. **A hung Gateway is never healed.** The health check can see a Gateway whose API no longer
   answers (`HEALTHCHECK_API=handshake`), but nothing acts on `unhealthy`: invariant 6 says
   nothing in the image restarts the Gateway on its own.

## Design

All three keep the rule that a state that needs a person holds the container
(`hold_for_human`, phase `needs-human`) and never exits into the restart policy.

### H1: an unrequested end of IBC exits 75

When IBC ends and nobody asked for it (no SIGTERM, phase not `needs-human`), the entrypoint
exits with **75** (EX_TEMPFAIL, "try again"), whatever IBC's own status was. A requested stop
still exits 0; a failed preflight still exits 1. `ibc_exited` keeps its name, level and message
and gains `data`: `ibc_status` (IBC's own status), `phase` (the phase at that moment),
`uptime_s` (seconds since this container start), `cause` (`ibc` or `liveness`) and
`exit_code` (`75`).

### H2: a restart budget (crash-loop breaker)

The entrypoint keeps a record of its starts and ends on the log volume,
`state/restart-budget` (next to the login latch's `state/login-rejected`):

```text
v1 start <epoch> <boot_id>
v1 end <epoch> <boot_id> <kind>      kind: requested | ibc | liveness | preflight
```

At every start, before anything reaches IBKR, it counts the **quick failures in a row**. It
walks back from the newest earlier start, after the last `requested` end, and counts each start
while:

- it lived less than `RESTART_BUDGET_MIN_UPTIME_S` (default 600), and
- it began at most `RESTART_BUDGET_WINDOW_S` (default 1800) before the start after it (the
  newest: before now).

The walk stops at the first start that fails either test, and at one whose times do not add up
(it began after its successor or after now, or its end is before its start). A start's life
ends at its `end` line, else at the next start (a kill leaves no line), else now. A `liveness`
end records the epoch of the last answered handshake, or the start's own epoch when none was
answered: a Gateway whose API stopped answering stopped being useful then, so a watchdog cycle
(grace, six failed probes, the stop, a new login: at least about seven minutes) still counts as
quick. When the count reaches `RESTART_BUDGET` (default 5; 0 switches the breaker off) the
start does not log in: phase `needs-human`, event `needs_human` with `data.reason`
`restart_budget_exhausted`, container held.

Found in review (2026-12-05): the first rule counted starts begun within the last 1800 s,
which with a budget of 5 holds only failures less than 360 s apart. Every watchdog cycle is
longer than that, so a Gateway whose API never answered after login would have logged in
without end, one second-factor push about every seven minutes.

- A requested stop (SIGTERM: `docker stop`, `docker restart`, a re-create, a daemon or host
  restart) writes `requested` and so gives the next start a fresh budget. Holding a container
  ends only that way, so the person who looked at it decides when the next login happens.
- A failed preflight counts. A start that fails its preflight while the budget is exhausted is
  held instead of exiting, so a configuration error (L33) stops after the budget instead of
  looping; a secret that arrives late at boot still heals by restart, as today.
- An unreadable line is skipped; a record that cannot be read or written never holds a start
  (a start is held only on positive evidence). Without a writable log volume there is no
  budget (`dirs_not_writable` exits as before).
- The record keeps its last max(100, 2 × `RESTART_BUDGET` + 10) lines, so every budget can be
  reached.
- An epoch must be 1 to 12 digits without a leading zero; any other line is skipped.

### H3: a liveness watchdog for a hung Gateway (on by default)

`liveness.sh` runs beside IBC. While the phase is `logged-in`, after `LIVENESS_GRACE_S`
(default 180) in that phase, every `LIVENESS_INTERVAL_S` (default 30) it runs the TWS API
handshake (`api-handshake.sh`: no client id, no request) with a `LIVENESS_TIMEOUT_S` timeout
(default 5). Any other phase resets it. After `LIVENESS_FAILURES` (default 6, so about three
minutes) consecutive failures it:

1. sets phase `stopping`, but only if the phase is still `logged-in`: the check and the write
   are one step under the phase lock (`phase_write stopping --only-from=logged-in`). Any other
   phase abandons the trip and starts the count over, so a re-login or daily restart that began
   during the last probe is left alone;
2. emits `api_unresponsive` (error, `src` `healthcheck`, `data`: `failures`, `interval_s`,
   `port`);
3. writes the marker `${RUN_DIR}/liveness-tripped` holding the epoch of the last answered
   handshake, or `never`;
4. ends IBC's start script with SIGKILL. Found while building this (2026-12-05): IBC 3.24's
   `ibcstart.sh` starts a new Gateway when the JVM it waits for ends while an autorestart file
   exists (left by the Gateway's daily restart), and it traps TERM only to forward it; ending
   only the JVM would leave a new Gateway under phase `stopping` and an entrypoint that never
   sees IBC end;
5. asks IBC to STOP through the command server and, only if the command was delivered, waits up
   to `LIVENESS_STOP_GRACE_S` (default 60) for the Gateway JVM to end; then sends it SIGTERM,
   then after `LIVENESS_KILL_GRACE_S` (default 30) SIGKILL. Each `pgrep` and `pkill` has a
   timeout, so a process stuck in the kernel cannot hold the watchdog.

The entrypoint's wait for the start script returns at step 4; it sees the marker, waits for the
watchdog to finish step 5 (at most both graces plus 60 s, then it kills the watchdog), and
exits 75 with `cause` `liveness` and `ibc_status` 137 (H1); the end counts against the budget
(H2) with the marker's epoch. `LIVENESS_ACTION=none` (also `off` or `no`, in any case)
switches the watchdog off (the behaviour before this change). The watchdog never answers,
types or bypasses anything; it never acts outside `logged-in`, so it cannot interfere with a
login, a second factor or a daily restart (phase `restarting`).

### A requested stop

The shutdown on SIGTERM (`docker stop`, `docker restart`) uses the same stop sequence: it ends
IBC's start script, asks IBC to STOP (waiting 60 s only if delivered), then sends the JVM
SIGTERM and after 10 s SIGKILL. Found by this change's container test: the old shutdown sent
IBC STOP and TERM, and with an autorestart file present IBC's loop started a new Gateway, so
`docker stop` ended in Docker's kill (exit 137, no `shutdown_complete`).

### Contract

Additive to log contract v2 (documented as a refinement, no existing key, event, phase or path
changed): the new event `api_unresponsive`; optional `data` on `ibc_exited` and on the new use
of `needs_human`; the new preflight check `self_healing`; the state file
`state/restart-budget`; container exit status 75. The schema already accepts any snake_case
event and a flat `data` object, and the Azure "human needed" rule fires on `needs_human`
already. The sidecar did not ignore the new states as first assumed (review, 2026-12-05): it
announced a budget hold as "the second factor was not approved" and a watchdog trip, through
phase `stopping`, as a requested stop; it now names both (`sidecar/`, same pull request).

## Tests

- `tests/bats/unit/restart-budget.bats`: the counting rule (failures in a row, the gap between
  starts, minimum uptime, the watchdog's cycle of about seven minutes, requested stop resets,
  kill without an end line, times that do not add up, unreadable lines, trimming, settings and
  their defaults).
- `tests/bats/unit/liveness.bats`: phase gating, grace, consecutive failures and reset, the
  phase check at the trip, the marker's epoch, the stop sequence and its escalation (STOP not
  delivered, hanging `pgrep`/`pkill`), `LIVENESS_ACTION=none`/`off`/`no`.
- `tests/container/run.sh` with a stand-in `ibcstart.sh` (never contacts IBKR): exit 75 and
  `ibc_exited.data` after an unrequested end; the breaker holding the start after the budget and
  a `docker restart` resetting it; the watchdog stopping a stand-in "logged-in" Gateway
  whose API does not answer, exit 75, `cause` `liveness`, while the stand-in script relaunches
  its JVM like IBC's does (exactly one JVM start proves the script was ended first), the end
  recorded with the start's epoch when the API never answered, and the container's output
  staying JSON only; `docker stop` under the same relaunching stand-in exiting 0 within 25 s
  with one JVM start; a preflight that always fails held after the budget (L33), with no
  credential in the held start's sampler environment.
- A paper qualification of a locally built image (operator-run, ADR 0014).

## Out of scope

Restarting IBC inside the container (it would duplicate the orchestrator and inherit Xvfb and
JVM state); IBC's `RESTART` command on a hang (keeps the session without a second factor, but
never observed on a real session, GW-09); a budget without a writable log volume.
