# The gateway is waiting for a human

Alert class `needs_human` · default severity critical · [all runbooks](../README.md)

## What it means

The gateway's phase is `needs-human`: nothing will change until a person acts. The container
stays up and reports unhealthy on purpose; it does not exit, so a restart policy cannot send
another login. The message names the cause when it is known. There are five:

| Event before the phase | Cause |
|---|---|
| `login_failed_dialog` | IBKR rejected the username or password in this start. |
| `login_rejected_latched` | IBKR rejected these credentials at an earlier start and the secret files have not changed since. This start did not log in at all (the rejected-login latch, [ADR 0016](../../adr/0016-rejected-login-latch.md)). |
| `needs_human` | The second factor was not approved after `TWOFA_MAX_PROMPTS` prompts, or, when that sets no cap, after 3 prompts at the first login of a start within 24 h after IBKR expired the session with no requested stop since ([ADR 0020](../../adr/0020-session-expired-relogin.md)). |
| `needs_human` with `data.reason` `restart_budget_exhausted` | The restart budget held this start ([ADR 0019](../../adr/0019-bounded-self-healing.md)). The message says "the restart budget is exhausted" and names the count of quick failures and the budget. |
| `needs_human` with `data.reason` `relogin_budget_exhausted` | The cap on re-logins after an expired session held this start ([ADR 0020](../../adr/0020-session-expired-relogin.md)): IBKR expired the session once more within 24 hours than the `RESTART_BUDGET_RELOGINS` (2) re-logins allowed, and the watchdog ended each of those Gateways. The message says "IBKR expired the session again" and names the counts. |

**The restart budget.** Every start of the gateway is a login, and on a live account a
second-factor push to a phone. So the gateway counts its **quick failures**: starts since
the last requested stop, begun within `RESTART_BUDGET_WINDOW_S` (30 minutes by default),
that ended within `RESTART_BUDGET_MIN_UPTIME_S` (10 minutes by default). Such a start ended
because IBC ended by itself, because the image's liveness watchdog ended a Gateway whose
API stopped answering, because the preflight failed, or because the container was killed.
A start that finds `RESTART_BUDGET` (5 by default) quick failures before it does not log
in: it holds in `needs-human`. This is not about a second factor and not about the
credentials: a gateway that failed again and again would most likely fail the same way
once more.

The alert is sent again on the escalation channels 10 and 30 minutes after it began.

## Check first

- Which of the events came last:
  `docker compose ... logs --since 2h ib-gateway`.
- The preflight shows the latch and when IBKR refused:
  `docker compose ... run --rm ib-gateway doctor` (check `login_latch`).

For a restart-budget hold:

- What ended the earlier starts. Each start that failed left one of these events on the log
  volume: `ibc_exited` (IBC ended; its `data.cause` is `ibc` when it ended by itself and
  `liveness` when the watchdog ended it), `api_unresponsive` (the watchdog found the API
  not answering) or `doctor_failed` (the preflight stopped the start):
  `docker compose ... exec ib-gateway grep -e ibc_exited -e api_unresponsive -e doctor_failed //var/log/ibgateway/events/events.jsonl`.
- The budget's own record, one line per start and end (times and boot ids only):
  `docker compose ... exec ib-gateway cat //var/log/ibgateway/state/restart-budget`.
- Look for the other alerts of the last hour: [restart_storm](../restart_storm/README.md),
  [gateway_exited](../gateway_exited/README.md), [resource_alert](../resource_alert/README.md).

## What to do

**IBKR rejected the credentials** (`login_failed_dialog` or `login_rejected_latched`):

1. Find out which value is wrong: the username belongs to the trading mode (a paper username
   with `TRADING_MODE=paper`, a live one with `live`), the password is the current one, the
   account is not locked.
2. Write the two secret files again with the commands of the
   [quick start](../../../README.md#1-store-the-two-secrets-as-files). A rewritten file
   releases the latch.
3. Start the gateway anew: `docker compose ... up -d --force-recreate ib-gateway`.
4. Approve the second factor if IBKR asks, and confirm the phase `logged-in`.

Credentials passed as plain variables have no file to rewrite: correct them and start once
with `LOGIN_LATCH=clear`, then remove that setting again.

**The second factor was not approved** (`needs_human`):

1. Make sure the person who approves the prompt is ready.
2. Restart the container: `docker compose ... restart ib-gateway`.
3. Approve the prompt.

**IBKR expired the session again** (`needs_human`, reason `relogin_budget_exhausted`): IBKR
expires a session once a week, so more expiries within a day than the re-logins allowed mean
something else.

1. The watchdog ended each of those Gateways, so their dialogs are gone, and the held start
   never opened one: look at the screenshot taken when each session expired (only with
   `SCREENSHOTS=yes`: `screens/<time>-session_expired.xwd` on the log volume) and at the
   `session_expired` events and the IBC log lines around them:
   `docker compose ... exec ib-gateway grep -e session_expired -e login_completed //var/log/ibgateway/events/events.jsonl`.
   IBKR's weekend maintenance can expire a fresh session again; a line that merely quoted
   IBKR's text is a false match to report.
2. With the person who approves the second factor ready, restart the container:
   `docker compose ... restart ib-gateway`. A requested stop resets the count.

**The restart budget is exhausted** (`needs_human`, "the restart budget is exhausted"):

1. Find the cause from the events above. `doctor_failed` names the setting and its fix;
   `ibc_exited` with an `oom_kill` beside it is memory
   ([resource_alert](../resource_alert/README.md)); repeated `api_unresponsive` is a Gateway
   that hangs after its login ([api_unhealthy](../api_unhealthy/README.md)).
2. Fix it. `docker compose ... run --rm ib-gateway doctor` checks the settings without a
   login.
3. With the person who approves the second factor ready, restart the container:
   `docker compose ... restart ib-gateway`. A requested stop is recorded, so the next start
   has a fresh budget and logs in.

## What not to do

- Do not restart without changing anything. With the latch the gateway holds again without
  a login; without it every restart sends the rejected credentials again, and repeated
  failed logins can lock the account. After a budget hold a restart releases the hold, and
  the loop it stopped starts again.
- Do not set `LOGIN_LATCH=off` to get past this alert, and do not set `RESTART_BUDGET=0` to
  get past a budget hold, or `RESTART_BUDGET_RELOGINS=0` to get past a re-login hold.
- Do not delete `state/login-rejected`, `state/restart-budget` or the log volume to "reset"
  the gateway: the records are what protect the account.
- Do not add a tool that restarts unhealthy containers (an autoheal container, a Kubernetes
  `livenessProbe`). The gateway is unhealthy on purpose in this phase, and such a restart is
  a requested stop: it would reset the budget and start the loop again, with a login each
  time.

## When it clears

When the phase leaves `needs-human`, which takes a new start of the container. A `resolved`
message follows.
