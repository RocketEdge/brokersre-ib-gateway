# ADR 0019 — Bounded self-healing: exit 75, a restart budget and a liveness watchdog

- **Status:** Accepted (2026-12-05, owner decision: "H1+H2+H3, the hang watchdog on by
  default"); amends invariant 6 of `CLAUDE.md` ("nothing in this image restarts the Gateway on
  its own") and adds to log contract v2 ([ADR 0006](0006-json-log-contract-and-phase-file.md))
  without changing any existing key, event, phase or path
- **Spec:** [docs/specs/2026-12-05-self-healing.md](../specs/2026-12-05-self-healing.md)

## Context

1. A paper qualification of stable 10.50.1j on 2026-12-05 (`docs/changes.md`) saw IBC end
   about four seconds after a completed login, with status 0. The entrypoint passed IBC's
   status on, so the container ended with 0. Docker's `restart: unless-stopped` restarts any
   exit, but `on-failure` policies (`docker run --restart on-failure`, a systemd unit with
   `Restart=on-failure`, a Kubernetes `restartPolicy: OnFailure`) take 0 for "done": such a
   gateway stays down until a person notices. Why IBC ended is not known; the qualification
   script deleted the evidence (fixed separately, ADR 0014 amendment of 2026-12-05).
2. Nothing bounded the restarts. Every container start is a full IBKR login, on a live account
   with a second-factor push to a phone. A Gateway that logs in and falls over again, a JVM that
   dies at every start, or a preflight that fails every time (L33) loops for ever at Docker's
   pace (its restart delay doubles from 100 ms to one minute and stays there).
3. A hung Gateway was never healed. `HEALTHCHECK_API=handshake` lets the health check see a
   Gateway whose API no longer answers, but Docker only records `unhealthy`; nothing acts on it.
   Invariant 6 said nothing in the image restarts the Gateway on its own, so such a Gateway
   stayed dead.
4. IBC's start script relaunches the Gateway by itself. In IBC 3.24 `ibcstart.sh` (the image's
   `/opt/ibc/scripts/ibcstart.sh`, read 2026-12-05) runs the JVM in a `while :` loop, traps
   TERM only to forward it to the JVM, and after the JVM ends starts a new one when
   `find_auto_restart` finds an autorestart file under the settings path, which the Gateway
   writes for its daily restart. Ending only the JVM is therefore not a stop.

## Decision

All three changes keep the rule that a state that needs a person holds the container
(`hold_for_human`, phase `needs-human`) and never exits into the restart policy.

1. **H1: an unrequested end of IBC exits 75** (EX_TEMPFAIL). When IBC ends, nobody sent
   SIGTERM and the phase is not `needs-human`, the entrypoint exits with 75 whatever IBC's
   status was, so every restart policy starts a new login. A requested stop still exits 0 and
   a failed preflight 1. `ibc_exited` keeps its name, level and message and gains `data`:
   `ibc_status`, `phase`, `uptime_s`, `cause` (`ibc` or `liveness`) and, when the container
   exits, `exit_code`.
2. **H2: a restart budget** (`restart-budget.sh`). Every start records `v1 start <epoch>
   <boot_id>` in `state/restart-budget` on the log volume before anything reaches IBKR; every
   end the entrypoint sees records `v1 end <epoch> <boot_id> <kind>` (`requested`, `ibc`,
   `liveness`, `preflight`). A start counts the **quick failures in a row** before it: walking
   back from the newest earlier start, after the last `requested` end, each start counts while
   it lived less than `RESTART_BUDGET_MIN_UPTIME_S` (600) and began at most
   `RESTART_BUDGET_WINDOW_S` (1800) before the start after it (the newest: before now). The
   walk stops at the first start that lived long, a gap longer than the window, or a start
   whose times do not add up (it began after its successor, or its end is before its start).
   A start's life ends at its own end line, else at the next start (a kill writes nothing),
   else now; a `liveness` end carries the time of the last answered handshake (the start
   itself when none was answered), because a Gateway that stopped answering stopped being
   useful then. At `RESTART_BUDGET` (5; 0 = off) quick failures the start does not log in:
   phase `needs-human`, `needs_human` with `data.reason` `restart_budget_exhausted`,
   credentials dropped, container held. A start held so fails its preflight into the hold too,
   instead of exiting. A requested stop (`docker restart`, a re-create, a daemon or host
   shutdown) records `requested` first in the shutdown, so the next start has a fresh budget:
   the person who looked decides when the next login happens. A record that cannot be read
   never holds a start (held only on positive evidence); it keeps its last
   max(100, 2 × `RESTART_BUDGET` + 10) lines.
3. **H3: a liveness watchdog, on by default** (`liveness.sh`, beside IBC). While the phase is
   `logged-in`, after `LIVENESS_GRACE_S` (180) in that phase, every `LIVENESS_INTERVAL_S` (30)
   it runs the TWS API handshake (`api-handshake.sh`: no client id, no request) with a
   `LIVENESS_TIMEOUT_S` (5) timeout; another phase or one answer starts it over. After
   `LIVENESS_FAILURES` (6) failures in a row it sets phase `stopping` only if the phase is
   still `logged-in` (one step under the phase lock; otherwise the trip is abandoned and the
   count starts over), emits `api_unresponsive` (error, `src` `healthcheck`, `data`: failures,
   interval_s, port), writes `${RUN_DIR}/liveness-tripped` with the epoch of the last answered
   handshake (or `never`), ends IBC's start script with SIGKILL (context 4; SIGKILL because
   the script traps TERM), then asks IBC to STOP and, only if the command was delivered, waits
   `LIVENESS_STOP_GRACE_S` (60); then sends the JVM SIGTERM, waits `LIVENESS_KILL_GRACE_S`
   (30), sends SIGKILL. Every `pgrep` and `pkill` it runs has a timeout. The entrypoint, whose
   wait for the script returns at once, waits for the watchdog to finish (at most both graces
   plus 60 s, then it kills the watchdog), then exits 75 with `cause` `liveness`; the end
   counts against the budget. `LIVENESS_ACTION=none` (or `off`, `no`, in any case) switches
   it off. It never answers, types or bypasses anything and never acts outside `logged-in`,
   so a login, a second factor and a daily restart (phase `restarting`) are left alone.
4. **A requested stop ends IBC's start script first.** The shutdown on SIGTERM uses the
   watchdog's stop sequence (script SIGKILL, STOP, JVM SIGTERM, SIGKILL; graces 60 s and
   10 s). Found by this change's container test: the old shutdown sent IBC STOP and TERM, and
   with an autorestart file present IBC's loop started a new Gateway, so `docker stop` ran
   into Docker's kill (exit 137, no `shutdown_complete`) after a second JVM start.

Invariant 6 now reads: nothing in this image restarts the Gateway on its own, except that the
liveness watchdog may end a logged-in Gateway whose API has stopped answering, and the
container then exits 75 for its restart policy, within the restart budget.

Not done: restarting IBC inside the container (it would duplicate the orchestrator and inherit
Xvfb and JVM state); IBC's `RESTART` command on a hang (keeps the session without a second
factor, but has never been observed on a real session, GW-09); a budget without a writable log
volume (`dirs_not_writable` stops such a start anyway).

## Consequences

Positive:

- A gateway whose IBC ends unasked is restarted under every restart policy, and a gateway that
  keeps failing stops after a bounded number of logins instead of pushing second factors all
  night. This also closes the loop of L33 (a preflight that fails every time).
- A Gateway that hangs while logged in is replaced after about four minutes with the defaults
  (180 s grace only after a login, then six failed handshakes 30 s apart, then the stop).
- Every decision is an event with its reason (`ibc_exited.data`, `api_unresponsive`,
  `needs_human.data.reason`), so an operator can tell the three apart.

Negative:

- More logins than before in two cases: a container under an `on-failure` policy that used to
  stay down after IBC ended with 0 now restarts, and a Gateway whose API is only slow (six
  handshakes in a row slower than 5 s) is ended. On a live account each is a second-factor
  push. The budget bounds both; `LIVENESS_ACTION=none` and a larger `LIVENESS_FAILURES` or
  `LIVENESS_TIMEOUT_S` are the switches.
- One more handshake every 30 s while logged in, beside the health check's every 15 s. A
  handshake has no client id and makes no request, but it is a connection the Gateway logs.
- Any requested stop resets the budget, including a host reboot: a crash loop that a reboot
  interrupts gets five more logins.
- The watchdog has not met a real hung Gateway; the container tests use a stand-in. It reads
  the phase once per tick, so a daily restart that passes through `restarting` and back to
  `logged-in` between two ticks gets no fresh grace period (six failures are still needed).
- The streak rule lets a slow, steady loop through: a failure that recurs less often than
  `RESTART_BUDGET_WINDOW_S`, or a start that lives at least `RESTART_BUDGET_MIN_UPTIME_S`
  before failing, never fills the budget. Each such login waits half an hour or more.
- An orchestrator that restarts unhealthy containers (an autoheal tool, a Kubernetes
  `livenessProbe`) stops a held container with SIGTERM, which records `requested` and gives
  it a fresh budget, so the hold no longer bounds anything (L42).
- Exit 75 is new to anyone who read the container's exit code as IBC's.

## Revisit trigger

A real hang observed and healed (or missed), a false trip on a live Gateway, a crash loop the
budget held or failed to hold, a change to `ibcstart.sh`'s relaunch loop in the IBC fork, or a
Docker or Compose feature that acts on `unhealthy` by itself.
