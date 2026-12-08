# Environment variables

| Variable | Default | Values | Effect and rationale |
|---|---|---|---|
| `TWS_USERID`, `TWS_USERID_FILE` | required (one of) | string / path | IBKR username. Prefer the `_FILE` form (Docker secret). Setting both is refused. |
| `TWS_PASSWORD`, `TWS_PASSWORD_FILE` | required (one of) | string / path | IBKR password. Prefer `_FILE`. Rendered into `/run/brokersre/config.ini` (tmpfs, 0600), then unset. |
| `TRADING_MODE` | `paper` | `live`, `paper` | Selects the IBC trading mode and the API port (4001/4002) and relay port (4003/4004). `both` is not supported: one brokerage session per container. |
| `READ_ONLY_API` | `yes` | `yes`, `no` | IBC `ReadOnlyApi`. Least privilege by default; a host that places orders sets `no`. |
| `TWOFA_TIMEOUT_ACTION` | `restart` | `restart`, `exit` | `--on2fatimeout` for IBC: after a 2FA timeout, restart (re-prompt) rather than exit. |
| `RELOGIN_AFTER_TWOFA_TIMEOUT` | `yes` | `yes`, `no` | IBC `ReloginAfterSecondFactorAuthenticationTimeout`. |
| `TWOFA_EXIT_INTERVAL` | `60` | seconds | IBC `SecondFactorAuthenticationExitInterval`. |
| `TWOFA_DEVICE` | empty | IBC device name | IBC `SecondFactorDevice` when the account has several. |
| `EXISTING_SESSION_DETECTED_ACTION` | `primary` | `primary`, `primaryoverride`, `secondary`, `manual` | IBC behaviour when another session of the same username exists. |
| `AUTO_RESTART_TIME` | empty | `hh:mm AM` or `hh:mm PM` with a two-digit hour, e.g. `08:15 PM`, `01:05 AM` | IBC `AutoRestartTime` in the Gateway's time zone. IBC parses it with the pattern `hh:mm a` and does not apply a value in another form (`1:05 AM` and `8:15 PM` are rejected), so the preflight refuses such a value. Keep outside IBKR reset windows (NA 00:15-01:45 ET, Europe 06:25-07:45 CET, APAC 04:45-06:05 and 20:15-21:15 HKT). For US stocks use `08:15 PM` with `TIME_ZONE=America/New_York`: since 2026-12-06 IBKR trades them from 21:00 to 20:00 ET the next day (23x5), and the exchanges pause from 20:00 to 21:00 ET Monday to Thursday, which is also the start of IBKR's trade date; they open on Sunday at 21:00 ET, and nothing trades from Friday 20:00 to Sunday 18:00 ET ([TWS API 10.53 release notes](https://www.ibkrguides.com/releasenotes/prod-2026.htm), [IBKR overnight trading](https://investors.interactivebrokers.com/en/trading/us-overnight-trading.php), read 2026-12-08). A restart from 08:05 PM to 08:45 PM keeps the 5 minutes before it and the 15 after it inside the pause; for New York time the preflight warns outside that span. Only IBKR's own EARLY session trades in the pause (Monday to Thursday 20:00-21:00 ET, Sunday from 18:00 ET; open to every client with US stock permission, limit orders only, and an API order must ask for it with TWS API 10.53's `includeEarly`): a gateway that trades it has no quiet hour (limitation L44). |
| `AUTO_LOGOFF_TIME` | empty | same form | IBC `AutoLogoffTime`. Prefer restart over logoff: a logoff forces a daily login. IBC ignores it when `AUTO_RESTART_TIME` is also set. |
| `TIME_ZONE` | `Etc/UTC` | IANA zone | Written to `jts.ini` `[Logon] TimeZone` on every start; the Gateway's other settings in `jts.ini` are kept. Set the zone here, not in the Gateway: the next start puts `TIME_ZONE` back. A value with characters no zone id has (a space, `=`, a line break) is not written (event `jts_ini_time_zone_skipped`). The preflight warns, and never fails, when the value is not `UTC`, `GMT` or an `Area/City` name: the image has no time-zone database to verify it. |
| `TWS_SETTINGS_PATH` | `/home/ibgateway/Jts/settings` | path | Gateway settings directory (persist as a volume). |
| `TWS_ACCEPT_INCOMING` | `reject` | `accept`, `reject`, `manual` | IBC `AcceptIncomingConnectionAction`. Reject: API clients must be in Trusted IPs. |
| `ALLOW_BLIND_TRADING` | `no` | `yes`, `no` | IBC `AllowBlindTrading`. |
| `BYPASS_WARNING` | `yes` | `yes`, `no` | Sets every IBC `Bypass*` precaution flag so API orders are not held by dialogs. |
| `SAVE_TWS_SETTINGS` | empty | IBC schedule | IBC `SaveTwsSettingsAt`. |
| `TWS_MASTER_CLIENT_ID` | empty | integer | IBC `OverrideTwsMasterClientID`. |
| `IBC_COMMAND_SERVER_PORT` | `7462` | port, `0` | IBC command server bound to `127.0.0.1`; `0` disables. |
| `IBC_SUPPRESS_INFO_MESSAGES` | `no` | `yes`, `no` | IBC `SuppressInfoMessages`; `no` keeps the lines the classifier needs. |
| `VNC_SERVER_PASSWORD`, `VNC_SERVER_PASSWORD_FILE` | unset | string / path | Enables x11vnc on `127.0.0.1:5900` (break-glass). Unset keeps VNC off. Prefer `_FILE`. How to reach it and when to use it: [console.md](console.md). |
| `VNC_VIEW_ONLY` | `yes` | `yes`, `no` | The break-glass console is view-only (x11vnc `-viewonly`): a person can look but not click or type. `no` allows input, for the moment a person must dismiss a dialog or type a code by hand. Read only when a VNC password is set; any other value then stops the start (`config_invalid`) before a login is attempted. Every client that connects or leaves is an event (`vnc_client_connected`, `vnc_client_disconnected`). |
| `CUSTOM_CONFIG` | `no` | `yes`, `no` | `yes`: use an operator-mounted `/run/brokersre/config.ini`; nothing is rendered. |
| `IBC_LAUNCH` | `yes` | `yes`, `no` | `no`: start Xvfb, relay and log mirror but not IBC (offline tests). |
| `SOCAT_RESTART_DELAY` | `5` | seconds | Pause before the relay is restarted after it exits. |
| `JAVA_USER_HOME` | `<TWS_SETTINGS_PATH>/.java-home` | path without spaces | The Gateway JVM's `user.home`. The Gateway writes its hardware id (`.hwid`) and Java caches there during login and cannot log in when it is not writable. On the settings volume by default so it survives a restart. |
| `_JAVA_OPTIONS` | unset | JVM options | Extra options for the Gateway JVM. Appended after the image's own `-Duser.home=...`, so a value given here wins. Options written to `ibgateway.vmoptions` or `JAVA_TOOL_OPTIONS` do not reach the JVM (IBC drops them). |
| `JAVA_HEAP_MB` | unset (the image's 768) | megabytes (256 or more), `auto` | Gateway heap, set at run time through `_JAVA_OPTIONS`. `auto`: half of the container memory limit, between 768 and 4096; without a limit the built-in heap stays. The preflight fails when the heap is as large as the container memory limit and warns above 75 % of it; without a limit it skips the comparison. |
| `LOG_MAX_BYTES` | `10485760` | bytes | Size at which each log file on the volume is rotated (`ibc/ibc.log`, the mirrored Gateway logs, `events/events.jsonl`, `metrics/metrics.jsonl`). Use a positive decimal of at most 18 digits without a leading zero; the events writer reads any other value as the default. |
| `LOG_KEEP` | `3` | count | Rotated generations kept per log file (`.1` is the newest). Use a decimal of at most 9 digits without a leading zero: the writer of `ibc/ibc.log` and the mirrored Gateway logs reads `010` as 8, and `08` and `09` make it fail on stderr and break its rotation (an image todo); the metrics and events writers read a leading zero as decimal, and the events writer reads any value that is not a decimal of at most 9 digits as the default. With `0`, `events/events.jsonl` is deleted only after the event counter was written, so it is not capped while the counter cannot be written (on a full volume, for one). With any value, that file is also not capped while a rotation cannot move it or a generation in its way, or remove the oldest (a directory left at a generation path, a bind mount): the rotation stops rather than overwrite a generation ([log contract](log-contract.md)). |
| `RELAY_MODE` | `gated` | `gated`, `always` | `gated`: the relay on 4003/4004 listens only while the phase is `logged-in`. `always`: from container start. |
| `RELAY_ALLOW_CIDR` | (unset) | one IPv4 network, for example `172.18.0.0/16` | The relay serves peers in this network only; any other peer is closed without a byte of the API and reported (`relay_refused`). Exactly one network; anything else stops the start (`config_invalid`). The relay judges the address it sees: a connection that arrives through a published port can show Docker's bridge gateway instead of the client (observed on Docker Desktop), so this is for clients on a shared Docker network and never replaces the host's port binding and firewall. |
| `RELAY_REFUSED_REPORT_S` | `60` | seconds | The first refused peer is reported at once; further ones are counted and reported at most once per this interval. |
| `TWOFA_MAX_PROMPTS` | `0` | count (one to nine digits; anything else is `0`) | `0`, unset or not a whole number of 1 to 9 digits (such as `+3`, `3 ` with a space, or ten digits; the doctor's warning says the same): no cap, IBC re-prompts for the second factor without limit, except at the first login of a start within 24 h after an expired session (no requested stop since, whatever ended the starts between): that login is capped at 3 prompts, and the cap ends when it completes; every later prompt, and any other start's login, stays unbounded (ADR 0020; `config_rendered` `data.twofa_max_prompts` names the cap a start begins with). `n`: after more than `n` prompts without a login the gateway stops IBC and stays up in phase `needs-human`. It never answers a prompt. |
| `LOGIN_LATCH` | `on` | `on`, `clear`, `off` | `on`: after IBKR rejects the credentials, a later start with the same secret files does not log in again (phase `needs-human`, event `login_rejected_latched`) until a secret file is rewritten. `clear`: remove the record at this start, for credentials passed as plain variables, whose change cannot be seen; remove the setting afterwards. `off`: every start logs in, as before this option existed. The record is `state/login-rejected` on the log volume and holds no part of a credential. |
| `SCREENSHOTS` | `no` | `yes`, `no` | `yes`: when a window that IBC does not handle stays open (`unknown_window`), the login stalls (`login_stalled`) or IBKR expires the session (`session_expired`, taken 1 s after IBC logs IBKR's words, so that the dialog is drawn; the watchdog's stop can end the dialog first), a picture of the Gateway's virtual screen is saved to `screens/` on the log volume (XWD format; open it with GIMP or ImageMagick), and `screenshot.sh` takes one on request. Off by default because the screen can show the username and, after a login, account information; the files are private (0600) and never leave the volume by themselves. Costs about 1.5 MB of the run directory's tmpfs. |
| `SCREENSHOT_KEEP` | `5` | count, at least 1 | The newest screenshots kept; older ones are removed. |
| `SCREENSHOT_MIN_INTERVAL_S` | `60` | seconds | At most one automatic screenshot per interval, so a burst of windows cannot fill the volume. `0`: no limit. |
| `IBGW_INSTANCE` | `default` | label | Name of this gateway in the `container_start` event; give each gateway its own when you run several. The Azure shipper (`azure/`) tells gateways apart by it: it refuses to start with `default` unless `HOST_LABEL` is set, and refuses a label that looks like an account id. Letters, digits, `.`, `_`, `-`; at most 64 characters. |
| `DOCTOR_STRICT` | `yes` | `yes`, `no` | `no`: a failed preflight check (`doctor`) is logged as `doctor_failed` with level `warn` and the container starts anyway. By default a failed check stops the start with exit 1. A check fails only when the gateway cannot work or would send a wrong login: `TRADING_MODE` is not `live` or `paper`; a credential is missing, given twice or in an unusable secret file; a restart or logoff time IBC rejects; a directory the gateway cannot write; a heap as large as the container memory limit; less than 16 MiB free on the log or settings volume; an ignored variable when `STRICT_ENV=yes`. Everything else is a warning. A defect of the preflight itself never stops a start. |
| `DOCTOR_RESULT_FILE` | `<RUN_DIR>/doctor.result` | path | Where the preflight of a container start writes its verdict: one line, `fail`, `warn` or `pass`. The entrypoint stops the start only when the preflight exits 1 and this file says `fail`, so an abort of the preflight is never mistaken for a failed check. |
| `STRICT_ENV` | `no` | `yes`, `no` | `yes`: a variable the image ignores (carried over from gnzsnz, or a likely typo of a known name) fails the preflight instead of warning (`config_deprecated`). |
| `SAMPLE_INTERVAL_S` | `30` | seconds, 1 or more | Pause between two resource samples in `metrics/metrics.jsonl`. |
| `DISK_MIN_FREE_PCT` | `10` | 0-100 | `disk_low` (and a preflight warning) when the log or the settings volume has less than this share free; `disk_ok` when it is back. It never stops a start; independently of it, the preflight fails when less than 16 MiB is free. |
| `LOGIN_STALL_S` | `300` | seconds | `login_stalled` when the phase has been `login` without interruption for longer than this; `login_resumed` when it then leaves `login`. |
| `UNKNOWN_WINDOW_GRACE_S` | `10` | whole seconds, 0 or more | How long a window with a title the image does not know may stay open before `unknown_window` is raised (and, with `SCREENSHOTS=yes`, the screen is saved). A window that closes sooner was dealt with by IBC or the Gateway and is not reported: the paper-account warning that IBC accepts after every paper login is gone after 0.3 s. `0` reports every such window the moment it opens. Whole seconds with at most six digits; anything else is the default. |
| `MEM_HIGH_PCT` | `85` | 0-100 | `memory_high` threshold: working set as a share of the container memory limit. Never fires without a limit. |
| `MEM_HIGH_FOR_S` | `600` | seconds | How long the working set must stay above `MEM_HIGH_PCT` before `memory_high`; `memory_ok` when it is no longer above. |
| `HEALTHCHECK_API` | `port` | `port`, `handshake` | What the Docker health check requires of the API: an open port (default), or also an answer to the TWS API handshake (`api-handshake.sh`), which catches a Gateway that still accepts connections but no longer responds. The handshake takes no client id and makes no request. Opt-in, because the liveness watchdog (`LIVENESS_ACTION`, on by default) already runs the same handshake every 30 s while logged in and acts on it; this setting only adds it to Docker's health status, every 15 s and in every phase. Neither has yet been watched over a long real session (L41). |
| `RESTART_BUDGET` | `5` | count | Crash-loop breaker (ADR 0019): a start holds (phase `needs-human`, event `needs_human` with `data.reason` `restart_budget_exhausted`, no login) once this many starts before it each ended quickly (see the next two). A requested stop (`docker restart`, `docker stop`, a re-create) gives the next start a fresh budget, so `docker restart` releases a hold; a tool that restarts unhealthy containers (autoheal, a Kubernetes `livenessProbe`) therefore releases every hold and defeats the breaker (L42). `0` switches the breaker off. The record is `state/restart-budget` on the log volume; it holds times and boot ids only. |
| `RESTART_BUDGET_WINDOW_S` | `1800` | seconds | The longest gap between two quick failures that still counts them in a row: a start that began more than this many seconds before the next start (or, for the newest, before now) ends the count. |
| `RESTART_BUDGET_MIN_UPTIME_S` | `600` | seconds | A start that lived at least this long is not a quick failure, and ends the count. A start ended by the liveness watchdog lived until its last answered handshake (or not at all, when none was answered). |
| `RESTART_BUDGET_RELOGINS` | `2` | count | Cap on re-logins after an expired session (ADR 0020): `N` allows `N` automatic re-logins within 24 h; once the watchdog has ended one more Gateway whose session IBKR expired (the (N+1)-th within 24 h), the next start holds (phase `needs-human`, event `needs_human` with `data.reason` `relogin_budget_exhausted`, no login). Each such start lived long, so the quick-failure count above never sees them; IBKR expires a session once a week, so repeated expiries in a day mean something else (IBKR's maintenance expiring it again, a false match), and every re-login of a live account asks its phone for a second factor. A requested stop releases the hold and resets the count. `0` switches the cap off (the preflight warns). |
| `LIVENESS_ACTION` | `exit` | `exit`, `none` (also `off`, `no`; any case) | Liveness watchdog (ADR 0019). `exit`: while logged in, a Gateway whose API misses `LIVENESS_FAILURES` TWS API handshakes in a row (`api-handshake.sh`: no client id, no request) is ended (event `api_unresponsive`), and the container exits 75 so that its restart policy starts a new login, within `RESTART_BUDGET`. A Gateway whose session IBKR expired (event `session_expired`, from the line IBC `3.24.2-rocketedge.2` and later logs for the Gateway's dialog) is ended the same way (event `session_expired_relogin`, ADR 0020), so that the new login authenticates in full (with an IBC older than `3.24.2-rocketedge.2` only a label echo can carry IBKR's words, and Gateway 10.50 has none, so the expired Gateway waits at its dialog, reported as `unknown_window`); a live account is then asked for its second factor, so set `TWOFA_MAX_PROMPTS` too. `none`: the watchdog does not run (the behaviour before ADR 0019); the health check reports the hang only with `HEALTHCHECK_API=handshake`, and a Gateway whose session expired waits at its login dialog for a person. Any other value is `exit`, and the preflight warns. |
| `LIVENESS_INTERVAL_S` | `30` | seconds | Time between two handshakes of the watchdog. |
| `LIVENESS_FAILURES` | `6` | count | Failed handshakes in a row that end the Gateway (about three minutes with the defaults). |
| `LIVENESS_GRACE_S` | `180` | seconds | Time in phase `logged-in` before the first handshake; every other phase starts the count and this grace over. |
| `LIVENESS_TIMEOUT_S` | `5` | seconds | Timeout of one handshake. |
| `LIVENESS_STOP_GRACE_S` | `60` | seconds | How long the watchdog waits for the Gateway to end after IBC's STOP before it sends SIGTERM; not waited when the STOP could not be delivered. |
| `LIVENESS_KILL_GRACE_S` | `30` | seconds | How long it then waits before SIGKILL. |

`JAVA_HEAP_MB` is also a build argument of the Dockerfile (the heap written into the image,
768 by default); the run-time variable wins.

## Secret files

A `_FILE` secret holds one value as UTF-8 text. Files written on Windows are accepted as they
come: a trailing CR/LF and a UTF-8 byte-order mark are removed. A UTF-16 file (what Windows
PowerShell 5.1 `>` and `Out-File` write) or an empty file stops the container before any login:
the preflight reports it as `doctor_failed` (check `credentials`), and with `DOCTOR_STRICT=no`
the reader itself still refuses it with `secret_unreadable`. A corrupted password sent to IBKR
would count as a failed login.
Characters inside the value are kept exactly, including spaces, `$`, `\` and non-ASCII text;
the username and password are escaped for IBC's `.properties` parser when `config.ini` is
rendered.

## Read-only root filesystem

The image runs with `read_only: true`. The paths it writes are:

| Path | Mount | Notes |
|---|---|---|
| `/tmp` | tmpfs | Xvfb socket and `java.io.tmpdir`. World-writable by default (mode 1777). |
| `/run/brokersre` | tmpfs with `uid=1000,gid=1000,mode=0750` | Rendered `config.ini` (mode 0600). A tmpfs is root-owned 0755 unless the mount options say otherwise, and the gateway runs as uid 1000. |
| `/home/ibgateway/Jts/settings` | named volume (or a tmpfs with the same uid/gid options) | Gateway settings, including the auto-restart session token, and `.java-home` (the JVM's `user.home`: hardware id, Java and Mesa caches). Without a writable `user.home` the Gateway cannot log in. |
| `/var/log/ibgateway` | named volume | Raw IBC and Gateway logs and the phase file, shared read-only with sidecars. |

The entrypoint checks these paths before starting anything and exits with the structured stdout
event `dirs_not_writable` when one is not writable by uid 1000.

## Variables of the compose files and the examples

Read by Docker Compose or by the scripts, never by the container.

| Read by | Variable | Default | Meaning |
|---|---|---|---|
| compose/docker-compose.multi.yml | `IBGW_LIVE_PORT`, `IBGW_PAPER_PORT` | `4001`, `4002` | Host ports of the two relays. |
| compose/docker-compose.multi.yml | `LIVE_READ_ONLY_API`, `PAPER_READ_ONLY_API` | `yes` | `READ_ONLY_API` per gateway. |
| compose/docker-compose.console.yml | `IBGW_CONSOLE_PORT` | `5901` | Host port, on `127.0.0.1` only, of the break-glass console's bridge ([console.md](console.md)). The same file passes `VNC_VIEW_ONLY` on to the gateway. |
| examples/compose-with-client.yml | `STRATEGY_IMAGE` | the gateway image | Image of the placeholder strategy service. |
| examples/wait-for-gateway.sh and both sample clients | `IBGW_HOST`, `IBGW_PORT` | `127.0.0.1`, `4002` | Gateway endpoint. |
| examples/wait-for-gateway.sh | `IBGW_WAIT_TIMEOUT`, `IBGW_ATTEMPT_TIMEOUT` | `300`, `5` | Overall and per-attempt wait in seconds. |
| both sample clients | `IB_CLIENT_ID` | `101` | TWS API client id. |
