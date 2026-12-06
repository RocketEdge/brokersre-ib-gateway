# Spec: a Gateway whose session tokens expired is logged in again (2026-12-06)

Status: proposed by the operator's agent on 2026-12-06 under the owner's standing instruction
to make the image as self-healing as possible ("keep fixing non-stop any problems"); revised the
same day after an independent design review (findings folded in below and listed in
[Review](#review)). The choices marked **owner decision** were approved by the owner the same
day (H4 on by default, like H3). Decision
record: [ADR 0020](../adr/0020-session-expired-relogin.md). Builds on
[ADR 0019](../adr/0019-bounded-self-healing.md) (H1 to H3); this is H4.

## Problem

IBKR invalidates the tokens a Gateway uses to restart without a login every Sunday at 01:00
US/Eastern ([IBKR, auto-restart
considerations](https://www.ibkrguides.com/traderworkstation/auto-restart-considerations.htm)).
The next time such a Gateway has to authenticate (a reconnect after IBKR's weekend
maintenance, or its next daily restart) it cannot, and shows a modal dialog titled
`IBKR Gateway`: "Connection to server failed: The security tokens associated with your login
credentials have expired (routinely) in accordance with our security protocols. Please manually
enter your username and password to access IBKR Gateway."

Seen on the paper soak on 2026-12-06 (gateway image `f344a15`, IB Gateway 10.50.1j, IBC
3.24.2):

| UTC | What happened (evidence) |
|---|---|
| 12:17:53 | API clients get 1100 "Connectivity between IBKR and Trader Workstation has been lost" (soak events); IBC reports the frame `Connecting to server...`, then `Attempt 4: server error, will retry in 4 seconds...` (IBC log) |
| 12:18:18 | IBC reports `detected dialog entitled: IBKR Gateway; event=Opened` and echoes its labels: `IBC: IBKR GATEWAY` and an empty line, nothing else (IBC log). A screenshot of the display shows the message above |
| 12:25:46 | A reconnecting API client gets 10141 "Paper trading disclaimer must first be accepted for API connection." and never a next valid id: the Gateway is logged out (soak events) |
| 12:18 to 12:36 | The phase file still says `logged-in`, the health check is healthy (its handshake does not log in), the liveness watchdog's handshakes are answered: nothing in the image noticed |
| 12:36:34 | The operator restarted the gateway service; the new container logged in with full authentication (`autorestart file not found: full authentication will be required`) and the soak resynced with no lost order |

Why nothing noticed:

1. IBC 3.24.2's `GatewayDialogHandler` handles the dialogs whose title contains `Gateway` that
   no earlier handler claims. It reads only `JLabel` texts, and would cold-restart only when they
   start with `Connection to server failed`. Gateway 10.50 puts that message in a read-only
   `JTextPane` with an HTML editor kit inside a `JOptionPane` (third-party static inspection of
   10.50.1e:
   [IBC-Manager, EXPIRED_SESSION_TOKEN_FIX.md](https://github.com/IBKR-BouncyBot/IBC-Manager/blob/main/docs/EXPIRED_SESSION_TOKEN_FIX.md);
   consistent with our log, where the only labels are the header and an empty one; reported
   upstream unhandled as [IbcAlpha/IBC#360](https://github.com/IbcAlpha/IBC/issues/360) and
   [#361](https://github.com/IbcAlpha/IBC/issues/361)). So IBC logs nothing that names the
   cause and leaves the dialog open.
2. The image's classifier has no row for it, and on the soak's image the dialog's title was on
   the known-window list (main lists only `frame:IBKR Gateway` since review R2, so main would
   at least raise `unknown_window`, a warning nobody acts on).
3. The watchdog's handshake (no client id) and the health check succeed on a logged-out
   Gateway.

Left alone the Gateway stays logged out until a person acts: on the soak for 19 minutes, on a
client for the rest of the weekend. Worse, another integrator saw IBC's re-login handler run
hours later into a username/password error ([IBC-Manager,
ESTABLISHED_SESSION_EXPIRY_FIX.md](https://github.com/IBKR-BouncyBot/IBC-Manager/blob/main/docs/ESTABLISHED_SESSION_EXPIRY_FIX.md),
timeline of 25 October); in this image that line is `login_failed_dialog`, which sets the
rejected-login latch (ADR 0016) and blocks every later start for a fault that is not the
credentials'.

## Design

The one remedy is a fresh Gateway with full authentication (on a live account: one second-factor
prompt, which IBKR requires weekly anyway). The image already has one bounded way to get there:
the watchdog ends the Gateway, the entrypoint exits 75, the restart policy starts a new
container, the restart budget bounds the loop (ADR 0019). H4 adds a second reason for the
watchdog to use it, with its own end cause and its own daily cap.

### L1: IBC fork 3.24.2-rocketedge.2 logs the dialog's text (RocketEdge/ibc#1)

- `SwingUtils.getMessageTexts(Container, String... userNames)` (`getReadOnlyTexts` until the
  fork's review renamed it: editor panes are read whether editable or not; released in
  `3.24.2-rocketedge.2`, which `versions.json` pins): the document text of every
  `JTextComponent` in the window that is not a `JTextField` (so never a `JPasswordField` or a
  `JFormattedTextField`, which hold what a person types) and is either not editable or an editor
  pane (a message pane; that the Gateway marks it read-only is the third party's reading, not
  yet seen); at most 8,192 characters read per component (the read runs on the event thread);
  white space and control characters folded to one space (Unicode line separators included, so
  the text is one log line for every reader); the configured user names masked as
  `[USERNAME]`; empty texts left out; joined with ` | `; at most 1,000 characters, cut before a
  word, never inside one (a cut name or account id would escape every masking).
- `GatewayDialogHandler.handleWindow` logs, after the label echo it logs today, one line
  `Gateway dialog text: <that text>` when the text is not empty. A failure while reading the
  dialog or the user names logs `Gateway dialog text: unreadable (<exception class>)` instead:
  anything a window handler throws ends IBC (`TwsListener`), which would stop a healthy Gateway
  for a log line. The user names are those IBC was configured with (API and FIX); other
  identifiers a dialog shows (an account id) are left to the image's redaction.
- The decision is unchanged: IBC still decides on the labels only, so it still leaves this
  dialog open and starts no cold restart. Why IBC stays passive: `ibcstart.sh` relaunches after
  a cold restart without any cap, and "Connection to server failed" also prefixes reasons a new
  login cannot fix (for example "The specified user has multiple Paper Trading users
  associated with it", [IBC user group, 2025-10-21](https://groups.io/g/ibcalpha/messages?expanded=1&msgnum=2534)),
  so IBC's restart would loop logins without a bound. The image's restart is bounded.
- `JOptionPane.getMessage()` is not read separately: a `String` message is rendered in labels,
  which the echo already logs; a component message is the text pane read above.
- Each modified file carries the GPL section 5(a) change notice; the pull request carries the
  evidence (issues are disabled on the fork); 21 checks in two headless test classes, run by
  `test/run-tests.sh` in `build.yml` and `release.yml`, and 20 mutants each caught. The
  paper-gateway verification FORK.md asks for is the soak's next login on an image with the
  patched `IBC.jar` (one session per username: no separate qualification while the soak is
  logged in); the line itself is verified at the first real expiry after that.

### L2: the image ends the logged-out Gateway (brokersre-ib-gateway)

1. **Pin** IBC `3.24.2-rocketedge.2` in `versions.json` (version and release tag both the tag:
   `release.yml` builds with `-Dver=$GITHUB_REF_NAME`, so the zips are `IBCLinux-<tag>.zip` and
   IBC logs `IBC: version: <tag>`, which the `ibc_version` row still matches). Fix
   `detect-ibc-release.yml`, which looks for `IBCLinux-<upstream>.zip`: it fetches
   `IBCLinux-<tag>.zip`, falls back to the upstream name only for the hand-uploaded
   `-rocketedge.1` (any later release without `IBCLinux-<tag>.zip` fails naming it), sets the
   version to what it found and names the pinned asset in its pull request. Update the fixtures of `readme-versions.bats`. Before the
   pin, the release's Linux zip is compared with upstream's: only `IBC.jar` may differ.
2. **Classify** (`ibc-patterns.tsv`, first row): event `session_expired`, level `warn`, no
   phase in the table (the classifier decides it, step 3), matching any line of IBC's output that
   contains `security tokens associated with your login credentials have expired` (either case
   of the first letter, `[[:space:]]+` between the words): the new line, and the same text in a
   label echo (older Gateways) or in IBC's `Login Error` handler's dump, or on a continuation
   line of a multi-line echo (IBC prefixes only the first line of a message with `IBC:`). The
   `Login Error` dump is HTML that Swing's writer wraps at about 80 columns, so the phrase can
   split there; only the new one-line form is relied on. The phrase is IBKR's statement that the
   session is over; a line that merely quotes it is the accepted risk (one extra login, bounded
   by the daily cap). The event's message is fixed text.
3. **Request** (`classify-ibc-log.sh`, `after_event session_expired`, `session_expired_request`):
   - first, in every phase, a screenshot (`SCREENSHOTS=yes` only, in the background; review
     Y4): the watchdog soon ends the Gateway and its dialog; the background job waits 1 s before
     the copy (re-review F2: IBC logs the text from its window handler, and the dialog is painted
     after the handler returns; a reasoned margin, not a measured one, L43);
   - `phase_write login --only-from=logged-in,login,restarting` (`--only-from` now takes a
     comma-separated list): the Gateway is logged out, so the relay closes and the health check
     is honest again;
   - when that wrote the phase (0) or could not write the file (1), stop waiting for the
     windows already open (the watchdog ends them; the `IBKR Gateway` dialog would otherwise be
     reported as `unknown_window` 10 s later, every week) and write
     `${RUN_DIR}/session-expired` (the epoch of the event); when the phase was anything else (3:
     `needs-human`, `existing-session`, `2fa-pending`, a stop, the test mode), nothing more: a
     state that waits for a person is never turned into an exit (invariant 6), a pending
     second factor is never interrupted, and the dialog, which stays open, is reported as
     `unknown_window` (review nit: the windows were forgotten before the phase check at first).
   - a completed login removes the marker before it writes `logged-in` (`before_phase
     login_completed`, review G1): a login that completed after the expiry (a person at the
     console, IBC's own cold restart on an older Gateway) cancels the request.
   - when the second-factor cap has already held this start (`TWOFA_MAX_PROMPTS`, the
     classifier's `held`), nothing but the event, and a marker an earlier expiry left is
     removed (the hold may have failed to write `needs-human`): the start waits for a person
     and must not be turned into an exit (added in the implementation).
   - a marker that cannot be written prints one line on the classifier's stderr naming the
     path; a phase file that cannot be written is silent (`phase_write` returns 1 without
     printing: bash reports a failed redirect on the old stderr when `2>/dev/null` follows the
     redirect, so every such write in `log.sh`, the classifier and `liveness.sh` groups the
     redirect in braces first).

   The classifier never ends anything itself (invariant 6: one place).
4. **Act** (`liveness.sh`, H4): at every tick, before H3 and without its grace period, when the
   marker exists the watchdog removes it and:
   - moves the phase to `stopping` under the phase lock
     (`phase_write stopping --only-from=logged-in,login,restarting`); when the phase is anything
     else (3), nothing more happens and the watchdog goes on watching; when the file cannot be
     written (1) it goes on, as H3 does;
   - emits `session_expired_relogin` (warn, `src` `healthcheck`);
   - writes `${RUN_DIR}/relogin-tripped` with the current epoch (the session was useful until
     now);
   - ends IBC's start script, removes the `autorestart` files, ends the Gateway with
     `liveness_stop_gateway` (STOP, then TERM, then KILL), and removes the `autorestart` files
     again. The files are those `ibcstart.sh` uses: regular files named `autorestart` exactly one
     directory below `TWS_SETTINGS_PATH` (`find -mindepth 2 -maxdepth 2 -type f`, no `-L`), only
     when the path is set, absolute, not `/` and a directory; a failure is logged and the stop
     goes on. Such a file holds the expired tokens, and a start that found it would launch the
     Gateway without authentication into the same dialog. On 2026-12-06 the file was gone after
     a STOP; the removal before the stop covers a watchdog killed by the entrypoint's cap or by
     Docker's grace period, the one after it the TERM and KILL paths.
   - STOP is IBC's File > Close. The real log of 2026-12-06
     (`tests/fixtures/ibc-real-session-expired.log`, lines 14 to 25) shows it working behind the
     open dialog: `Login has completed: exiting via [File, Close] menu`, then the Gateway's
     `Shutdown progress` dialog, while the `IBKR Gateway` dialog was still open. The fixture ends
     there, so the Gateway's exit is not recorded; TERM after `LIVENESS_STOP_GRACE_S` (60 s) and
     KILL cover a shutdown that does not finish, and the end comes within about 105 s at most,
     inside the entrypoint's cap.
   No grace period: the dialog is IBKR's own statement that the session is over.
5. **End** (`entrypoint.sh`): before IBC starts it removes stale `session-expired` and
   `relogin-tripped` markers, as it does `liveness-tripped` (without a tmpfs, `/run/brokersre`
   survives `docker restart`). When IBC's script ends and `relogin-tripped` exists, it waits for
   the watchdog (the same cap as H3), emits `ibc_exited` with `cause` `session_expired`, records
   a `session_expired` end in the restart budget (useful until the marker's epoch) and exits 75.
6. **Cap** (`restart-budget.sh`): the end kind `session_expired` is new. It counts like every
   end for the quick-failure streak (a session that expires within
   `RESTART_BUDGET_MIN_UPTIME_S` of its start is a quick failure). A second rule bounds
   re-logins that each lived long: `RESTART_BUDGET_RELOGINS=N` (default 2; 0 = off) allows N
   re-logins, and when the `session_expired` ends recorded after the last requested stop and
   within the last 24 h exceed N, the next start holds (phase `needs-human`, `needs_human` with `reason`
   `relogin_budget_exhausted`). IBKR expires a session once a week; repeated expiries in a day
   mean something else (IBKR's weekend maintenance invalidating again, a false match), and every
   re-login of a live account pushes a second factor to a phone. A requested stop resets it, as
   it resets the streak.
7. **Switch**: `LIVENESS_ACTION=none` switches H4 off with H3 (one switch for "the image ends a
   Gateway on its own"; a separate switch is a later option). **Owner decision**: H4 on by
   default, like H3.
8. **Doctor** (`check_self_healing`): WARN when `RESTART_BUDGET_RELOGINS` is invalid or 0, and
   when `TRADING_MODE=live`, H4 is on and `TWOFA_MAX_PROMPTS` is 0 (the default): only the
   first login of a start within 24 h after an expiry is capped, at 3 prompts (review Y3: a
   start whose budget record holds a `session_expired` end within 24 h after the last requested
   stop begins with a cap of 3 unless `TWOFA_MAX_PROMPTS` sets one, whatever ended the starts
   between; re-review F1: the classifier drops that cap at the start's first completed login;
   `config_rendered` reports the cap the start begins with as `twofa_max_prompts`), and every
   later prompt and any other login asks again about every 190 s without end. The
   `LIVENESS_ACTION=none` warning names the expired session too; the PASS text names H4 and the
   cap. Every warning that applies is its own line: an invalid setting no longer hides the
   others (review nit; the checks after it judge the default it falls back to).
9. **Consumers** (log contract invariant 3: every consumer moves with the contract): the
   sidecar's `gateway_exited` rule takes `session_expired_relogin` as a watchdog trip like
   `api_unresponsive`, with its own detail text (`notify/rules.py`; sidecar 0.3.2), so a Sunday
   trip is not `unknown` in phase `stopping`. Texts that say the watchdog acts only over
   `logged-in` or only on a hung API are corrected (`liveness.sh`, `docs/log-contract.md`, the
   `gateway_exited` and `gateway_stopped` runbooks, `scripts/qualify-paper.sh`, the budget hold
   message).

Unchanged: no phase, key, event or path is renamed (log contract v2 grows two events, one
`ibc_exited` cause, one `needs_human` reason and one documented IBC line); IBC answers nothing
on its own; nothing types, bypasses or automates a second factor (the new login asks for it as
usual, constraint C2).

### L3: the BrokerSRE monorepo (after the image change merges)

- `brokersre_common.ib_codes`: classify 10141 (a paper Gateway that is not logged in) instead
  of `UNCLASSIFIED`.
- Vendor the new pattern table (`ibc-patterns.v2.<image sha>.tsv`, `IMAGE_TABLE`) and teach the
  agent's IBC patterns `session_expired`.
- A runbook for the weekly re-authentication: on a live account the operator approves one
  second-factor prompt after IBKR's Sunday expiry.

## Error handling

| Case | Behaviour |
|---|---|
| Marker present, phase `logged-in`, `login` or `restarting` | trip as above |
| Marker present, any other phase | marker removed, no trip, no event; H3 rules apply |
| `session_expired` while `needs-human`, `existing-session` or `2fa-pending` | no phase change, no marker: the event alone tells the operator |
| `session_expired` after the second-factor cap held the start | no phase change, no marker (the classifier's `held`) |
| The marker cannot be written (`RUN_DIR` not writable) | the event and the phase change still happen; one stderr line names the path; no trip |
| A login completes between the event and the tick | `login_completed` removed the marker: no trip. Residual race: a login that completes in the milliseconds between the watchdog's removal of the marker and its phase write is ended (one extra login, bounded by the cap) |
| The phase file cannot be written (full log volume) | the marker is still written (it is on `RUN_DIR`) and the trip still runs |
| Marker cannot be removed (read-only `RUN_DIR`) | the trip still runs once: the phase guard can succeed only once per start |
| The stop's STOP is refused, or the shutdown it starts behind the dialog does not finish | TERM, then KILL, as in H3 |
| `TWS_SETTINGS_PATH` unset, relative, `/`, not a directory, or the removal fails | nothing removed (a warning names the path problem); a relaunch into the dialog is caught by the next trip and bounded by the cap |
| IBC's own cold restart on an older Gateway (the phrase in a label) races H4 | one or two logins, both bounded (`login_completed` usually cancels H4 first) |
| The new start's login fails | the existing paths (`login_failed_dialog` and the latch, the second-factor cap, the budget) |
| A third H4 end within 24 h (default `RESTART_BUDGET_RELOGINS=2`) | the next start holds (`relogin_budget_exhausted`); after one or two the start logs in again |
| `LIVENESS_ACTION=none` | no watchdog: the event and phase `login` still tell the operator; the dialog stays |

## Testing

- IBC fork: 21 headless checks and 20 mutants (RocketEdge/ibc#1); green `build.yml`.
- bats, `log.sh`: `--only-from` with a list writes from each listed phase and refuses others; a
  single phase still works.
- bats, classifier: the real lines of 2026-12-06 (fixture without identifiers) give no
  `session_expired` (today's IBC logs no cause); the same lines plus the new IBC line give one
  `session_expired`, phase `login`, the marker and no `unknown_window`; the text in a label echo,
  a bare continuation line and a one-line `Login error message:` dump match too; text that only
  resembles it does not; from `needs-human`, `existing-session` and `2fa-pending` no phase
  change and no marker; a later `login_completed` removes the marker.
- bats, watchdog: marker and phase `logged-in`, `login` or `restarting` trip (event, phase
  `stopping`, `relogin-tripped` with the epoch, start script ended, stop called, marker gone,
  autorestart files one level deep removed before and after the stop, deeper ones and symlinks
  kept, nothing removed for a bad path); marker with each other phase does not trip and is
  consumed; no marker leaves H3 unchanged; H4 needs no grace period; `LIVENESS_ACTION=none`
  never starts the watchdog.
- bats, budget: `session_expired` ends count in the streak; at N and N+1 ends within 24 h (N = 1
  and the default 2) the cap lets N re-logins through and holds after N+1, an end more than 24 h
  old does not count, a requested stop resets; `RESTART_BUDGET_RELOGINS=0` never
  holds; invalid values fall back.
- bats, entrypoint and doctor: stale markers removed before IBC starts; `relogin-tripped` gives
  cause `session_expired`; the doctor's new warnings.
- pytest, sidecar: `session_expired_relogin` of this boot makes `gateway_exited` active with its
  own detail and `gateway_stopped` inactive in `stopping`; one of an earlier boot or before a
  `shutdown_requested` does not.
- Container test (`tests/container/run.sh --only self-healing`): an IBC stand-in mode
  `session-expired` logs in, writes an autorestart file, prints the new IBC line; the container
  exits 75 with `session_expired`, `session_expired_relogin`, `ibc_exited` cause
  `session_expired`, a `session_expired` end in the budget, and the autorestart file gone.
- Soak: the paper soak runs the new image, with `SCREENSHOTS=yes`, before the next expiry
  (2026-12-13 01:00 US/Eastern = 06:00 UTC = 14:00 SGT); someone watches it then; that expiry is
  the end-to-end proof, recorded in `docs/changes.md`.

## Out of scope (follow-ups)

- A scheduled weekly full login shortly after 01:00 US/Eastern on Sunday, so that a live
  account's prompt comes at a planned hour and the expiry is met before IBKR's reconnect, with
  H4 as the safety net (the roadmap's WEEKLY-REAUTH, driven by the image, not IBC's
  `ColdRestartTime`). The design review recommends it as the primary fix. **Owner decision.**
- An API-level "logged in?" probe (a request that only a logged-in Gateway answers): catches
  any logged-out state whatever the dialog says, but needs a client id and evidence of what a
  logged-out live Gateway answers.
- A switch for H4 apart from H3.
- Offering the IBC patch to the IBC user group (FORK.md) is the owner's call.

## Review

The design review of the first version (2026-12-06; approve with changes) found, and this
version answers:

| # | Finding | Answer |
|---|---|---|
| 1 | Critical: L1 could throw out of a window handler, which ends IBC; a configured username could reach the log | L1: catch with a fixed line, username masking, word-boundary cut, Unicode folding, per-component read cap |
| 2 | The sidecar would read the H4 trip as unknown in `stopping`; texts said the watchdog acts only over `logged-in` | L2 step 9 |
| 3 | Long-lived re-logins were never held; one budget kind hid H4 | L2 steps 5, 6 and 8 |
| 4 | Phase `login` from the table overwrote `needs-human` and turned it into an exit | L2 step 3 (no phase in the table; an allow-list) |
| 5 | Detection rests on one unverified reading of the dialog | editor panes read even when editable; `SCREENSHOTS=yes` and a watcher at the expiry; the weekly login as a follow-up |
| 6 | A failed phase write lost the trip | the marker does not depend on it |
| 7 | Autorestart removal: mirror IBC exactly, guard the path, remove before the stop too | L2 step 4 |
| 8 | Matching across white space and wrapped dumps; the double login; `unknown_window` every week | L2 steps 2 and 3, error table |
| 9 | STOP behind the modal dialog | L2 step 4 (expected TERM path, unobserved) |
| 10 | Release naming, `detect-ibc-release.yml`, fixtures, zip comparison | L2 step 1 |
| 11 | One switch for H3 and H4 | kept for v1; follow-up |
