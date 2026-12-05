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

At every start, before anything reaches IBKR, it counts the **quick failures**: starts after the
last `requested` end, begun within the last `RESTART_BUDGET_WINDOW_S` (default 1800), that
lived less than `RESTART_BUDGET_MIN_UPTIME_S` (default 600). A start's life ends at its `end`
line, else at the next start (a kill leaves no line), else now. When the count reaches
`RESTART_BUDGET` (default 5; 0 switches the breaker off) the start does not log in: phase
`needs-human`, event `needs_human` with `data.reason` `restart_budget_exhausted`, container held.

- A requested stop (SIGTERM: `docker stop`, `docker restart`, a re-create, a daemon or host
  restart) writes `requested` and so gives the next start a fresh budget. Holding a container
  ends only that way, so the person who looked at it decides when the next login happens.
- A failed preflight counts. A start that fails its preflight while the budget is exhausted is
  held instead of exiting, so a configuration error (L33) stops after the budget instead of
  looping; a secret that arrives late at boot still heals by restart, as today.
- An unreadable line is skipped; a record that cannot be read or written never holds a start
  (a start is held only on positive evidence). Without a writable log volume there is no
  budget (`dirs_not_writable` exits as before).
- The record keeps its last 100 lines.

### H3: a liveness watchdog for a hung Gateway (on by default)

`liveness.sh` runs beside IBC. While the phase is `logged-in`, after `LIVENESS_GRACE_S`
(default 180) in that phase, every `LIVENESS_INTERVAL_S` (default 30) it runs the TWS API
handshake (`api-handshake.sh`: no client id, no request) with a `LIVENESS_TIMEOUT_S` timeout
(default 5). Any other phase resets it. After `LIVENESS_FAILURES` (default 6, so about three
minutes) consecutive failures it:

1. emits `api_unresponsive` (error, `src` `healthcheck`, `data`: `failures`, `interval_s`,
   `port`);
2. writes the marker `${RUN_DIR}/liveness-tripped` and sets phase `stopping`;
3. ends IBC's start script with SIGKILL. Found while building this (2026-12-05): IBC 3.24's
   `ibcstart.sh` starts a new Gateway when the JVM it waits for ends while an autorestart file
   exists (left by the Gateway's daily restart), and it traps TERM only to forward it; ending
   only the JVM would leave a new Gateway under phase `stopping` and an entrypoint that never
   sees IBC end;
4. asks IBC to STOP through the command server and waits up to `LIVENESS_STOP_GRACE_S`
   (default 60) for the Gateway JVM to end, then sends it SIGTERM, then after
   `LIVENESS_KILL_GRACE_S` (default 30) SIGKILL.

The entrypoint's wait for the start script returns at step 3; it sees the marker, waits for the
watchdog to finish step 4, and exits 75 with `cause` `liveness` and `ibc_status` 137 (H1); the
end counts against the budget (H2). `LIVENESS_ACTION=none` switches the watchdog off (the
behaviour before this change). The watchdog never answers, types or bypasses anything; it
never acts outside `logged-in`, so it cannot interfere with a login, a second factor or a
daily restart (phase `restarting`).

### Contract

Additive to log contract v2 (documented as a refinement, no existing key, event, phase or path
changed): the new event `api_unresponsive`; optional `data` on `ibc_exited` and on the new use
of `needs_human`; the state file `state/restart-budget`; container exit status 75. The schema
already accepts any snake_case event and a flat `data` object; the sidecar and the Azure pack
ignore unknown events, and the Azure "human needed" rule fires on `needs_human` already.

## Tests

- `tests/bats/unit/restart-budget.bats`: the counting rule (window, minimum uptime, requested
  stop resets, kill without an end line, unreadable lines, trimming, settings and their
  defaults).
- `tests/bats/unit/liveness.bats`: phase gating, grace, consecutive failures and reset,
  the stop sequence and its escalation, `LIVENESS_ACTION=none`.
- `tests/container/run.sh` with a stand-in `ibcstart.sh` (never contacts IBKR): exit 75 and
  `ibc_exited.data` after an unrequested end; the breaker holding the start after the budget and
  a `docker restart` resetting it; the watchdog stopping a stand-in "logged-in" Gateway
  whose API does not answer, exit 75, `cause` `liveness`, while the stand-in script relaunches
  its JVM like IBC's does (exactly one JVM start proves the script was ended first), and the
  container's output staying JSON only.
- A paper qualification of a locally built image (operator-run, ADR 0014).

## Out of scope

Restarting IBC inside the container (it would duplicate the orchestrator and inherit Xvfb and
JVM state); IBC's `RESTART` command on a hang (keeps the session without a second factor, but
never observed on a real session, GW-09); a budget without a writable log volume.
