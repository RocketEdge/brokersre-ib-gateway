# The gateway keeps restarting

Alert class `restart_storm` · default severity error · [all runbooks](../README.md)

## What it means

The gateway container started three or more times within 30 minutes. Every start is a login
attempt, so a loop is more than a nuisance: it can use up login attempts and it asks for a
second factor again and again.

The gateway bounds such a loop itself with its restart budget
([ADR 0019](../../adr/0019-bounded-self-healing.md)). A start that ended within
`RESTART_BUDGET_MIN_UPTIME_S` (10 minutes) is a quick failure; a start that finds
`RESTART_BUDGET` (5) quick failures since the last requested stop, within
`RESTART_BUDGET_WINDOW_S` (30 minutes), does not log in. It holds in the phase
`needs-human` and raises [needs_human](../needs_human/README.md) ("the restart budget is
exhausted"). So this alert can come first, and the hold follows when the loop fits five
quick failures into the 30 minutes. A slower loop (a start every ten minutes, say) never
does: this alert is then the only one. `RESTART_BUDGET=0` switches the budget off; then
nothing in the image stops the loop. Re-logins after an expired session have a cap of their
own, `RESTART_BUDGET_RELOGINS` (2) within 24 hours
([ADR 0020](../../adr/0020-session-expired-relogin.md)), because each lived long.

## Check first

- What restarts it: `docker inspect --format '{{.RestartCount}} {{.State.ExitCode}}' <container>`
  and `docker events --since 1h --filter container=<container>`.
- The usual sources: Docker's restart policy after the gateway exits each time (status 75:
  IBC ended on its own, or the image's liveness watchdog ended a Gateway that hung after
  its login or whose session IBKR expired); a tool that restarts unhealthy containers (the gateway is unhealthy on purpose
  while it logs in); a deployment job that runs repeatedly; a host that reboots.
- The first error of one start, not the last line of the last one:
  `docker compose ... logs --since 1h ib-gateway`. Look for `doctor_failed`, `ibc_exited`,
  `api_unresponsive`, `session_expired_relogin`, `oom_kill`, `dirs_not_writable`.
- How many quick failures the budget has on record (times and boot ids only):
  `docker compose ... exec ib-gateway cat //var/log/ibgateway/state/restart-budget`.

## What to do

1. Stop the loop: `docker compose ... stop ib-gateway`. A container stopped this way is not
   started again by `restart: unless-stopped`.
2. Stop the source too, if it is a tool or a job outside Docker.
3. Fix the first error. A failed preflight names the setting and the fix;
   `docker compose ... run --rm ib-gateway doctor` shows every check without logging in.
4. Start once, with the person who approves the second factor ready:
   `docker compose ... up -d ib-gateway`.

## What not to do

- Do not leave the loop running while you investigate.
- Do not run a tool that restarts unhealthy containers against the gateway (an autoheal
  container, a Kubernetes `livenessProbe`). Its restart is a requested stop, which gives
  the next start a fresh restart budget, so the budget never holds such a loop.
- Do not set `DOCTOR_STRICT=no` to make a failing start pass, and do not set
  `RESTART_BUDGET=0` to get past a hold.

If IBKR rejected the credentials in one of those starts, the gateway holds the later ones in
`needs-human` without logging in (the rejected-login latch), as long as its log volume is a
persistent one.

## When it clears

When fewer than three starts lie in the last 30 minutes.
