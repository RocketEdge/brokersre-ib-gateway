# Log contract v2 (authoritative copy)

Consumers: a sidecar that shares the log volume, a log shipper, the BrokerSRE agent
(`RocketEdge/brokersre`) and anyone who reads `docker logs`. A change to a key, an event name,
a level, a phase, a path or what an event means is a new contract version, announced in
`docs/changes.md` before an image carrying it is tagged `stable`. A change to which line of
IBC's output carries an event, or to when `unknown_window` fires, that keeps every name and
meaning is a dated refinement of the version, listed below. Decision record: [ADR 0013](adr/0013-log-contract-v2-needs-human-gated-relay.md).

**What changed from v1** (a v1 reader that ignores unknown keys keeps working):

- every event is also written to `events/events.jsonl` on the volume, and gains `boot_id`,
  `seq` and, for a few events, `data`;
- new phase `needs-human`; new events (table below); new event sources `doctor` and `metrics`;
- `metrics/metrics.jsonl` (resource samples);
- every log file on the volume is size-capped and rotated;
- the relay on 4003/4004 listens only while the phase is `logged-in`.

**Refined on 2026-11-16 without a new version** (no key, event or phase changed):
`unknown_window` is raised when an unknown window has stayed open for
`UNKNOWN_WINDOW_GRACE_S` seconds, no longer the moment it opens. A reader that reacts to
the event gets it about 10 seconds later by default (up to a second later while lines of
IBC that are already waiting are read first), and no longer for a window that IBC or the
Gateway dealt with.

**Refined on 2026-12-05 without a new version** (bounded self-healing,
[ADR 0019](adr/0019-bounded-self-healing.md); no existing key, event, phase or path changed,
everything below is an addition a reader may ignore):

- the new event `api_unresponsive` (error, source `healthcheck`) from the liveness watchdog;
- `ibc_exited` gains `data`, and `needs_human` has `data` when the restart budget holds a start
  (table "Self-healing" below);
- the new state file `state/restart-budget`;
- the new preflight check `self_healing` (list of check names below);
- a third writer of the phase file: the liveness watchdog writes `stopping`, and only over
  `logged-in` (section "Phase file");
- the container exits with **75** when IBC ended and nobody asked for it (it used to pass IBC's
  own status on, often 0); see "Container exit status".

**Refined on 2026-12-06 without a new version** (a session IBKR expired,
[ADR 0020](adr/0020-session-expired-relogin.md); no existing key, event, level, phase token or
path changed, everything below is an addition a reader may ignore):

- the new event `session_expired` (warn, source `ibc`), classified from the line the IBC fork
  logs for the Gateway's dialog (`IBC: Gateway dialog text: ...`, IBC `3.24.2-rocketedge.2` and
  later) when IBKR has expired the session's tokens; the classifier moves the phase to `login`
  when it was `logged-in`, `login` or `restarting`;
- the new event `session_expired_relogin` (warn, source `healthcheck`): the liveness watchdog
  ends that Gateway so that the container's restart policy starts a new login with full
  authentication; `ibc_exited` then has `cause` `session_expired`, and the restart budget
  records the end with kind `session_expired`;
- `needs_human` has the new `data.reason` `relogin_budget_exhausted` when IBKR
  expired the session more often within 24 h than `RESTART_BUDGET_RELOGINS` allows re-logins
  (`N` allows `N`; the start after the (N+1)-th expiry holds);
- the watchdog now writes `stopping` over `login` and `restarting` too, for this trip only
  (section "Phase file"); two run-directory markers, `session-expired` and `relogin-tripped`;
- `config_rendered` and `config_custom` have the new `data` key `twofa_max_prompts`: the
  second-factor prompt cap this start's classifier begins with, `TWOFA_MAX_PROMPTS` when it sets
  one, else `3` when the restart budget's record holds a `session_expired` end within the last
  24 h after the last requested stop (a re-login after an expired session, or a start that
  follows one within the day), else `0` (no cap); an implicit `3` applies until the start's
  first completed login only, then `TWOFA_MAX_PROMPTS` applies as set; the key is absent when
  the entrypoint set no cap.

**Refined again on 2026-12-05 without a new version** (window titles; no key, event, level,
phase, path or meaning changed):

- `existing_session` and `relogin_required` come from the lines IBC's handlers log for the
  dialog (`... (scenario 1)` to `(scenario 6)`, and `Re-login to session`) instead of the
  dialog's title: a few milliseconds later, and whatever the Gateway puts around the title or
  however it cases it. IBC recognises its windows by a title that contains a text, case
  ignored; the Gateway decorates titles with the account id. Before, a decorated or
  differently cased dialog that IBC answered gave **no event at all**: the dialog matched no
  row, and IBC closed it within the grace period;
- `twofa_dialog` and `login_failed_dialog` match their text anywhere in the title;
- `known-windows.txt` lists only windows that may stay open past the grace period with nobody
  having to act. Windows IBC answers at once are no longer listed (an answered one closes and is
  never reported; one still open is a window IBC failed to answer), nor windows that wait for a
  person: a *dialog* or *frame* left open with the title `Login Error`, `Re-login is required`,
  `Existing session detected`, `Tip of the Day`, `Cryptocurrency order confirmation`, `Order
  Preview`, `NSE Compliance`, `Password Notice`, `Trades`, a frame titled `Unrecognized Username
  or Password`, and a dialog titled `Login` or `New Login` are now reported as `unknown_window`;
- the list's lines are for frames, except `Shutdown progress`, the one dialog known to stay open:
  a *dialog* left open under a Gateway title (`IBKR Gateway`, any title ending in `Gateway`,
  `IBKR Trader Workstation`), without a title, or with a start-up title (`Connecting to
  server ...`) is now reported, and so is the configuration dialog (`... Trader Workstation
  Configuration ...`) and a `Security Code Card Authentication` window of either kind. Every
  such dialog in the real logs closed within the second it opened. IBC passes a dialog whose
  title contains `Gateway` to a handler that leaves it for a person unless it reports a failed
  connection to the server.

**Corrected on 2026-12-05 without a new version** (no key, event name, level, phase token or
path changed; the phase file now says what its table below defines):

- `existing_session` no longer changes the phase when IBC keeps this gateway's logged-in
  session and tells the other session to exit (`(scenario 5)`, the image's
  `ExistingSessionDetectedAction=primary` while logged in). The phase stays `logged-in`, so the
  API relay stays open; before, it showed `existing-session` and the relay stayed closed until
  the next login, because IBC's login state does not change there and IBC logs no `Login has
  completed`. A reader that alerted on the phase also needs the event for this case (the
  sidecar does from 0.3.1, and so does the Azure pack's health rule);
- `ibc_version` requires IBC's own `IBC: version: <number>`, with nothing after the number.
  IBC echoes the label text of a dialog whose title contains `Gateway` right after the `IBC:`
  prefix, and a text beginning with `version` counted as a new IBC: the phase became `login`
  and every wait for a window ended.

## Events: one JSON object per line, on stdout and in `events/events.jsonl`

```json
{"ts":"2026-11-12T01:02:03.456Z","src":"ibc","level":"info","event":"login_completed","msg":"login_completed","boot_id":"0123456789abcdef","seq":17}
```

Schema: [`schemas/log-event.v2.schema.json`](../schemas/log-event.v2.schema.json)
(v1: [`log-event.v1.schema.json`](../schemas/log-event.v1.schema.json)).

| Key | Meaning |
|---|---|
| `ts` | UTC, ISO-8601 with milliseconds |
| `src` | `entrypoint`, `ibc`, `xvfb`, `vnc`, `socat`, `healthcheck`, `doctor`, `metrics` |
| `level` | `info`, `warn`, `error` |
| `event` | snake_case name (tables below) |
| `msg` | text for a person. Never a raw IBC or Gateway line, never a credential |
| `boot_id` | 16 hex characters: one container start. Also in `state/boot_id` |
| `seq` | 1, 2, 3 … per `boot_id`, across every process of the container. Not given twice in one boot unless the counter file is behind the file (its writes failed since the newest `seq` it holds, or it was lost, emptied or damaged) and none of the last 8 lines of `events.jsonl` (else `events.jsonl.1`) is a complete line of the boot: appends cut short or damaged lines in a row, eight with lines far below `LOG_MAX_BYTES`, as few as two when every event rotates the file. A gap means an event that did not reach `events.jsonl` as a line of its own: printed on stdout without `seq`, or not at all when the writer was killed between counter and append. An event can also miss the file without a gap (while the counter cannot be written, the next event takes its `seq`), so `seq` cannot prove that nothing was lost. Images built from brokersre-ib-gateway `main` up to `cc6c97a` repeat a `seq` when the counter write fails and restart at 1 when the counter is lost or emptied: never deduplicate by `seq` |
| `data` | optional flat object of strings (see the schema); never a credential, username or full account id |

The two copies are the identical line, with one exception: an append cut short just before its
own newline is completed by the newline the next event writes first, so that event is in the
file with `seq` while stdout printed it without, and with a later `ts`. The stdout line is never lost: when the volume cannot be
written, the event is printed without `seq` (and without `boot_id` when none is known yet). A
path on the writer's way that is not a regular file (a FIFO, for one) counts as not writable and
is never opened, so it never blocks an event: at `events/.lock` or `state/boot_id` the event is
printed without `seq`; at `events/events.jsonl` it is printed without `seq` and leaves a gap, as
a failed append does; one at the counter's temporary path (or a symlink there) is removed, and
one that cannot be removed costs the counter write, not the event, as a failed counter write
does. A reader must ignore keys
and events it does not know.

### Events of the entrypoint and its helpers

`container_start` (data: versions, channel, mode, instance), `config_rendered` and
`config_custom` (data: `config_hash`, a fingerprint of the non-secret configuration, and
`twofa_max_prompts`, the second-factor prompt cap this start's classifier begins with; an
implicit cap, set when `TWOFA_MAX_PROMPTS` sets none, applies until the first completed login),
`config_missing`, `config_conflict`, `config_invalid`, `secret_unreadable`, `dirs_not_writable`,
`jts_ini_written`, `jts_ini_kept` (jts.ini already has `TimeZone=` `TIME_ZONE`),
`jts_ini_time_zone_set` (data: `from`, `to`; an existing jts.ini took the zone of this start;
`from` is empty when it had none and `unrecognised` when the old value was no zone id),
`jts_ini_time_zone_skipped` (warn; `TIME_ZONE` is empty or no zone id, jts.ini is a link that
leads nowhere, or it could not be read, written or replaced: an existing jts.ini keeps its
TimeZone, a new one gets an empty value or, when it could not be written, IBC writes its own
minimal one), `xvfb_started`, `xvfb_failed`, `vnc_disabled`, `vnc_enabled`,
`socat_started`, `relay_opened`, `relay_closed`, `relay_refused` (warn; data: `count`,
`last_peer`, `allow`; a peer outside `RELAY_ALLOW_CIDR` was closed; at most one event per
`RELAY_REFUSED_REPORT_S` after the first, and `count` is a lower bound),
`relay_log_unwritable` (warn; the allowlist applies but refusals cannot be reported),
`ibc_starting`, `ibc_not_launched`, `ibc_exited`, `needs_human`, `shutdown_requested`,
`shutdown_complete`.

Screenshots (opt-in, `SCREENSHOTS=yes`; source `xvfb`): `screenshot_saved` (info; data:
`file` relative to the log volume, `reason`, `bytes`) for every picture of the Gateway's
screen saved to `screens/`, taken after `unknown_window`, after `login_stalled`, at
`session_expired` (reason `session_expired`, before the watchdog ends the Gateway) and on
request; `screenshot_failed` (warn) when the copy could not be written;
`screenshots_unavailable` (warn) when the framebuffer file could not be set up at start. No
event ever carries the picture or a window title.

Rejected-login latch ([ADR 0016](adr/0016-rejected-login-latch.md)):

| Event | Level | Source | When |
|---|---|---|---|
| `login_latch_set` | warn | `ibc` | right after `login_failed_dialog`: the rejection was recorded in `state/login-rejected` |
| `login_rejected_latched` | error | `entrypoint` | at a start: IBKR rejected these secret files before and they have not changed. No login is attempted, phase `needs-human`, the container stays up |
| `login_latch_cleared` | info | `entrypoint` or `ibc` | the record was removed: a secret file was rewritten, `LOGIN_LATCH=clear` is set, or a login completed |
| `login_latch_unreadable` | warn | `entrypoint` | a record that could not be read was removed; the start continues |

Self-healing ([ADR 0019](adr/0019-bounded-self-healing.md)):

| Event | Level | Source | When and `data` |
|---|---|---|---|
| `ibc_exited` | warn | `ibc` | IBC ended (unchanged name, level and message). `data`: `ibc_status` (IBC's own exit status; 137 when the watchdog ended it), `phase` (the phase at that moment), `uptime_s` (seconds since this container start), `cause` (`ibc`: it ended by itself; `liveness`: the watchdog ended a hung Gateway; `session_expired`: the watchdog ended a Gateway whose session IBKR expired, ADR 0020) and, when the container then exits, `exit_code` (`75`). Without `exit_code` the phase was `needs-human` and the container is held |
| `api_unresponsive` | error | `healthcheck` | the liveness watchdog found a logged-in Gateway whose API missed `LIVENESS_FAILURES` handshakes in a row and is ending it. `data`: `failures`, `interval_s`, `port`. An `ibc_exited` with `cause` `liveness` follows |
| `session_expired_relogin` | warn | `healthcheck` | the liveness watchdog read the classifier's `session_expired` marker and is ending the Gateway whose session IBKR expired ([ADR 0020](adr/0020-session-expired-relogin.md)), from phase `logged-in`, `login` or `restarting` (any other phase abandons the trip). An `ibc_exited` with `cause` `session_expired` follows, and the container exits 75 for a new login with full authentication |
| `needs_human` | error | `entrypoint` | (one more use of the existing event) a start held by the restart budget: no login is attempted, phase `needs-human`, the container stays up. `data`: `reason` (`restart_budget_exhausted`), `quick_failures`, `budget`, `window_s`, `min_uptime_s`; or, when IBKR expired the session more often within 24 h than `RESTART_BUDGET_RELOGINS` allows re-logins (`N` allows `N`), `reason` (`relogin_budget_exhausted`), `relogins` (the `session_expired` ends counted, one more than `budget`), `budget` (the re-logins allowed), `window_s` (`86400`). A requested stop (`docker restart`) releases it |

### Events of the break-glass console (`src` = `vnc`)

The console is off unless a VNC password is set ([console.md](console.md)). A person looks and
acts there; these events record that someone did.

| Event | Level | When | `data` |
|---|---|---|---|
| `vnc_disabled` | info | at start, no VNC password set | |
| `vnc_enabled` | warn | at start, x11vnc started on `127.0.0.1:5900` | `view_only` (`yes` or `no`) |
| `vnc_client_connected` | warn | x11vnc accepted and authenticated a VNC client | `client_ip`, `client_id`, `clients` (connected now), `view_only` |
| `vnc_client_disconnected` | info | that client left | `client_ip`, `client_id` (the same as in its `vnc_client_connected`), `clients`, `session_s` (length of the session in seconds) |
| `config_invalid` | error | a VNC password is set and `VNC_VIEW_ONLY` is neither `yes` nor `no`; the container exits 1 before any login | |

A connection that never authenticated (a wrong password, a port probe) is no session and no
event. A session that is still open when the container stops has no `vnc_client_disconnected`:
x11vnc is ended with the other helpers, and `shutdown_requested` is what follows the
`vnc_client_connected` (observed 2026-11-12). A value the hook cannot verify is `unknown`
(`client_ip`, `view_only`) or absent (`client_id`, `clients`, `session_s`); nothing a client
can shape is echoed. The events carry no password and no username.

### Events classified from IBC's output (`rootfs/etc/brokersre/ibc-patterns.tsv`)

| Event | Level | Phase set | Source line pattern | Evidence |
|---|---|---|---|---|
| `session_expired` | warn | `login`, set by the classifier and only over `logged-in`, `login` or `restarting` (no phase in the table) | any line that contains `security tokens associated with your login credentials have expired` (either case of the first letter and every other letter as seen on 2026-12-06, so an all-caps rendering does not match; any white space between the words; `[USERNAME]`, the fork's mask of a configured user name, in place of any one word): IBKR's text in the line the IBC fork logs for a Gateway dialog (`IBC: Gateway dialog text: Connection to server failed: The security tokens ...`, IBC `3.24.2-rocketedge.2` and later), and the same text in a label echo or a continuation line. H4 needs that IBC: with an older one only a label echo can match (a Gateway that puts the message in a label; Gateway 10.50 does not). Unless the prompt cap holds the start, it leaves the marker `/run/brokersre/session-expired` for the liveness watchdog (`session_expired_relogin`); IBC 3.24.2 itself logs only the dialog's labels, so its dialog stays an `unknown_window` | real log of the dialog, 10.50.1j (2026-12-06 UTC); the fork's line from its source |
| `twofa_initiated` | warn | `2fa-pending` | `IBC: Second Factor Authentication initiated` | IBC source |
| `twofa_dialog` | warn | `2fa-pending` | `detected dialog\|frame entitled: <title containing Second Factor Authentication>; event=Opened\|Activated` | IBC source |
| `twofa_timeout` | warn | `login` | `IBC: Re-login after second factor authentication timeout in` | IBC source |
| `login_completed` | info | `logged-in` | `IBC: Login has completed` at the end of the line (IBC's stop message `Login has completed: exiting via ...` is not a login) | real log, 10.50.1g (2026-11-15 UTC) |
| `login_failed` | error | `login` | `IBC: Login failed` | IBC source |
| `login_failed_dialog` | error | `needs-human` | `detected dialog entitled: <title containing Unrecognized Username or Password>; event=Opened` | real log, 10.50.1g (undecorated title) |
| `existing_session` | warn | `existing-session`; none for scenario 5 | `IBC: <message> (scenario N)`, N from 1 to 6: the line IBC logs for each `Existing session detected` dialog it recognises, saying how it answers (1: it leaves the choice to a person, `ExistingSessionDetectedAction=manual`; 5: this gateway is logged in and keeps its session, so the phase stays `logged-in`); the dialog's own reports are no event | IBC source |
| `relogin_required` | warn | `login` | `IBC: Re-login to session` (the whole message), which IBC logs once for each `Re-login is required` dialog it recognises, before it clicks `Re-login`; the dialog's own reports are no event. The phase returns to `logged-in` with IBC's next `Login has completed`; IBC's source does not say whether a re-login returns its login state to `LOGGED_IN`, and no real log has shown it yet ([limitations](limitations.md), L09) | IBC source |
| `daily_restart` | info | `restarting` | `autorestart file found at <path>: authentication will not be required`, a line of IBC's start script without timestamp or `IBC:` prefix | real log, 10.50.1j (2026-12-05 UTC) |
| `login_dialog` | info | `login` | `IBC: Login dialog WINDOW_OPENED` | real log, 10.50.1g |
| `ibc_version` | info | `login` | `IBC: version: <number>` and nothing after it (Gateway text that IBC echoes after the `IBC:` prefix and that begins with `version` is no new IBC) | real log, 10.50.1g |
| `unknown_window` | warn | (none) | a window whose title is in neither this table nor `known-windows.txt` has stayed open for `UNKNOWN_WINDOW_GRACE_S` seconds (default 10; `0`: reported the moment it opens). What ends the wait without an event: IBC reports the window closed (of several waiting windows with one title, the newest counts as the one that closed), a new IBC starts (its `version` line: the Gateway process was replaced), or IBC's output ends. A frame whose title ends with an ellipsis is a start-up step, never unknown | real: the paper-account `Warning` that IBC accepts after every paper login is gone after 0.3 s and is not reported (`tests/fixtures/ibc-real-paper-login.log`); the frame `<account id> Exit Session Setting` that the Gateway shows for about 4.5 minutes before its daily restart is a known window (`tests/fixtures/ibc-real-paper-daily-restart.log`), its `Restart in progress` dialog deliberately is not. The list holds only windows that may stay open past the grace period with nobody having to act (2026-12-05): a window IBC answers at once is never listed, so one IBC failed to answer is reported |
| `needs_human` | error | `needs-human` | more than `TWOFA_MAX_PROMPTS` second-factor prompts without a login (off by default), or, when that sets no cap, more than 3 before the first completed login of a start within 24 h after a `session_expired` end with no requested end since (`config_rendered` `data.twofa_max_prompts`) | IBC source |

"Real log" means the line was seen in this image's IBC output and is covered by
`tests/fixtures/ibc-real-failed-login.log` (a rejected login, 2026-11-11) or
`tests/fixtures/ibc-real-paper-login.log` (two completed paper logins, 2026-11-15 UTC) or
`tests/fixtures/ibc-real-paper-daily-restart.log` (a scheduled daily restart of a logged-in paper
session, 2026-12-05 UTC).
"IBC source" means the exact text IBC 3.24.2's code logs, not yet confirmed by a real log:
the paper login asked for no second factor, and no session has met a competing session yet ([limitations](limitations.md), L01). IBC reports every window as `event=Opened`, then
`Activated`, then `Focused`; dialog rows match `Opened` only, so one dialog is one event.
IBC recognises the windows it handles by a title that contains a text, case ignored
(`SwingUtils.titleContains`), and the Gateway decorates some titles with the account id and
the trading mode (`<account id> Exit Session Setting (Simulated Trading)`, real log of
2026-12-05). So a window IBC handles is classified from the line IBC's handler logs for it
(`twofa_initiated`, `existing_session`, `relogin_required`), never from its title. The two rows
that still read a title (`twofa_dialog`, and `login_failed_dialog` for the Gateway's own dialog,
which no IBC handler touches) match their text anywhere in it, with regard to case. A window that
no row classifies, whose title is not on the list of windows that may stay open
(`known-windows.txt`, whose lines are for frames unless a dialog of the title is known to stay
open) and that is still open after the grace period is reported (`unknown_window`), however its
title is decorated or cased.
`twofa_dialog` may never appear with Gateway 10.16 and later: according to IBC's source the
login frame itself turns into the prompt there and only `twofa_initiated` is logged. Count
prompts by `twofa_initiated`.

### Events of the preflight (`src` = `doctor`)

| Event | Level | When |
|---|---|---|
| `doctor_ok` | info | once after the preflight when no check failed; msg `preflight passed: <n> passed, <n> warned, <n> skipped` |
| `doctor_failed` | error (warn with `DOCTOR_STRICT=no`) | once per failed check, which means a condition under which the gateway cannot work; msg `<check>: <detail> (fix: <fix>)`; the container exits 1 unless `DOCTOR_STRICT=no`. Never emitted for a defect of the preflight itself |
| `doctor_warning` | warn | once per warning of a check other than `ignored_variables` (for example a `TIME_ZONE` that cannot be verified, a heap above 75 % of the memory limit, free disk below `DISK_MIN_FREE_PCT`), once per check that crashed, and once when the preflight could not run at all. Never stops a start |
| `config_deprecated` | warn (error with `STRICT_ENV=yes`) | once per ignored or unknown variable; msg `ignored_variables: <NAME> is ignored: <reason> (fix: <replacement>)` |

Check names: `trading_mode`, `credentials`, `secret_values`, `login_latch`,
`auto_restart_time`, `restart_window`, `time_zone`, `ignored_variables`, `writable_dirs`,
`heap_vs_memory`,
`read_only_api`, `relay_exposure`, `disk_space`, `self_healing`, and with `--online`
`ibkr_reachable`.
`doctor --json` prints one document:
`{"schema":"brokersre.doctor.v1","result":"pass|warn|fail","checks":[{"name","status","detail","fix"}]}`.
Exit statuses of `doctor`: 0 no check failed, 1 a check failed, 2 usage error, 70 doctor itself
aborted. At a container start it also writes its verdict (`fail`, `warn` or `pass`) to
`${DOCTOR_RESULT_FILE}`; the entrypoint stops the start only for status 1 together with the
verdict `fail`.

### Events of the resource sampler (`src` = `metrics`)

Each is emitted once when its condition starts and once when it ends.

| Event | Level | When |
|---|---|---|
| `oom_kill` | error | the kernel's OOM-kill counter of this container rose (also reported on the last sample at shutdown) |
| `memory_high` / `memory_ok` | warn / info | working set above `MEM_HIGH_PCT` of the memory limit for `MEM_HIGH_FOR_S`; cleared |
| `disk_low` / `disk_ok` | warn / info | free space of the log or the settings volume below `DISK_MIN_FREE_PCT`; back above |
| `login_stalled` / `login_resumed` | warn / info | phase `login` without interruption for more than `LOGIN_STALL_S`; left `login` afterwards |

## Phase file `state/phase`

One token and a newline, written atomically (temporary file and rename). It has three
writers, the entrypoint, the IBC classifier and the liveness watchdog; their writes are
serialised (`phase_write` in `log.sh`, lock file `state/.phase.lock`), so a reader never sees
an empty or mixed file. The watchdog writes only `stopping`: for a hung API only while the
phase is `logged-in`, for a session IBKR expired (ADR 0020) while it is `logged-in`, `login`
or `restarting`. It reads and writes in one step under the lock, and any other phase abandons
its trip. Once the phase is `stopping`, `stopped` or `exited` only the entrypoint changes it: a
late line of IBC's output still becomes an event but no longer moves the phase.

| Phase | Meaning |
|---|---|
| `starting` | container start, before IBC |
| `login` | IBC is logging in (also after a second-factor timeout or a re-login request, and after IBKR expired the session: `session_expired`) |
| `2fa-pending` | IBKR waits for a second factor; a person must approve it |
| `logged-in` | login completed; the API is expected to be usable |
| `restarting` | daily restart in progress |
| `existing-session` | another session of the same username exists, and this gateway is not logged in, gives its session up, or waits for a person (`manual`); a gateway that keeps its logged-in session (IBC's scenario 5) stays `logged-in` and reports only the event `existing_session`. In `manual` mode, and after IBC's scenario 3 following a re-login, the phase can stay here while the session works, until the next login ([limitations](limitations.md), L09) |
| `needs-human` | nothing will change until a person acts: IBKR rejected the login (in this start, or in an earlier one with the same secret files: `login_rejected_latched`), the second factor was not approved after `TWOFA_MAX_PROMPTS` prompts (or after the implicit 3 at the first login of a start within 24 h after an expired session, no requested stop since), or the restart budget is exhausted (`needs_human` with `data.reason` `restart_budget_exhausted`, or `relogin_budget_exhausted` when IBKR expired the session more often than the re-logins allowed). The container stays up and unhealthy; it does not exit, so a restart policy cannot start another login |
| `stopping`, `stopped` | graceful shutdown; `stopping` also while the liveness watchdog ends a hung Gateway or one whose session IBKR expired |
| `exited` | IBC exited on its own, or the watchdog ended it; the container exits 75 |
| `test-mode` | `IBC_LAUNCH=no` |

A reader must treat a missing file or an unknown token as "unknown", never as healthy.

**The phase is a snapshot, not a duration.** With the defaults an unanswered second-factor
prompt times out after about three minutes, IBC logs in again (`twofa_timeout`, phase `login`
for a few seconds) and prompts again (`twofa_initiated`, phase `2fa-pending`), for as long as
nobody answers. A consumer that waits for "phase `2fa-pending` for more than N minutes" never
fires. Decide "a person is needed" from the events: a `twofa_initiated` without a
`login_completed` after it (same `boot_id`).

## Shared log volume `/var/log/ibgateway`

| Path | Writer | Content |
|---|---|---|
| `state/phase`, `state/boot_id` | entrypoint, classifier | see above (`state/.phase.lock` is the writers' lock; it carries no information) |
| `state/login-rejected` | classifier; removed by the entrypoint or the classifier | present while a rejected login is on record: one line `v1 <fingerprint> <UTC time>`. The fingerprint is `files:<16 hex>` (from the modification times of the secret files), `env`, `none` or `unknown`; it holds no part of a credential |
| `state/restart-budget` | entrypoint | the restart budget's record ([ADR 0019](adr/0019-bounded-self-healing.md)): one line per fact, oldest first, at most max(100, 2 × `RESTART_BUDGET` + 10, 2 × `RESTART_BUDGET_RELOGINS` + 10): `v1 start <epoch> <boot_id>` and `v1 end <epoch> <boot_id> <kind>` with kind `requested`, `ibc`, `liveness`, `preflight` or `session_expired`. `<epoch>` is UTC seconds, 1 to 12 digits without a leading zero (other lines are skipped). An end's epoch is when the start stopped being useful: the time of the end, except for `liveness`, where it is the last answered handshake (the start's own epoch when none was answered), and for `session_expired`, where it is the epoch of the watchdog's trip, read from `/run/brokersre/relogin-tripped`. Times and boot ids only |
| `/run/brokersre/liveness-tripped` | liveness watchdog; read by the entrypoint | not on the log volume: present once the watchdog has tripped in this start. One line, the epoch of the last answered handshake or `never`; the entrypoint records it as the `liveness` end's epoch |
| `/run/brokersre/session-expired` | classifier; read and removed by the liveness watchdog | not on the log volume: present from `session_expired` until the watchdog's next tick removes it, or a completed login does first. With `LIVENESS_ACTION=none` no watchdog runs: the marker stays, unread, until a completed login or the next start (the entrypoint removes it before IBC starts). A marker the watchdog cannot remove is acted on once (it remembers the epoch) and said once on its stderr. One line, the epoch of the event ([ADR 0020](adr/0020-session-expired-relogin.md)) |
| `/run/brokersre/relogin-tripped` | liveness watchdog; read by the entrypoint | not on the log volume: present once the watchdog has ended an expired session in this start. One line, the epoch of the trip; the entrypoint records it as the `session_expired` end's epoch. The entrypoint removes all three markers before IBC starts |
| `events/events.jsonl` | every component, through `log.sh` | the events, identical to stdout |
| `metrics/metrics.jsonl` | `sampler.sh` | one resource sample per line (below) |
| `screens/<UTC time>-<reason>.xwd` | `screenshot.sh`, only with `SCREENSHOTS=yes` | pictures of the Gateway's virtual screen in XWD format, mode 0600, the newest `SCREENSHOT_KEEP` kept. They can show the username and account information: a consumer must not ship or publish them |
| `ibc/ibc.log` | `rotating-append.sh` behind IBC's stdout | raw IBC log, appended across restarts |
| `jts/ibgateway.current.log`, `jts/launcher.log` | `tail-gateway-logs.sh` | mirror of the Gateway's own logs from the settings volume. Only `launcher.log` is mirrored in practice (seen with 10.50.1g): after a completed login the Gateway writes its own log as `<profile dir>/ibgateway.<yyyymmdd>.<hhmmss>.ibgzenc`, encrypted by IBKR, and the `ibgateway.*.log` name the mirror looks for was not seen, so `ibgateway.current.log` was not written (2026-11-15/16 UTC, L03) |
| `events/.seq`, `events/.lock`, `jts/.mirror/` | internal | not part of the contract |

Every `*.jsonl` and `*.log` file above is size-capped: before a line would take it past
`LOG_MAX_BYTES` (default 10 MiB) the file is renamed to `<name>.1` (older generations shift to
`.2`, `.3`; `LOG_KEEP`, default 3, are kept) and a new file is started. One exception: with
`LOG_KEEP=0` the rotation deletes `events/events.jsonl`, the only record of the newest `seq`
besides the counter file, so it waits until the counter is written; while the counter cannot be
written (on a full volume, for one) that file is neither capped nor deleted. Likewise, a rotation
of `events/events.jsonl` never overwrites a generation it could not move: its generations move
up only as far as the lowest generation path that holds no regular file (the oldest is deleted
only when every path holds one), and the first move that fails stops the moves below it. A
directory left at one of its generation paths, a generation that cannot be moved or (the
oldest) removed, or the file bind-mounted on its own stop the rotation, and the file stays in
place, so it grows past `LOG_MAX_BYTES`. A stopped rotation costs at most the oldest
generation, once, as a completed one would. Nothing is moved into a directory or through a
symlink: at a generation path a symlink to a regular file counts as a generation (moved, and
at last deleted, as a link; its target is never touched), and any other symlink is replaced.
Nothing reports a stopped rotation yet. The image's other writers still rotate with a plain
move (an image todo). The writer of `ibc/ibc.log` and the mirrored Gateway logs moves a
generation into a directory at a generation path and overwrites a generation it could not
move. The writer of `metrics/metrics.jsonl` moves a generation into a directory at any
generation path but the oldest (at `.1` it takes the current file itself in, and each later
rotation replaces that copy); a step that fails ends its rotation and drops that sample, so a generation
stuck low costs the generations above it one per sample, and a directory at the oldest path
stops the metrics once the file is past the cap. Rotation happens between
two lines, never inside one. A reader follows a file by name, reopens it when the inode changes,
and tolerates a partial last line. The mirror copies each source line once: a container restart
continues after the last line already mirrored.

The volume is mounted read-only into sidecars. The raw logs (`ibc/`, `jts/`) may contain the
IBKR username; they never leave the host unredacted. Events and metrics never contain it.

## Metrics file `metrics/metrics.jsonl`

One JSON object per line every `SAMPLE_INTERVAL_S` (default 30 s), read from the container's
own cgroup v2 files and `/proc` (no Docker socket). One more sample is written when the
container stops or IBC exits, outside the rhythm and without the disk keys.

| Key | Source | Notes |
|---|---|---|
| `ts`, `src`, `boot_id`, `seq`, `phase` | always present | `src` is `metrics`. `seq` starts at 1 when the sampler starts and counts every sample; it is a separate series from the events' `seq`. `phase` is the token in `state/phase`, or `unknown` |
| `mem_working_set_bytes` | `memory.current` minus `inactive_file` of `memory.stat` | the kubelet's working set |
| `mem_limit_bytes` | `memory.max` | absent when the container has no memory limit |
| `oom_kills` | `oom_kill` line of `memory.events` | counter since container start |
| `cpu_usage_usec`, `cpu_throttled_usec` | `cpu.stat` | counters |
| `pids` | `pids.current` | processes and threads |
| `java_rss_bytes`, `java_threads`, `open_fds` | `/proc/<pid>/status` and `/proc/<pid>/fd` of the Gateway JVM | absent when no JVM runs |
| `api_close_wait_sockets` | `/proc/net/tcp` and `tcp6`: sockets in CLOSE_WAIT on the API port | above zero for minutes means clients disconnected and the Gateway did not close its side |
| `disk_free_bytes_logs`, `disk_free_bytes_settings`, `disk_total_bytes_logs`, `disk_total_bytes_settings` | `df` of the two volumes | |

**A key that could not be measured is absent, never 0.** A reader must not treat a missing key
as a healthy value.

## Network

| Port | Listener | When |
|---|---|---|
| `127.0.0.1:4001` (live) / `4002` (paper) | IB Gateway API, loopback only | after login |
| `4003` (live) / `4004` (paper) | relay to the API port | only while the phase is `logged-in` (`RELAY_MODE=gated`, default); always with `RELAY_MODE=always` or `IBC_LAUNCH=no` |
| `127.0.0.1:7462` | IBC command server | while IBC runs (`IBC_COMMAND_SERVER_PORT=0` disables) |
| `127.0.0.1:5900` | VNC (break-glass console) | only when a VNC password is set; view-only unless `VNC_VIEW_ONLY=no` |

A client that gets "connection refused" on the relay port should retry: the Gateway is not
logged in yet, or is restarting.

## IBC command server

`127.0.0.1:${IBC_COMMAND_SERVER_PORT}` (default 7462; `0` disables). Commands: `STOP`,
`RESTART`, `PAUSE`, `RECONNECTDATA`, `RECONNECTACCOUNT`, `ENABLEAPI`; plain text, CRLF
terminated; `EXIT` closes the session. `ibc-cmd <COMMAND>` wraps this inside the container.

## Health

`HEALTHCHECK` exit 0 iff the IBC/Gateway process is alive and `127.0.0.1:<API_PORT>` accepts a
TCP connection (4001 live, 4002 paper). `--start-period=300s`. With `IBC_LAUNCH=no` health means
the relay listens. The health check itself acts on nothing. Separately, the liveness watchdog
(`liveness.sh`, on unless `LIVENESS_ACTION=none`, [ADR 0019](adr/0019-bounded-self-healing.md))
runs the handshake below every `LIVENESS_INTERVAL_S` while the phase is `logged-in` and ends a
Gateway that misses `LIVENESS_FAILURES` in a row. It also ends a Gateway whose session IBKR
expired (`session_expired`, ADR 0020) at its next tick, so that a new login with full
authentication follows; nothing else in the image ends the Gateway unasked.

The stop sequence, used by the watchdog and by a requested stop (SIGTERM): SIGKILL to IBC's
start script (`ibcstart.sh` traps TERM and, with an autorestart file present, starts a new
Gateway when the JVM ends), IBC's `STOP` through the command server, a wait for the Gateway JVM
(skipped when the command could not be delivered; the watchdog waits `LIVENESS_STOP_GRACE_S`,
60 s by default, a requested stop 60 s), SIGTERM to the JVM, a second wait (the watchdog
`LIVENESS_KILL_GRACE_S`, 30 s by default; a requested stop 10 s), SIGKILL.

## Container exit status

| Status | When |
|---|---|
| 0 | a requested stop (SIGTERM or SIGINT: `docker stop`, `docker restart`, a re-create), and `IBC_LAUNCH=no` when the relay ends |
| 1 | the start was stopped before IBC: a failed preflight (`doctor_failed`), an unwritable directory (`dirs_not_writable`), an invalid setting (`config_invalid`) and the other configuration errors |
| 75 | IBC ended and nobody asked for it, or the liveness watchdog ended a hung Gateway or one whose session IBKR expired (`ibc_exited` with `exit_code` `75`). Every restart policy, `on-failure` included, starts a new login; the restart budget bounds how often |

A state that needs a person never exits: the container stays up in phase `needs-human`.

`HEALTHCHECK_API=handshake` (opt-in) adds a third condition: the API answers the TWS API
handshake. `api-handshake.sh [host] [port] [timeout_s]` is that probe as a command: it sends
`API\0` and the length-prefixed version range `v157..178`, reads the server's length-prefixed
`<serverVersion>\0<connection time>\0`, and stops. It takes no client id and makes no request.
Exit 0 `ok: ...`, 1 `fail: ...`, 2 usage error.
