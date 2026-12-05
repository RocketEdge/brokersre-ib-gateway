# Another session is using this IBKR username

Alert class `existing_session` · default severity error · [all runbooks](../README.md)

## What it means

IBKR reported that the gateway's username is logged in somewhere else as well. IBKR allows one
session per username, so one of the two sessions has to go. What IBC does with IBKR's window is
set by `EXISTING_SESSION_DETECTED_ACTION` ([env-vars](../../env-vars.md)), and IBC logs its
answer as a line ending in `(scenario N)`. The alert fires in two ways:

- **The phase is `existing-session`.** The gateway is logging in and met the other session, it
  gave its session up, or IBC left the choice to a person (`manual`; the gateway may still be
  logged in then, step 3). The API relay is closed.
- **The gateway reported `existing_session` in the last 15 minutes, and the phase is something
  else.** Usually `logged-in`: the gateway was logged in, someone logged in elsewhere with
  its username, and IBC kept the gateway's session and told the other one to exit (scenario 5,
  the image's default `primary`). By IBC's notes on the sequence, IBKR asks the gateway to
  log in again first, so a `relogin_required` event and a short `login` phase (API relay
  closed) may come before it. Trading goes on once the phase is `logged-in` again.

## Check first

Who else uses the username:

- a person in Client Portal or Trader Workstation;
- another gateway: a standby, a second copy of this compose project, a test on a laptop;
- a tool of a vendor or an administrator that logs in with the same username.

`docker compose ... ps` on every host that could run a gateway shows a forgotten copy. Look at
the gateway's events (`events/events.jsonl` on the log volume): `existing_session` every few
minutes means two sessions taking the username from each other in turn.

## What to do

1. End the other session, or decide that it keeps the username and stop this gateway. When the
   gateway kept its session (phase `logged-in`), nothing has to be done on the gateway: find
   who logged in, because a login you did not expect may be a leaked password.
2. For good: give the gateway a username of its own and keep people on another one
   ([going live](../../../README.md#going-live)). A standby gateway needs a second username
   too.
3. When the other session is gone and the phase does not move on by itself, restart the
   gateway once: `docker compose ... restart ib-gateway`. Approve the second factor if IBKR
   asks. Two cases can leave the phase at `existing-session` while the gateway's session works
   ([limitations](../../limitations.md), L09): in `manual` mode a person kept a logged-in
   session, or IBC answered with scenario 3 after a re-login (inferred from its source). No `Login has
   completed` follows in either case, so the phase stays until the next login and the API relay on
   4003/4004 stays closed until then: the restart is the way out there too.

## What not to do

- Do not restart the gateway while the other session is still there: the two sessions end
  each other in turn, and every start is a login.
- Do not start a second gateway with the same username "as a backup".
  `scripts/check-compose-usernames.sh` refuses that for the gateways of one host.

## When it clears

When the phase is no longer `existing-session` and the last `existing_session` event is more
than 15 minutes old. So the alert outlasts a completed login by up to 15 minutes, and after
scenario 5 it clears 15 minutes after the event, whatever a re-login did to the phase in
between.
