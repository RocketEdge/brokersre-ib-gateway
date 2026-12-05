# The gateway stopped unexpectedly

Alert class `gateway_exited` · default severity critical · [all runbooks](../README.md)

## What it means

The gateway went away without being asked to. One of three things was seen:

- the image's liveness watchdog ended a Gateway whose API had stopped answering (event
  `api_unresponsive` in this start, then the phase `stopping` for up to about 95 seconds,
  then `exited`; `ibc_exited` with `data.cause` `liveness`). The message says "the image's
  liveness watchdog ended a Gateway whose API stopped answering". The watchdog acts only
  while the phase is `logged-in`, after `LIVENESS_GRACE_S` (180 s) in that phase, when
  `LIVENESS_FAILURES` (6) TWS API handshakes 30 s apart failed in a row: about three
  minutes with the defaults ([ADR 0019](../../adr/0019-bounded-self-healing.md));
- the phase is `exited`: IBC ended on its own (`ibc_exited` with `data.cause` `ibc`; IBC's
  own status is `data.ibc_status`);
- the gateway started again with a new boot id although the previous start never logged
  `shutdown_requested`: the container exited (the two cases above), was killed or crashed,
  or the host went down. This is reported for 15 minutes.

In the first two cases the container exits with status **75**, whatever IBC's own status
was, so every restart policy (`restart: unless-stopped`, but also `on-failure`) starts it
again, and that start is a new login. The restart budget bounds this: a start that ended
within `RESTART_BUDGET_MIN_UPTIME_S` (10 minutes) is a quick failure, and a start that finds
`RESTART_BUDGET` (5) of them since the last requested stop, within 30 minutes, does not log
in; it holds and raises [needs_human](../needs_human/README.md) ("the restart budget is
exhausted").

A stop that somebody requested is [gateway_stopped](../gateway_stopped/README.md) instead,
also when it comes while the watchdog is ending the Gateway.

## Check first

- Does the container run, and since when: `docker compose ... ps`.
- The last events before the end: `docker compose ... logs --since 1h ib-gateway`. Look for
  `api_unresponsive`, `ibc_exited` (its `data.cause` and `data.ibc_status`), `oom_kill`,
  `disk_low`.
- Whether the kernel killed it, and how the last run ended:
  `docker inspect --format '{{.State.OOMKilled}} {{.State.ExitCode}} {{.RestartCount}}' <container>`.
  For a container that is not running, exit status 75 is one of the two ends above, 1 a
  start stopped before IBC (a failed preflight, a configuration error), 137 a kill
  ([log contract](../../log-contract.md#container-exit-status)).
- How many quick failures are on record (times and boot ids only):
  `docker compose ... exec ib-gateway cat //var/log/ibgateway/state/restart-budget`.
- Whether the host restarted (uptime, the system log, Windows Update).

## What to do

1. Find the reason before anything else; the first error in the log matters more than the
   last.
2. With the reference compose file (`restart: unless-stopped`) Docker has usually started
   the container again already. That start is a new login: watch for
   [twofa_pending](../twofa_pending/README.md) and approve the prompt.
3. **The watchdog ended it** (`api_unresponsive`). The Gateway hung while logged in and the
   image replaced it. Once is worth a note; again and again is a Gateway that hangs after
   each login: continue on [api_unhealthy](../api_unhealthy/README.md) and
   [resource_alert](../resource_alert/README.md). If the Gateway is only slow to answer
   (a host under load), raise `LIVENESS_FAILURES` or `LIVENESS_TIMEOUT_S`.
4. **IBC ended on its own** (`ibc_exited`, cause `ibc`). Read the raw IBC log of that start
   for its last lines (the commands are in the [index](../README.md#commands-the-pages-use)).
5. If the container does not run, remove the cause and start it when it is safe:
   `docker compose ... up -d ib-gateway`, with the person who approves the second factor
   ready.
6. An out-of-memory kill: continue on [resource_alert](../resource_alert/README.md).

## What not to do

- Do not start it again and again without knowing why it ended: three starts in 30 minutes
  raise [restart_storm](../restart_storm/README.md), every start is a login, and after
  `RESTART_BUDGET` quick failures the gateway holds itself.
- Do not add a tool that restarts unhealthy containers (an autoheal container, a Kubernetes
  `livenessProbe`). The gateway is unhealthy on purpose while it logs in, its own watchdog
  already ends a Gateway that hangs while logged in, and an outside restart is a requested
  stop, which gives the next start a fresh restart budget.
- Do not set `LIVENESS_ACTION=none` to quiet this alert: a hung Gateway then stays hung
  until a person restarts it.

## When it clears

When the gateway has run again for 15 minutes: the start after the end has a new boot id
without a requested stop before it, and that restart is reported for 15 minutes. The
`resolved` message then says only that the gateway runs again; whether it is logged in is
the phase. A container that is not started again keeps the alert active (phase `exited`).
