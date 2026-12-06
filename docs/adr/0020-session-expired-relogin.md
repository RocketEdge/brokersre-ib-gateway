# ADR 0020 — An expired session is ended for a fresh login (H4)

- **Status:** Accepted (2026-12-06; revised after the design review the same day; the owner
  approved the proposed changes the same day, H4 on by default like H3); amends invariant 6 of
  `CLAUDE.md` once more and adds to log contract v2
  ([ADR 0006](0006-json-log-contract-and-phase-file.md)) without changing any existing key,
  event, phase or path
- **Spec:** [docs/specs/2026-12-06-session-expired.md](../specs/2026-12-06-session-expired.md)

## Context

IBKR invalidates a Gateway's restart tokens every Sunday at 01:00 US/Eastern; the next
authentication of that Gateway fails and it shows a modal dialog that asks for a manual login.
On 2026-12-06 the paper soak sat logged out behind that dialog for 19 minutes while its phase
said `logged-in` and its health check was healthy, until the operator restarted it (spec,
"Problem"). IBC 3.24.2 does not see the dialog's text (Gateway 10.50 moved it from a label to a
text pane), and the image had no rule for it.

## Decision

1. The IBC fork logs the read-only text of a `Gateway` dialog as one line,
   `Gateway dialog text: ...` (release 3.24.2-rocketedge.2): configured user names masked, cut
   before a word, a fixed `unreadable` line instead of any exception (an exception in a window
   handler ends IBC). IBC's own decision stays on the labels, so IBC keeps leaving the dialog
   open: its cold restart has no bound and the same prefix carries reasons a login cannot fix.
   H4 therefore needs IBC 3.24.2-rocketedge.2 or later. With an older IBC only a label echo can
   match (a Gateway that puts the message in a label; Gateway 10.50 does not), so on Gateway
   10.50 the expired Gateway waits at its dialog as before, reported as `unknown_window`.
2. The classifier turns IBKR's expiry text, in any line of IBC's output, into
   `session_expired` (warn). Only from `logged-in`, `login` or `restarting` does it move the
   phase to `login` and leave a marker for the watchdog; a state that waits for a person
   (`needs-human`, `existing-session`, `2fa-pending`, or a start the second-factor cap has
   already held) is left alone. A later completed login removes the marker.
3. The liveness watchdog consumes the marker and, only if the phase is still `logged-in`,
   `login` or `restarting`, ends the Gateway as for a hang (H3): phase `stopping`, event
   `session_expired_relogin`, its own trip marker, IBC's script, the `autorestart` files that
   hold the expired tokens (before and after the stop), STOP, TERM, KILL. The container exits
   75 with the end cause `session_expired` and the restart policy starts a full login.
4. The restart budget records `session_expired` ends apart from the others and allows
   `RESTART_BUDGET_RELOGINS` (default 2) automatic re-logins within 24 h after the last
   requested stop; the start after one more expiry holds: IBKR expires a session weekly, so
   repeated expiries in a day need a person,
   and every re-login of a live account pushes a second factor to a phone. The record keeps
   max(100, 2 × `RESTART_BUDGET` + 10, 2 × `RESTART_BUDGET_RELOGINS` + 10) lines (this extends
   ADR 0019's record). That holds the cap's own starts and ends, not the others between them:
   every other end that was not requested (a quick failure as well as a start that lived
   longer) adds two lines, and enough of them push the day's earliest expiries out of the
   record, so the cap counts fewer expiries and allows more re-logins. With the default caps
   (100 lines, `RESTART_BUDGET` 5, `RESTART_BUDGET_RELOGINS` 2), any 48 ends that were not
   requested between the first and the third expiry of a day let the start after the third log
   in, as long as the restart budget does not hold first (no more than four quick failures in a
   row); measured with the record's own append (re-review N2 and its verification). The cost is
   a re-login more, whose prompts the implicit cap still bounds; no longer record is kept for
   it.
5. `LIVENESS_ACTION=none` switches it off with H3.

Invariant 6 now reads: nothing in this image restarts the Gateway on its own, except that the
liveness watchdog may end a logged-in Gateway whose API has stopped answering, or a Gateway
whose session IBKR has expired (IBC logged IBKR's expiry text while the Gateway was logged in,
logging in or restarting, and no login completed since), and the container then exits 75 for
its restart policy, within the restart budget and its daily cap on such re-logins.

Not done: clicking the dialog's OK and hoping IBC's login handler types the credentials into
the same Gateway (no evidence of what the Gateway shows after OK, nor that IBC would log in
again into a login frame it did not see open; a fresh Gateway is the path ADR 0019 already
bounds); IBC's cold restart (unbounded); an API probe that logs in (needs a client id and
evidence from a live account); a switch for H4 apart from H3.

## Consequences

Positive:

- A weekly expiry costs one full login, started within one watchdog interval (30 s) of the
  dialog, instead of a weekend offline.
- The phase and the health check stop claiming `logged-in` for a logged-out Gateway, and the
  relay closes.
- The rejected-login latch is not set by a later re-login into expired tokens.
- The sidecar, the events and the budget tell an expired session apart from a hung API.

Negative:

- On a live account the login asks for a second factor at whatever hour IBKR's reconnect
  happens (Sunday, often during IBKR's maintenance), not at a planned hour; with the default
  `TWOFA_MAX_PROMPTS=0` the image caps the first login of a start within 24 h after an expiry
  (no requested stop since) at 3 prompts, and only until that login completes; every later
  prompt and any other login's unanswered prompt repeats about every 190 s (the doctor warns).
  A scheduled weekly login, recommended by the design review as the primary fix with H4 as the
  safety net, is a follow-up for the owner.
- It depends on IBKR's English wording, in the sentence case seen on 2026-12-06 (an all-caps
  rendering would not match), and on the Gateway keeping the text in a Swing text component;
  a reworded message or a browser-rendered dialog goes back to `unknown_window` only. A user
  name equal to a word of the message is masked by the fork as `[USERNAME]`, which the pattern
  accepts in place of any word. The first real expiry on the new image is the proof
  ([docs/limitations.md](../limitations.md) L43).
- One more IBC line per `Gateway` dialog in `ibc.log`: Gateway text with the configured user
  names masked, which can still name an account (the log volume's existing exposure, redacted
  on shipping; the events carry fixed text only).
- A login that completes in the milliseconds between the watchdog's taking of the marker and its
  phase write is ended once more (bounded by the cap).

## Revisit trigger

The first real expiry on the new image (healed or missed), a change of IBKR's wording, a
Gateway that renders the dialog differently, a false trip, a hold by the daily cap, or the
owner's choice of a scheduled weekly login.
