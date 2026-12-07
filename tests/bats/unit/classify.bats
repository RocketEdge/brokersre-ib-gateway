#!/usr/bin/env bats
# Unit tests for rootfs/usr/local/lib/brokersre/classify-ibc-log.sh (log contract v1).
# Run inside the built image or any bash 5 + GNU coreutils environment:
#   BROKERSRE_LIB=$PWD/rootfs/usr/local/lib/brokersre bats tests/bats/unit

setup() {
  : "${BROKERSRE_LIB:?set BROKERSRE_LIB to rootfs/usr/local/lib/brokersre}"
  export LOG_DIR="$(mktemp -d)"
  export IBC_PATTERNS="${BATS_TEST_DIRNAME}/../../../rootfs/etc/brokersre/ibc-patterns.tsv"
  export IBC_KNOWN_WINDOWS="${BATS_TEST_DIRNAME}/../../../rootfs/etc/brokersre/known-windows.txt"
  # The expired-session marker (ADR 0020) goes here, never into the image's /run/brokersre.
  export RUN_DIR="$(mktemp -d)"
  FIXTURE="${BATS_TEST_DIRNAME}/../../fixtures/ibc-synthetic.log"
}

teardown() {
  # Tests that make a directory read-only must not leave it undeletable.
  chmod -R u+rwx "${LOG_DIR}" "${RUN_DIR}" 2>/dev/null || true
  rm -rf "${LOG_DIR}" "${RUN_DIR}"
}

@test "fixture is marked synthetic so nobody mistakes it for real evidence" {
  run head -1 "${FIXTURE}"
  [[ "$output" == "# SYNTHETIC FIXTURE"* ]]
}

@test "every matched line becomes one JSON event with the five contract keys" {
  run bash -c "'${BROKERSRE_LIB}/classify-ibc-log.sh' < '${FIXTURE}'"
  [ "$status" -eq 0 ]
  [ -n "$output" ]
  while IFS= read -r line; do
    echo "$line" | jq -e 'has("ts") and has("src") and has("level") and has("event") and has("msg") and (.src == "ibc")' >/dev/null
  done <<< "$output"
}

@test "2FA, login, restart, existing-session and failure events are recognised in order" {
  run bash -c "'${BROKERSRE_LIB}/classify-ibc-log.sh' < '${FIXTURE}' | jq -r .event"
  [ "$status" -eq 0 ]
  # One event per thing that happened: the Re-login dialog and IBC's "Re-login to session" are
  # one re-login, and IBC's stop message ("Login has completed: exiting via ...") is no login.
  # A rejected login is recorded (login_latch_set) and the next completed login removes the
  # record (login_latch_cleared): login-latch.bats covers that pair.
  expected=$'ibc_version\nlogin_dialog\ntwofa_initiated\ntwofa_dialog\nlogin_completed\ndaily_restart\nlogin_completed\nexisting_session\nrelogin_required\nlogin_failed_dialog\nlogin_latch_set\nlogin_failed\nlogin_completed\nlogin_latch_cleared'
  [ "$output" == "$expected" ]
}

@test "raw lines never reach stdout: the credential-bearing line produces no event text" {
  run bash -c "'${BROKERSRE_LIB}/classify-ibc-log.sh' < '${FIXTURE}'"
  [[ "$output" != *"hunter2hunter2"* ]]
  [[ "$output" != *"ABC123"* ]]
  [[ "$output" != *"Password="* ]]
}

@test "the phase file ends at the last phase-bearing event" {
  bash -c "'${BROKERSRE_LIB}/classify-ibc-log.sh' < '${FIXTURE}'" >/dev/null
  run cat "${LOG_DIR}/state/phase"
  [ "$output" == "logged-in" ]
}

@test "a 2FA dialog sets phase 2fa-pending and login completion sets logged-in" {
  printf '%s\n' "2026-11-01 09:00:05:010 IBC: detected dialog entitled: Second Factor Authentication; event=Opened" \
    | bash -c "'${BROKERSRE_LIB}/classify-ibc-log.sh'" >/dev/null
  [ "$(cat "${LOG_DIR}/state/phase")" == "2fa-pending" ]
  printf '%s\n' "2026-11-01 09:03:07:000 IBC: Login has completed" \
    | bash -c "'${BROKERSRE_LIB}/classify-ibc-log.sh'" >/dev/null
  [ "$(cat "${LOG_DIR}/state/phase")" == "logged-in" ]
}

@test "unmatched lines produce no output and leave the phase untouched" {
  mkdir -p "${LOG_DIR}/state"; echo logged-in > "${LOG_DIR}/state/phase"
  run bash -c "printf '%s\n' 'IBC: some unrelated chatter' | '${BROKERSRE_LIB}/classify-ibc-log.sh'"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(cat "${LOG_DIR}/state/phase")" == "logged-in" ]
}

@test "REAL failed login (10.50.1g): version, login dialog and exactly one failure event" {
  # IBC logs Opened, Activated and Focused for every dialog; one dialog must be one event.
  REAL="${BATS_TEST_DIRNAME}/../../fixtures/ibc-real-failed-login.log"
  run bash -c "'${BROKERSRE_LIB}/classify-ibc-log.sh' < '${REAL}' | jq -r .event"
  [ "$status" -eq 0 ]
  # The rejection is one event; login_latch_set says that it was recorded for later starts.
  [ "$output" == $'ibc_version\nlogin_dialog\nlogin_failed_dialog\nlogin_latch_set' ]
  # IBC leaves the rejected-credentials dialog open and never retries: a person must act.
  [ "$(cat "${LOG_DIR}/state/phase")" == "needs-human" ]
}

# classify <line>...: feed lines to the classifier and print the event names.
classify() {
  printf '%s\n' "$@" | "${BROKERSRE_LIB}/classify-ibc-log.sh" | jq -r .event
}

@test "a window IBC has no handler for becomes one unknown_window event without its title" {
  # Reported at once here: this test is about the event, the grace period has its own tests.
  export UNKNOWN_WINDOW_GRACE_S=0
  run bash -c "printf '%s\n' \
    '2026-11-11 23:23:04:155 IBC: detected dialog entitled: Hunter2 Promo Offer 12345; event=Opened' \
    '2026-11-11 23:23:04:158 IBC: detected dialog entitled: Hunter2 Promo Offer 12345; event=Activated' \
    '2026-11-11 23:23:04:160 IBC: detected dialog entitled: Hunter2 Promo Offer 12345; event=Focused' \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh'"
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | wc -l)" == "1" ]
  echo "$output" | jq -e '.event == "unknown_window" and .level == "warn" and .src == "ibc"' >/dev/null
  # The title is raw IBC text (it could carry an account or user name): never in the event.
  [[ "$output" != *"Hunter2"* ]]
  [[ "$output" != *"12345"* ]]
}

@test "windows that may stay open in a normal life cycle are not reported" {
  # Without a grace period, so that the list is what is tested and not the end of the input.
  export UNKNOWN_WINDOW_GRACE_S=0
  for title in "IBKR Gateway" "IB Gateway" "Interactive Brokers Gateway" "IBKR Trader Workstation" \
    "Login" "New Login" "Shutdown progress" "Starting application..." "** no title **" "" \
    "Connecting to server (trying for another 19 seconds)..." \
    "Attempt 3: connection error, will retry in 5 seconds" "Authenticating..."; do
    run classify "2026-11-11 23:23:02:900 IBC: detected frame entitled: ${title}; event=Opened" \
      '2026-11-11 23:23:09:000 IBC: version: 3.24.2'
    [ "$output" == "ibc_version" ] || { echo "${title}: got '${output}'"; false; }
  done
  # The one dialog of the list: the Gateway shows it until its process exits after a STOP.
  run classify '2026-11-15 15:15:06:000 IBC: detected dialog entitled: Shutdown progress; event=Opened' \
    '2026-11-15 15:15:38:000 IBC: version: 3.24.2'
  [ "$output" == "ibc_version" ]
}

@test "a start-up step nobody has seen yet is not reported: its title ends with an ellipsis" {
  # The start-up frame is titled with the step it is in ("Connecting to server ...",
  # "Authenticating...", "Starting application..."). A start that hangs in a step is reported
  # by login_stalled; the frame itself asks nothing of a person.
  export UNKNOWN_WINDOW_GRACE_S=0
  run classify '2026-11-11 23:23:02:900 IBC: detected frame entitled: Loading a step of some later Gateway...; event=Opened'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "a dialog whose title ends with an ellipsis is not a start-up step: it is reported" {
  # The family rule is for frames. A dialog titled like a progress text may be waiting for an
  # answer, and the stalled-login event covers only the login.
  export UNKNOWN_WINDOW_GRACE_S=0
  run classify '2026-11-11 23:23:02:900 IBC: detected dialog entitled: Waiting for your approval...; event=Opened'
  [ "$status" -eq 0 ]
  [ "$output" == "unknown_window" ]
}

@test "without the list of known windows nothing is reported as unknown (no alert noise)" {
  export IBC_KNOWN_WINDOWS="${LOG_DIR}/does-not-exist.txt" UNKNOWN_WINDOW_GRACE_S=0
  run classify '2026-11-11 23:23:04:155 IBC: detected dialog entitled: Something New; event=Opened'
  [ -z "$output" ]
}

@test "an unknown window leaves the phase untouched" {
  export UNKNOWN_WINDOW_GRACE_S=0
  mkdir -p "${LOG_DIR}/state"; echo logged-in > "${LOG_DIR}/state/phase"
  run classify '2026-11-11 23:23:04:155 IBC: detected dialog entitled: Something New; event=Opened'
  [ "$output" == "unknown_window" ]
  [ "$(cat "${LOG_DIR}/state/phase")" == "logged-in" ]
}

# --- the grace period: a window is reported when it STAYS open ---------------------------------
# Seen in the first completed paper logins (2026-11-15): the dialog "Warning" (this is not a
# brokerage account) opens after every paper login and IBC accepts it in the same millisecond;
# it is gone 0.3 s later. Reporting a window the moment it opens called that a window nobody
# handles. What needs a person is a window that is still there after a while.
#
# The tests below feed the classifier through a pipe that stays open: when the input ends,
# every wait ends with it, and a test that only replays a file would pass whatever the
# classifier does with a waiting window. The writer keeps the pipe open until the classifier
# has reported what the test expects (await_event), never for a fixed time: the grace period
# starts when the classifier READS a window's line, and a classifier that started late (a
# loaded host, code on a slow file share) read the lines and the end of a fixed-time input
# together and reported nothing, or read two steps of the timeline at once and reordered the
# events (the flake of 2026-12-06). A fixed sleep stays only where a test asserts that
# something is NOT reported, or not before a time: no wait for an event can prove that.
# A test that bounds how LATE a report may come starts its timeline at the marker's event: it
# writes the marker, awaits its event (the classifier is now reading), writes the window and
# awaits the report with a limit (await_event's third argument), the bound the old fixed
# window gave, now counted from a running classifier. A report later than the limit fails the
# test (review of #77: an unbounded wait let a classifier that reported 2 or 3 s late pass).
# Every such test's output therefore begins with the marker's event. The second-factor
# timeout line is used as a marker: it is an event of its own and has nothing to do with
# windows.

# record_events: in a piped test, between the classifier and jq: passes the events on and keeps
# a copy for seen_event. The copy is named after the `bash -c` that runs the pipeline (every
# part of a pipeline expands $$ to that shell's PID), so each pipeline has its own copy and a
# second pipeline in one test never sees the first one's events.
record_events() {
  tee "${LOG_DIR}/seen-events.$$"
}

# seen_event EVENT [COUNT]: true when the classifier of this pipeline has emitted EVENT at
# least COUNT times (default 1) so far.
seen_event() {
  local have
  have="$(grep -c -F "\"event\":\"$1\"" "${LOG_DIR}/seen-events.$$" 2>/dev/null)" || have=0
  [ "${have}" -ge "${2:-1}" ]
}

# await_event EVENT [COUNT] [LIMIT_S]: in the writer of a piped test, wait until seen_event
# EVENT COUNT holds, for at most LIMIT_S seconds from the call (default 60; a decimal fraction
# such as 2.5 is allowed), polled every 0.1 s. On time-out it says so on stderr, which `run`
# adds to the output, so the test fails on its exact output; it returns 1 and the writer goes
# on, so the test never hangs. The limit bounds lateness only when the classifier was reading
# before the window's line was written: a bounded await comes after the marker's event.
# Microseconds from EPOCHREALTIME, because SECONDS counts whole seconds (a limit of 2 could
# have ended anywhere between 1 and 2 s). bash writes EPOCHREALTIME with the locale's decimal
# point (a comma under de_DE.UTF-8, review of #77), so either is removed, as in sampler.bats.
await_event() {
  local limit="${3:-60}" whole frac="" limit_us start_us
  whole="${limit%%.*}"
  if [[ "${limit}" == *.* ]]; then frac="${limit#*.}"; fi
  frac="${frac}000000"
  limit_us=$((10#${whole:-0} * 1000000 + 10#${frac:0:6}))
  start_us="${EPOCHREALTIME/[.,]/}"
  until seen_event "$1" "${2:-1}"; do
    if [ "$((${EPOCHREALTIME/[.,]/} - start_us))" -ge "${limit_us}" ]; then
      echo "await_event: $1 not seen ${2:-1} time(s) within ${limit} s" >&2
      return 1
    fi
    sleep 0.1
  done
}
# The writers run in `bash -c`, which takes exported functions from its environment.
export -f record_events seen_event await_event

MARKER='2026-11-11 23:23:04:200 IBC: Re-login after second factor authentication timeout in 5 second'

@test "a window that closes within the grace period is not reported: IBC or the Gateway dealt with it" {
  export UNKNOWN_WINDOW_GRACE_S=2
  run bash -c "{ printf '%s\n' \
    '2026-11-15 15:15:41:567 IBC: detected dialog entitled: Warning; event=Opened' \
    '2026-11-15 15:15:41:567 IBC: Click button: I understand and accept' \
    '2026-11-15 15:15:41:645 IBC: detected dialog entitled: Warning; event=Activated' \
    '2026-11-15 15:15:41:645 IBC: detected dialog entitled: Warning; event=Focused' \
    '2026-11-15 15:15:41:858 IBC: detected dialog entitled: Warning; event=Closed'; sleep 6; } \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh'"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "a window still open after the grace period is reported once, while IBC keeps running" {
  export UNKNOWN_WINDOW_GRACE_S=1
  # The timeline starts at the first marker's event (the leading twofa_timeout). The second
  # marker shows that the window was NOT reported when it opened. The report must come within
  # 6 s of the window (the old bound: the login line came 6 s later); the login line comes once
  # the report is in and the window stayed open three grace periods more: it shows that the
  # window WAS reported while IBC kept running, and only once.
  run bash -c "{ printf '%s\n' '${MARKER}'; await_event twofa_timeout; printf '%s\n' \
    '2026-11-11 23:23:04:155 IBC: detected dialog entitled: Something New; event=Opened' \
    '2026-11-11 23:23:04:158 IBC: detected dialog entitled: Something New; event=Activated' \
    '2026-11-11 23:23:04:160 IBC: detected dialog entitled: Something New; event=Focused' \
    '${MARKER}'; await_event unknown_window 1 6; sleep 3; \
    printf '%s\n' '2026-11-11 23:23:09:000 IBC: Login has completed'; } \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh' | record_events | jq -r .event"
  [ "$status" -eq 0 ]
  [ "$output" == $'twofa_timeout\ntwofa_timeout\nunknown_window\nlogin_completed' ]
}

@test "a window is not reported before the grace period is over, not even a second before" {
  export UNKNOWN_WINDOW_GRACE_S=3
  # The timeline starts at the first marker's event (the leading twofa_timeout). The second
  # marker arrives 2.5 s after the window opened. The classifier reads the window's line no
  # sooner than it was written, so the window is due no sooner than 3 s after the writer wrote
  # it: a report a second early (at 2 s) would come before the marker. The report must then
  # come within 4 s of the marker (the old bound), 6.5 s after the window.
  run bash -c "{ printf '%s\n' '${MARKER}'; await_event twofa_timeout; printf '%s\n' \
    '2026-11-11 23:23:04:155 IBC: detected dialog entitled: Something New; event=Opened'; sleep 2.5; \
    printf '%s\n' '${MARKER}'; await_event unknown_window 1 4; } \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh' | record_events | jq -r .event"
  [ "$status" -eq 0 ]
  [ "$output" == $'twofa_timeout\ntwofa_timeout\nunknown_window' ]
}

@test "by default a window is reported after 10 seconds: not after 7, and by 14" {
  unset UNKNOWN_WINDOW_GRACE_S
  # Both bounds count from the classifier's reading of the window's line: the writer starts the
  # timeline once the first marker's event is out, so the window goes to a classifier that is
  # already reading (a start 6 s late moved the report behind the login line).
  run bash -c "{ printf '%s\n' '${MARKER}'; await_event twofa_timeout; printf '%s\n' \
    '2026-11-11 23:23:04:155 IBC: detected dialog entitled: Something New; event=Opened'; sleep 7; \
    printf '%s\n' '${MARKER}'; sleep 7; \
    printf '%s\n' '2026-11-11 23:23:18:000 IBC: Login has completed'; } \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh' | record_events | jq -r .event"
  [ "$status" -eq 0 ]
  [ "$output" == $'twofa_timeout\ntwofa_timeout\nunknown_window\nlogin_completed' ]
}

@test "a waiting window is reported while IBC keeps writing other lines" {
  export UNKNOWN_WINDOW_GRACE_S=1
  # The timeline starts at the marker's event (the leading twofa_timeout). Then a line every
  # 0.3 s until the window is reported, at most 20 lines (about 6 s, the old bound): the read
  # never runs into its time limit, so the report has to be made between two lines. A window
  # still not reported when the lines stop fails the test on the message.
  run bash -c "{ printf '%s\n' '${MARKER}'; await_event twofa_timeout; printf '%s\n' \
    '2026-11-11 23:23:04:155 IBC: detected dialog entitled: Something New; event=Opened'; \
    for n in \$(seq 1 20); do printf '%s\n' \"2026-11-11 23:23:05:000 IBC: chatter \${n}\"; sleep 0.3; \
      seen_event unknown_window && break; done; \
    seen_event unknown_window || echo 'unknown_window not seen while lines kept coming' >&2; \
    printf '%s\n' '2026-11-11 23:23:11:000 IBC: Login has completed'; } \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh' | record_events | jq -r .event"
  [ "$status" -eq 0 ]
  [ "$output" == $'twofa_timeout\nunknown_window\nlogin_completed' ]
}

@test "a flood of lines postpones the report of a due window only so far" {
  export UNKNOWN_WINDOW_GRACE_S=1
  # Lines that are already waiting are read before a due window is reported (one of them may
  # close it), but not without limit. 200,000 lines keep the classifier busy for many seconds
  # with input always waiting: the window must be reported long before the last of them. The
  # full pipe holds the writer back until the classifier reads, so a late start changes nothing;
  # a report after the login line would still be waited for, and fail the order.
  run bash -c "{ printf '%s\n' \
    '2026-11-11 23:23:04:155 IBC: detected dialog entitled: Something New; event=Opened'; \
    yes '2026-11-11 23:23:05:000 IBC: chatter' | head -n 200000; \
    printf '%s\n' '2026-11-11 23:23:11:000 IBC: Login has completed'; await_event unknown_window; } \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh' | record_events | jq -r .event"
  [ "$status" -eq 0 ]
  [ "$output" == $'unknown_window\nlogin_completed' ]
}

@test "a stream of lines always waiting postpones a due window by about a second, not more" {
  export UNKNOWN_WINDOW_GRACE_S=1
  # The timeline starts at the first marker's event (the leading twofa_timeout): a classifier
  # that started late caught up with a stream that had waited in a full pipe, and read the
  # second marker before the window was due. Then exactly 3 s of lines that are always waiting
  # (the writer is faster than the classifier). The window is due at 1 s and must be reported
  # by about 2 s, while the lines still come: the writer checks for the report when it stops
  # (a check that does not depend on how fast the classifier reads what is left in the pipe),
  # and the report must also come before the second marker, however many lines precede it.
  # The input stays open 2 s after the marker, in which a second report would show.
  run bash -c "{ printf '%s\n' '${MARKER}'; await_event twofa_timeout; printf '%s\n' \
    '2026-11-11 23:23:04:155 IBC: detected dialog entitled: Something New; event=Opened'; \
    end=\$((\${EPOCHREALTIME/[.,]/} + 3000000)); while [ \"\${EPOCHREALTIME/[.,]/}\" -lt \"\${end}\" ]; do \
      printf '2026-11-11 23:23:05:000 IBC: chatter\n%.0s' 1 2 3 4 5 6 7 8 9 10; done; \
    seen_event unknown_window || echo 'unknown_window not seen while lines kept coming' >&2; \
    printf '%s\n' '${MARKER}'; sleep 2; } \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh' | record_events | jq -r .event"
  [ "$status" -eq 0 ]
  [ "$output" == $'twofa_timeout\nunknown_window\ntwofa_timeout' ]
}

@test "a line whose UTF-8 characters arrive across many time limits keeps every byte" {
  # The classifier reads bytes (LC_ALL=C): in a UTF-8 locale bash can drop bytes when a timed
  # read ends inside a character. 28 windows fall due 0.1 s apart (3.0 s to 5.7 s) while the
  # title of the line that closes a window titled in multibyte characters arrives one byte at
  # a time (from 2.9 s, about 0.8 s): time limits end inside its characters. That window is
  # due at 5.8 s; if one byte were lost it would not close, and 29 windows would be reported.
  # The timeline starts at the marker's event (its count line, 1 twofa_timeout). The 28th
  # report must come within 3.5 s of the closing line's end (about 3.7 s), so by about 7.2 s:
  # 1.5 s after the last stray is due. (The old bound, the end of input 5 s after that line,
  # was 3 s past the last due time, which a report 3 s late reached as often as not.) The input
  # then stays open 3 s more, in which a 29th report would show.
  export UNKNOWN_WINDOW_GRACE_S=3 LC_ALL=C.UTF-8
  title=$'Pr\xc3\xbcfung \xe2\x82\xac\xf0\x9f\x98\x80\xc3\xa9\xe2\x82\xac\xf0\x9f\x98\x80\xc3\xa9\xe2\x82\xac'
  run bash -c "{ printf '%s\n' '${MARKER}'; await_event twofa_timeout; \
    for n in \$(seq 1 28); do printf '%s\n' \"2026-11-11 23:23:04:155 IBC: detected dialog entitled: Stray \${n}; event=Opened\"; sleep 0.1; done; \
    printf '%s\n' \"2026-11-11 23:23:07:000 IBC: detected dialog entitled: \${1}; event=Opened\"; sleep 0.1; \
    printf '%s' '2026-11-11 23:23:07:500 IBC: detected dialog entitled: '; \
    LC_ALL=C; title=\"\${1}\"; for ((i = 0; i < \${#title}; i++)); do printf '%s' \"\${title:i:1}\"; sleep 0.02; done; \
    printf '%s\n' '; event=Closed'; await_event unknown_window 28 3.5; sleep 3; } \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh' | record_events | jq -r .event | sort | uniq -c | tr -s ' '" _ "${title}"
  [ "$status" -eq 0 ]
  [ "$output" == $' 1 twofa_timeout\n 28 unknown_window' ]
}

@test "the end of IBC's output ends the wait: a window that went down with IBC is not reported" {
  export UNKNOWN_WINDOW_GRACE_S=60
  started="${SECONDS}"
  run classify '2026-11-11 23:23:04:155 IBC: detected dialog entitled: Something New; event=Opened'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  # The classifier ends with its input; it does not sit out the grace period.
  [ "$((SECONDS - started))" -lt 20 ]
}

@test "a new IBC ends the wait: a window of the Gateway process that was replaced is not reported" {
  export UNKNOWN_WINDOW_GRACE_S=1
  # ibcstart.sh starts the Gateway again inside one classifier run (daily restart, restart
  # after a second-factor timeout). The old process writes no Closed line for its windows.
  run bash -c "{ printf '%s\n' \
    '2026-11-11 23:23:04:155 IBC: detected dialog entitled: Something New; event=Opened' \
    '2026-11-11 23:23:04:900 IBC: version: 3.24.2'; sleep 5; } \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh' | jq -r .event"
  [ "$status" -eq 0 ]
  [ "$output" == "ibc_version" ]
}

@test "a window reported before a restart does not make the next answered one look unknown" {
  export UNKNOWN_WINDOW_GRACE_S=1
  # The timeline starts at the marker's event (the leading twofa_timeout). The first Warning
  # must be reported within 5 s (the old bound); the new IBC comes once it is, and the answered
  # Warning after it may not be.
  run bash -c "{ printf '%s\n' '${MARKER}'; await_event twofa_timeout; printf '%s\n' \
    '2026-11-11 23:23:04:155 IBC: detected dialog entitled: Warning; event=Opened'; await_event unknown_window 1 5; \
    printf '%s\n' \
    '2026-11-11 23:23:09:000 IBC: version: 3.24.2' \
    '2026-11-11 23:23:12:000 IBC: detected dialog entitled: Warning; event=Opened' \
    '2026-11-11 23:23:12:300 IBC: detected dialog entitled: Warning; event=Closed'; sleep 5; } \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh' | record_events | jq -r .event"
  [ "$status" -eq 0 ]
  [ "$output" == $'twofa_timeout\nunknown_window\nibc_version' ]
}

@test "of two windows with one title, the one that stays open is still reported" {
  export UNKNOWN_WINDOW_GRACE_S=1
  # The timeline starts at the marker's event (the leading twofa_timeout). Input open until the
  # report, which must come within 5 s (the old bound), and 2 s more: had the closing taken
  # neither, a second would show.
  run bash -c "{ printf '%s\n' '${MARKER}'; await_event twofa_timeout; printf '%s\n' \
    '2026-11-11 23:23:04:155 IBC: detected dialog entitled: Warning; event=Opened' \
    '2026-11-11 23:23:04:255 IBC: detected dialog entitled: Warning; event=Opened' \
    '2026-11-11 23:23:04:355 IBC: detected dialog entitled: Warning; event=Closed'; \
    await_event unknown_window 1 5; sleep 2; } \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh' | record_events | jq -r .event"
  [ "$status" -eq 0 ]
  [ "$output" == $'twofa_timeout\nunknown_window' ]
}

@test "a window that stays open keeps its due time when others with its title open and close" {
  export UNKNOWN_WINDOW_GRACE_S=5
  # The first Warning is never answered. One with the same title opens and closes every
  # second: each closing takes the NEWEST waiting window off the list, so the first is
  # reported 5 s after it opened, before the marker at 9 s, and not 5 s after the last answered one.
  # The timeline starts once the first marker's event is out, with a classifier that is reading.
  run bash -c "{ printf '%s\n' '${MARKER}'; await_event twofa_timeout; printf '%s\n' \
    '2026-11-11 23:23:04:155 IBC: detected dialog entitled: Warning; event=Opened'; \
    for n in \$(seq 1 9); do sleep 1; printf '%s\n' \
      '2026-11-11 23:23:05:000 IBC: detected dialog entitled: Warning; event=Opened' \
      '2026-11-11 23:23:05:300 IBC: detected dialog entitled: Warning; event=Closed'; done; \
    printf '%s\n' '${MARKER}'; await_event unknown_window; } \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh' | record_events | jq -r .event"
  [ "$status" -eq 0 ]
  [ "$output" == $'twofa_timeout\nunknown_window\ntwofa_timeout' ]
}

@test "after a window was reported, an answered window with its title is not reported" {
  export UNKNOWN_WINDOW_GRACE_S=1
  # The timeline starts at the marker's event (the leading twofa_timeout); the first Warning
  # must be reported within 5 s (the old bound), and the answered one after it may not be.
  run bash -c "{ printf '%s\n' '${MARKER}'; await_event twofa_timeout; printf '%s\n' \
    '2026-11-11 23:23:04:155 IBC: detected dialog entitled: Warning; event=Opened'; await_event unknown_window 1 5; \
    printf '%s\n' \
    '2026-11-11 23:23:08:155 IBC: detected dialog entitled: Warning; event=Opened' \
    '2026-11-11 23:23:08:255 IBC: detected dialog entitled: Warning; event=Closed'; sleep 5; } \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh' | record_events | jq -r .event"
  [ "$status" -eq 0 ]
  [ "$output" == $'twofa_timeout\nunknown_window' ]
}

@test "of two waiting windows the one that is due first is reported first, on time" {
  export UNKNOWN_WINDOW_GRACE_S=6
  # Opened at 0 s and at 4 s, so due at 6 s and at 10 s. The timeline starts once the first
  # marker's event is out, with a classifier that is already reading. The second marker comes
  # at 7 s: First must be reported before it, 1 s after its due time (the old marker at 8 s
  # left 2 s, which a report 2 s late reached as often as not), and Second within 4 s of it,
  # by 11 s.
  run bash -c "{ printf '%s\n' '${MARKER}'; await_event twofa_timeout; printf '%s\n' \
    '2026-11-11 23:23:04:155 IBC: detected dialog entitled: First; event=Opened'; sleep 4; \
    printf '%s\n' '2026-11-11 23:23:08:155 IBC: detected dialog entitled: Second; event=Opened'; sleep 3; \
    printf '%s\n' '${MARKER}'; await_event unknown_window 2 4; } \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh' | record_events | jq -r .event"
  [ "$status" -eq 0 ]
  [ "$output" == $'twofa_timeout\nunknown_window\ntwofa_timeout\nunknown_window' ]
}

@test "a window that only lost the focus is still open" {
  export UNKNOWN_WINDOW_GRACE_S=1
  # The timeline starts at the marker's event (the leading twofa_timeout); the report must
  # come within 5 s (the old bound).
  run bash -c "{ printf '%s\n' '${MARKER}'; await_event twofa_timeout; printf '%s\n' \
    '2026-11-11 23:23:04:155 IBC: detected dialog entitled: Something New; event=Opened' \
    '2026-11-11 23:23:04:255 IBC: detected dialog entitled: Something New; event=Lost focus' \
    '2026-11-11 23:23:04:256 IBC: detected dialog entitled: Something New; event=Deactivated'; \
    await_event unknown_window 1 5; } \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh' | record_events | jq -r .event"
  [ "$status" -eq 0 ]
  [ "$output" == $'twofa_timeout\nunknown_window' ]
}

@test "a title is compared as text: a closing window titled * closes no other" {
  export UNKNOWN_WINDOW_GRACE_S=1
  # The timeline starts at the marker's event (the leading twofa_timeout); the report must
  # come within 5 s (the old bound).
  run bash -c "{ printf '%s\n' '${MARKER}'; await_event twofa_timeout; printf '%s\n' \
    '2026-11-11 23:23:04:155 IBC: detected dialog entitled: Something New; event=Opened' \
    '2026-11-11 23:23:04:255 IBC: detected dialog entitled: *; event=Closed'; await_event unknown_window 1 5; } \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh' | record_events | jq -r .event"
  [ "$status" -eq 0 ]
  [ "$output" == $'twofa_timeout\nunknown_window' ]
}

@test "a title full of pattern characters closes the window of exactly that title" {
  export UNKNOWN_WINDOW_GRACE_S=1
  run bash -c "{ printf '%s\n' \
    '2026-11-11 23:23:04:355 IBC: detected dialog entitled: [x] what? * \$HOME \$(true); event=Opened' \
    '2026-11-11 23:23:04:455 IBC: detected dialog entitled: [x] what? * \$HOME \$(true); event=Closed'; sleep 5; } \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh' | jq -r .event"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "no more than 32 windows wait at a time: the first 32 are followed, a further one is not" {
  export UNKNOWN_WINDOW_GRACE_S=1
  # 40 windows open; windows 1, 2 and 40 close again. 1 and 2 were followed (two reports
  # less); 40 never was (its closing changes nothing): 30 reports. Had the oldest been dropped
  # to make room, 1 and 2 would no longer be followed and 40 would: 31. The timeline starts at
  # the marker's event (its count line, 1 twofa_timeout). The input stays open until the 30th
  # report, which must come within 5 s (the old bound), and 2 s more, in which a 31st would show.
  run bash -c "{ printf '%s\n' '${MARKER}'; await_event twofa_timeout; for n in \$(seq 1 40); do \
    printf '%s\n' \"2026-11-11 23:23:04:155 IBC: detected dialog entitled: Stray window \${n}; event=Opened\"; done; \
    printf '%s\n' \
    '2026-11-11 23:23:04:255 IBC: detected dialog entitled: Stray window 1; event=Closed' \
    '2026-11-11 23:23:04:255 IBC: detected dialog entitled: Stray window 2; event=Closed' \
    '2026-11-11 23:23:04:256 IBC: detected dialog entitled: Stray window 40; event=Closed'; \
    await_event unknown_window 30 5; sleep 2; } \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh' | record_events | jq -r .event | sort | uniq -c | tr -s ' '"
  [ "$status" -eq 0 ]
  [ "$output" == $' 1 twofa_timeout\n 30 unknown_window' ]
}

@test "a window is reported once however long it stays open" {
  export UNKNOWN_WINDOW_GRACE_S=1
  # The timeline starts at the marker's event (the leading twofa_timeout); the report must come
  # within 6 s (the old bound). After it the window stays open five grace periods more, then
  # closes.
  run bash -c "{ printf '%s\n' '${MARKER}'; await_event twofa_timeout; printf '%s\n' \
    '2026-11-11 23:23:04:155 IBC: detected dialog entitled: Something New; event=Opened'; \
    await_event unknown_window 1 6; sleep 5; \
    printf '%s\n' '2026-11-11 23:23:10:000 IBC: detected dialog entitled: Something New; event=Closed'; sleep 3; } \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh' | record_events | jq -r .event"
  [ "$status" -eq 0 ]
  [ "$output" == $'twofa_timeout\nunknown_window' ]
}

@test "a line that arrives in two pieces while a window is waiting is still one line, and the next is too" {
  export UNKNOWN_WINDOW_GRACE_S=1
  # The wait for the window ends between the two halves of the login line (the writer sends the
  # second half only once the window is reported): the halves must be joined again, or 'Login
  # has completed' would be lost (and with it the phase logged-in).
  # The line after it must not get the old half in front: the restart line is matched from
  # its first character. The marker, which used to follow the window's line, now comes first
  # and starts the timeline (the output is unchanged); the report must come within 5 s (the
  # old bound).
  run bash -c "{ printf '%s\n' '${MARKER}'; await_event twofa_timeout; printf '%s\n' \
    '2026-11-11 23:23:04:155 IBC: detected dialog entitled: Something New; event=Opened'; \
    printf '%s' '2026-11-11 23:23:05:000 IBC: Login has'; await_event unknown_window 1 5; printf '%s\n' ' completed' \
    'autorestart file found at /home/ibgateway/Jts/settings/abcdefgh/autorestart: authentication will not be required'; } \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh' | record_events | jq -r .event"
  [ "$status" -eq 0 ]
  [ "$output" == $'twofa_timeout\nunknown_window\nlogin_completed\ndaily_restart' ]
  [ "$(cat "${LOG_DIR}/state/phase")" == "restarting" ]
}

@test "a pause of the classifier does not turn an answered window into an unknown one" {
  export UNKNOWN_WINDOW_GRACE_S=2
  # The classifier is stopped (as a paused container or a suspended host stops it) right after
  # the window opened. IBC handles and closes the window 0.3 s later; when the classifier runs
  # again the grace period is long over AND the window's lines are in the pipe, the closing one
  # last (as in the real log). It must read them all before it decides: the limit on reading
  # first runs from the first postponement, not from the due time, or the long-overdue window
  # would be reported at the second line.
  fifo="${LOG_DIR}/ibc.fifo"
  mkfifo "${fifo}"
  "${BROKERSRE_LIB}/classify-ibc-log.sh" <"${fifo}" >"${LOG_DIR}/classified.jsonl" &
  classifier_pid=$!
  exec 9>"${fifo}"
  printf '%s\n' '2026-11-15 15:15:41:567 IBC: detected dialog entitled: Warning; event=Opened' >&9
  sleep 1
  kill -STOP "${classifier_pid}"
  printf '%s\n' \
    '2026-11-15 15:15:41:567 IBC: Click button: I understand and accept' \
    '2026-11-15 15:15:41:645 IBC: detected dialog entitled: Warning; event=Activated' \
    '2026-11-15 15:15:41:645 IBC: detected dialog entitled: Warning; event=Focused' \
    '2026-11-15 15:15:41:857 IBC: detected dialog entitled: Warning; event=Lost focus' \
    '2026-11-15 15:15:41:858 IBC: detected dialog entitled: Warning; event=Deactivated' \
    '2026-11-15 15:15:41:858 IBC: detected dialog entitled: Warning; event=Closed' >&9
  sleep 5
  kill -CONT "${classifier_pid}"
  sleep 2
  exec 9>&-
  wait "${classifier_pid}"
  [ ! -s "${LOG_DIR}/classified.jsonl" ]
}

@test "a last line without a line end is still classified" {
  run bash -c "printf '%s' '2026-11-01 09:03:07:000 IBC: Login has completed' | '${BROKERSRE_LIB}/classify-ibc-log.sh' | jq -r .event"
  [ "$status" -eq 0 ]
  [ "$output" == "login_completed" ]
}

@test "UNKNOWN_WINDOW_GRACE_S that is not a whole number of seconds falls back to the default" {
  # With the default (10 s) a window that closes at once is not reported; with 0 it would be.
  for bad in soon -1 1.5 ""; do
    export UNKNOWN_WINDOW_GRACE_S="${bad}"
    run classify \
      '2026-11-11 23:23:04:155 IBC: detected dialog entitled: Warning; event=Opened' \
      '2026-11-11 23:23:04:355 IBC: detected dialog entitled: Warning; event=Closed'
    [ "$status" -eq 0 ]
    [ -z "$output" ] || { echo "reported with UNKNOWN_WINDOW_GRACE_S='${bad}'"; false; }
  done
}

@test "UNKNOWN_WINDOW_GRACE_S with a leading zero is a decimal number of seconds" {
  export UNKNOWN_WINDOW_GRACE_S=08
  # bash reads 08 as a broken octal number; the classifier must not print an error or stop.
  # The timeline starts at the first marker's event; the second marker comes 7 s after the
  # window and the report within 2 s of it (both markers come before the report): 7 s < grace
  # <= about 9 s, which 8 s meets and a fallback to 0 s or to the default 10 s would not.
  run bash -c "{ printf '%s\n' '${MARKER}'; await_event twofa_timeout; printf '%s\n' \
    '2026-11-11 23:23:04:155 IBC: detected dialog entitled: Something New; event=Opened'; sleep 7; \
    printf '%s\n' '${MARKER}'; await_event unknown_window 1 2; } \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh' 2>&1 | record_events | jq -r .event"
  [ "$status" -eq 0 ]
  [ "$output" == $'twofa_timeout\ntwofa_timeout\nunknown_window' ]
}

@test "REAL completed paper logins (10.50.1g): version, login dialog, login completed, no unknown window" {
  REAL="${BATS_TEST_DIRNAME}/../../fixtures/ibc-real-paper-login.log"
  export UNKNOWN_WINDOW_GRACE_S=1
  # The pipe stays open well past the grace period: a window of the real log that the
  # classifier still waited for would be reported here.
  run bash -c "{ cat '${REAL}'; sleep 5; } | '${BROKERSRE_LIB}/classify-ibc-log.sh' | jq -r .event"
  [ "$status" -eq 0 ]
  # Two starts of one session. IBC's stop message between them ("Login has completed: exiting
  # via [File, Close] menu") is no login, and the windows of a normal paper login (the
  # start-up steps, the paper-account warning IBC accepts, the configuration dialog titled
  # with the account id) are no unknown windows.
  [ "$output" == $'ibc_version\nlogin_dialog\nlogin_completed\nibc_version\nlogin_dialog\nlogin_completed' ]
  [ "$(cat "${LOG_DIR}/state/phase")" == "logged-in" ]
}

@test "REAL completed paper logins: without the lines that close the warning, it is reported" {
  # The counterpart of the test above, on the same real log: take away IBC's report that the
  # paper-account warning closed, and the warning of the running Gateway is an unknown window.
  # (The warning of the first start is not reported here only because the replay reaches the
  # second IBC's version line within the grace period; in the real timeline it was due minutes
  # earlier and its Closed line, removed here, is what ended it.)
  # The timeline starts at the marker's event (the leading twofa_timeout). The input stays open
  # until the report, which must come within 5 s of the log (the old bound), and 2 s more, in
  # which a second one would show.
  REAL="${BATS_TEST_DIRNAME}/../../fixtures/ibc-real-paper-login.log"
  export UNKNOWN_WINDOW_GRACE_S=1
  run bash -c "{ printf '%s\n' '${MARKER}'; await_event twofa_timeout; \
    grep -v 'entitled: Warning; event=Closed' '${REAL}'; await_event unknown_window 1 5; sleep 2; } \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh' | record_events | jq -r .event"
  [ "$status" -eq 0 ]
  [ "$output" == $'twofa_timeout\nibc_version\nlogin_dialog\nlogin_completed\nibc_version\nlogin_dialog\nlogin_completed\nunknown_window' ]
}

@test "REAL completed paper logins: the dialogs IBC answers at once rely on the grace period" {
  # Deliberately not on the list of known windows: the paper-account "Warning", the
  # configuration dialog and the Gateway's "IBKR Gateway" confirmation. Each closed within the
  # second it opened, so the grace period covers them, and one that is not answered must be
  # reported. Without a grace period they are exactly the windows reported: two of each of the
  # first two (one per start), one confirmation.
  REAL="${BATS_TEST_DIRNAME}/../../fixtures/ibc-real-paper-login.log"
  export UNKNOWN_WINDOW_GRACE_S=0
  run bash -c "'${BROKERSRE_LIB}/classify-ibc-log.sh' < '${REAL}' | jq -r .event | grep -c unknown_window"
  [ "$output" == "5" ]
  [ "$(grep -c 'entitled: Warning; event=Opened' "${REAL}")" == "2" ]
  [ "$(grep -c 'dialog entitled: DUX000000 Trader Workstation Configuration (Simulated Trading); event=Opened' "${REAL}")" == "2" ]
  [ "$(grep -c 'dialog entitled: IBKR Gateway; event=Opened' "${REAL}")" == "1" ]
}

@test "REAL daily restart (10.50.1j): daily_restart, a new IBC, login dialog, login completed" {
  # The scheduled restart of a logged-in paper session, 2026-12-05 UTC: the Gateway's
  # pre-restart frame, its "Restart in progress" dialog, the start script's autorestart line,
  # then a new IBC that logs in without a second factor.
  REAL="${BATS_TEST_DIRNAME}/../../fixtures/ibc-real-paper-daily-restart.log"
  export UNKNOWN_WINDOW_GRACE_S=1
  run bash -c "{ cat '${REAL}'; sleep 5; } | '${BROKERSRE_LIB}/classify-ibc-log.sh' | jq -r .event"
  [ "$status" -eq 0 ]
  [ "$output" == $'daily_restart\nibc_version\nlogin_dialog\nlogin_completed' ]
  [ "$(cat "${LOG_DIR}/state/phase")" == "logged-in" ]
}

@test "REAL daily restart: the pre-restart Exit Session Setting frame is a known window" {
  # The Gateway opens it about 4.5 minutes before its daily restart and closes it when the
  # restart begins; nobody answers it. Unlisted, it was reported every day. Without a grace
  # period only two dialogs are reported, and on purpose: "Restart in progress", gone within a
  # second in the real timeline, so one still open after the grace is a stuck restart, and the
  # configuration dialog of the new login, which IBC closed within the second.
  REAL="${BATS_TEST_DIRNAME}/../../fixtures/ibc-real-paper-daily-restart.log"
  export UNKNOWN_WINDOW_GRACE_S=0
  run bash -c "'${BROKERSRE_LIB}/classify-ibc-log.sh' < '${REAL}' | jq -r .event | grep -c unknown_window"
  [ "$output" == "2" ]
  [ "$(grep -c 'entitled: Restart in progress; event=Opened' "${REAL}")" == "1" ]
  [ "$(grep -c 'dialog entitled: DUX000000 Trader Workstation Configuration (Simulated Trading); event=Opened' "${REAL}")" == "1" ]
  [ "$(grep -c 'Exit Session Setting (Simulated Trading); event=Opened' "${REAL}")" == "1" ]
}

@test "the Exit Session Setting frame of a live or paper account is known; a dialog of that title is not" {
  # The title starts with the account id; a live account has no "(Simulated Trading)" suffix.
  # The line is for frames, the kind seen: a DIALOG of that title may be waiting for an answer.
  export UNKNOWN_WINDOW_GRACE_S=0
  for title in "DUX000000 Exit Session Setting (Simulated Trading)" "UX000000 Exit Session Setting"; do
    run classify "2026-12-04 23:40:30:872 IBC: detected frame entitled: ${title}; event=Opened"
    [[ "$output" != *"unknown_window"* ]] || { echo "reported: ${title}"; false; }
  done
  run classify '2026-12-04 23:40:30:872 IBC: detected dialog entitled: UX000000 Exit Session Setting; event=Opened'
  [ "$output" == "unknown_window" ]
}

@test "a Re-login dialog and IBC's handling of it are one event (ReloginDialogHandler logs both)" {
  run classify '2026-11-11 23:23:04:155 IBC: detected dialog entitled: Re-login is required; event=Opened' \
    '2026-11-11 23:23:04:160 IBC: Re-login to session'
  [ "$output" == "relogin_required" ]
  [ "$(cat "${LOG_DIR}/state/phase")" == "login" ]
}

# IBC recognises the windows it handles by a title that CONTAINS a fixed text, without regard to
# case (SwingUtils.titleContains), and the Gateway decorates some titles with the account id and
# the trading mode ("DUX000000 Exit Session Setting (Simulated Trading)" in the real
# daily-restart log). So a window IBC handles is classified from the line IBC's handler logs,
# and the two rows that still read a title match its text anywhere in it. Each test ends its
# input with IBC's version line, so an empty or crashed classifier cannot pass it.
SENTINEL='2026-12-05 10:00:09:000 IBC: version: 3.24.2'

@test "a second-factor or rejected-login dialog is recognised by a title that contains its text" {
  run classify '2026-12-05 10:00:00:000 IBC: detected dialog entitled: DUX000000 Second Factor Authentication (Simulated Trading); event=Opened' "${SENTINEL}"
  [ "$output" == $'twofa_dialog\nibc_version' ]
  run classify '2026-12-05 10:00:00:000 IBC: detected frame entitled: DUX000000 Second Factor Authentication (Simulated Trading); event=Opened' "${SENTINEL}"
  [ "$output" == $'twofa_dialog\nibc_version' ]
  run classify '2026-12-05 10:00:00:000 IBC: detected dialog entitled: DUX000000 Unrecognized Username or Password (Simulated Trading); event=Opened' "${SENTINEL}"
  [ "$output" == $'login_failed_dialog\nlogin_latch_set\nibc_version' ]
}

# ibc-existing-session-scenarios.txt holds the six messages ExistingSessionDetectedDialogHandler
# logs (IBC 3.24.2, RocketEdge/ibc 94256a5), copied verbatim; IBC writes "(scenario" nowhere else.
@test "a competing session is IBC's scenario line, one for each way IBC can answer the dialog" {
  local message count=0
  while IFS= read -r message; do
    run classify "2026-12-05 10:00:00:001 IBC: ${message}" "${SENTINEL}"
    [ "$output" == $'existing_session\nibc_version' ] || { echo "${message}: got '${output}'"; false; }
    count=$((count + 1))
  done <"${BATS_TEST_DIRNAME}/../../fixtures/ibc-existing-session-scenarios.txt"
  [ "${count}" -eq 6 ]
}

# IBC answers with scenario 5 only while its own login state is LOGGED_IN, and keeps that
# session: the state does not change, so no "Login has completed" follows. A phase change here
# closed the API relay (start-socat.sh opens it in phase logged-in only) until the next login,
# while the session went on working (review of 2026-12-05, R1).
@test "a competing session that IBC answers by keeping this logged-in session leaves the phase logged-in" {
  run bash -c "printf '%s\n' \
    '2026-12-05 10:00:00:000 IBC: Login has completed' \
    '2026-12-05 10:05:00:000 IBC: Continue this session and let the other session exit (scenario 5)' \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh' | jq -r '.event + \" \" + .level'"
  [ "$output" == $'login_completed info\nexisting_session warn' ]
  [ "$(cat "${LOG_DIR}/state/phase")" == "logged-in" ]
}

@test "every other answer to a competing session sets the phase existing-session" {
  local message count=0
  while IFS= read -r message; do
    [[ "${message}" == *"(scenario 5)" ]] && continue
    rm -f "${LOG_DIR}/state/phase"
    printf '%s\n' '2026-12-05 10:00:00:000 IBC: Login has completed' "2026-12-05 10:05:00:000 IBC: ${message}" \
      | "${BROKERSRE_LIB}/classify-ibc-log.sh" >/dev/null
    [ "$(cat "${LOG_DIR}/state/phase")" == "existing-session" ] || { echo "${message}"; false; }
    count=$((count + 1))
  done <"${BATS_TEST_DIRNAME}/../../fixtures/ibc-existing-session-scenarios.txt"
  [ "${count}" -eq 5 ]
}

# IBC echoes the label text of a Gateway dialog it has no other handler for after "IBC: "
# (GatewayDialogHandler.java), so a row anchored only at "IBC: <word>" also matches Gateway
# text. ibc_version sets the phase login (closing the API relay) and ends every wait for a
# window; IBC's own line is "version: " and the version number, and nothing after it (review
# of 2026-12-05, R5 and S-5).
@test "Gateway text that IBC echoes and that begins with 'version' is no new IBC" {
  run bash -c "printf '%s\n' \
    '2026-12-05 10:00:00:000 IBC: Login has completed' \
    '2026-12-05 10:05:00:000 IBC: version 10.51 of IBKR Gateway is available' \
    '2026-12-05 10:05:00:500 IBC: version: 2 of the settings file is in use' \
    '2026-12-05 10:05:01:000 IBC: version: 3.24.2' \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh' | jq -r .event"
  [ "$output" == $'login_completed\nibc_version' ]
}

# The table's columns are separated by single tabs and the phase may be empty. read with
# IFS=$'\t' cannot parse that: a tab is IFS white space, so two tabs collapse into one and the
# level moves into the phase column.
@test "a table row with an empty phase changes no phase and keeps its level" {
  local table="${LOG_DIR}/table.tsv"
  printf 'probe_event\tIBC: probe$\t\twarn\nlogin_completed\tIBC: Login has completed$\tlogged-in\tinfo\n' >"${table}"
  run bash -c "printf '%s\n' '2026-12-05 10:00:00:000 IBC: Login has completed' '2026-12-05 10:00:01:000 IBC: probe' \
    | IBC_PATTERNS='${table}' '${BROKERSRE_LIB}/classify-ibc-log.sh' | jq -r '.event + \" \" + .level'"
  [ "$output" == $'login_completed info\nprobe_event warn' ]
  [ "$(cat "${LOG_DIR}/state/phase")" == "logged-in" ]
}

# A row of the wrong shape is skipped with a warning on stderr, never trusted (review of
# 2026-12-05, S-6). With a doubled tab the regex column was empty, and an empty regular
# expression matches every line: every IBC line became that row's event and the phase file got
# the regex text. The classifier is not stopped for it, because it reads IBC's output pipe; the
# other rows still classify. The last row counts even without a final newline.
@test "a malformed table row is skipped with a warning and the other rows still classify" {
  local table="${LOG_DIR}/table.tsv"
  printf '%s\n' \
    $'probe_a\t\tIBC: probe a$\tlogin\twarn' \
    $'probe_b\tIBC: probe b$\tbogus-phase\twarn' \
    $'probe_c\tIBC: probe c$\t\tloud' \
    $'probe_d\t\t\twarn' \
    $'\tIBC: probe e$\t\twarn' \
    $'probe_f\tIBC: probe f$\tstopped\twarn' \
    $'probe_g\tIBC: probe (g$\t\twarn' \
    $'probe_h\t(IBC: probe h)?\t\twarn' >"${table}"
  printf '%s' $'login_completed\tIBC: Login has completed$\tlogged-in\tinfo' >>"${table}"
  run bash -c "printf '%s\n' '2026-12-05 10:00:00:000 IBC: probe a' '2026-12-05 10:00:01:000 IBC: probe b' \
    '2026-12-05 10:00:02:000 IBC: probe c' '2026-12-05 10:00:03:000 IBC: probe e' \
    '2026-12-05 10:00:04:000 IBC: probe f' '2026-12-05 10:00:05:000 IBC: probe (g' \
    '2026-12-05 10:00:06:000 IBC: Login has completed' \
    | IBC_PATTERNS='${table}' '${BROKERSRE_LIB}/classify-ibc-log.sh' 2>'${LOG_DIR}/stderr' | jq -r .event"
  [ "$output" == "login_completed" ]
  [ "$(cat "${LOG_DIR}/state/phase")" == "logged-in" ]
  [ "$(grep -c '^classify-ibc-log: table.tsv line [1-8] skipped: ' "${LOG_DIR}/stderr")" -eq 8 ]
  [ "$(wc -l <"${LOG_DIR}/stderr")" -eq 8 ]
}

@test "a table saved with CRLF line ends still classifies, and the level carries no carriage return" {
  local table="${LOG_DIR}/table.tsv"
  printf 'probe_event\tIBC: probe$\t\twarn\r\n' >"${table}"
  run bash -c "printf '%s\n' '2026-12-05 10:00:00:000 IBC: probe' \
    | IBC_PATTERNS='${table}' '${BROKERSRE_LIB}/classify-ibc-log.sh' 2>&1 | jq -r '.event + \" \" + .level'"
  [ "$output" == "probe_event warn" ]
}

# The shipped table passes the loader's checks: a row the loader skips would lose its event in
# production without a failed test, so a malformed row fails here (review of 2026-12-05, S-6).
@test "every row of the shipped table is well formed" {
  run bash -c "'${BROKERSRE_LIB}/classify-ibc-log.sh' </dev/null 2>&1 >/dev/null"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run awk -F'\t' '!/^#/ && NF { rows++; if (NF != 4) bad++ } END { print rows + 0, bad + 0 }' "${IBC_PATTERNS}"
  [ "$output" == "13 0" ]
}

# The review of 2026-12-05 fed this to the title-based row: no event at all, because the title
# is cased as IBC's own source writes it and IBC closed the dialog within the grace period.
@test "a competing session counts whatever the dialog's title says, and an answered dialog is not reported" {
  export UNKNOWN_WINDOW_GRACE_S=1
  local title
  for title in "Existing Session Detected" "DUX000000 Existing session detected (Simulated Trading)"; do
    run bash -c "{ printf '%s\n' \
      '2026-12-05 10:00:00:000 IBC: detected dialog entitled: ${title}; event=Opened' \
      '2026-12-05 10:00:00:001 IBC: Continue this session and let the other session exit (scenario 5)' \
      '2026-12-05 10:00:00:200 IBC: detected dialog entitled: ${title}; event=Closed'; sleep 2; \
      printf '%s\n' '${SENTINEL}'; } | '${BROKERSRE_LIB}/classify-ibc-log.sh' | jq -r .event"
    [ "$output" == $'existing_session\nibc_version' ] || { echo "${title}: got '${output}'"; false; }
  done
}

@test "a re-login is IBC's own line, whatever the dialog's title says" {
  local title
  for title in "Re-login is required" "DUX000000 Re-login is required (Simulated Trading)" "Re-Login Is Required"; do
    run classify "2026-12-05 10:00:00:000 IBC: detected dialog entitled: ${title}; event=Opened" \
      '2026-12-05 10:00:00:005 IBC: Re-login to session' "${SENTINEL}"
    [ "$output" == $'relogin_required\nibc_version' ] || { echo "${title}: got '${output}'"; false; }
  done
}

# IBC logs "Re-login to session" before it looks for the button (ReloginDialogHandler); without
# one it logs an error and the dialog stays open. Both cases log the same line, so the grace
# period tells them apart: the dialog IBC answered closes within it, the other is still open
# after it (review of 2026-12-05, R4: with no grace period the test proved nothing about that).
@test "a Re-login dialog that IBC could not answer is reported as well as counted" {
  export UNKNOWN_WINDOW_GRACE_S=1
  local opened='2026-12-05 10:00:00:000 IBC: detected dialog entitled: Re-login is required; event=Opened'
  local handled='2026-12-05 10:00:00:005 IBC: Re-login to session'
  printf '%s\n' "${opened}" "${handled}" \
    '2026-12-05 10:00:00:200 IBC: detected dialog entitled: Re-login is required; event=Closed' \
    >"${LOG_DIR}/answered.log"
  printf '%s\n' "${opened}" "${handled}" \
    "2026-12-05 10:00:00:006 IBC: could not handle 'Re-login is required' dialog because the 'Re-login' button wasn't found." \
    >"${LOG_DIR}/unanswered.log"
  run bash -c "{ cat '${LOG_DIR}/answered.log'; sleep 2; printf '%s\n' '${SENTINEL}'; } \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh' | jq -r .event"
  [ "$output" == $'relogin_required\nibc_version' ]
  # The timeline starts at the marker's event (the leading twofa_timeout); the report must come
  # within 2 s of the dialog (the old bound: the sentinel came 2 s later).
  run bash -c "{ printf '%s\n' '${MARKER}'; await_event twofa_timeout; \
    cat '${LOG_DIR}/unanswered.log'; await_event unknown_window 1 2; printf '%s\n' '${SENTINEL}'; } \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh' | record_events | jq -r .event"
  [ "$output" == $'twofa_timeout\nrelogin_required\nunknown_window\nibc_version' ]
}

@test "a second-factor window in another case is still IBC's initiated line, and reported while open" {
  export UNKNOWN_WINDOW_GRACE_S=0
  run classify '2026-12-05 10:00:00:000 IBC: detected dialog entitled: SECOND FACTOR AUTHENTICATION; event=Opened' \
    '2026-12-05 10:00:00:001 IBC: Second Factor Authentication initiated' "${SENTINEL}"
  [ "$output" == $'unknown_window\ntwofa_initiated\nibc_version' ]
}

# Windows IBC answers at once are not on the list: answered, they close within the grace period
# like every answered dialog of the real logs; still open, IBC failed to answer them.
ANSWERED_AT_ONCE=(
  "dialog|Login Error"
  "dialog|Re-login is required"
  "dialog|Existing session detected"
  "dialog|DUX000000 Existing session detected (Simulated Trading)"
  "dialog|Tip of the Day"
  "dialog|Cryptocurrency order confirmation"
  "dialog|Order Preview"
  "frame|NSE Compliance"
)

@test "a window IBC answers at once is reported only when it stays open" {
  export UNKNOWN_WINDOW_GRACE_S=0
  local entry
  for entry in "${ANSWERED_AT_ONCE[@]}"; do
    run classify "2026-12-05 10:00:00:000 IBC: detected ${entry%%|*} entitled: ${entry#*|}; event=Opened" "${SENTINEL}"
    [ "$output" == $'unknown_window\nibc_version' ] || { echo "${entry}: got '${output}'"; false; }
  done
}

@test "a window IBC answers at once is not reported when it closes within the grace period" {
  export UNKNOWN_WINDOW_GRACE_S=1
  local entry lines=()
  for entry in "${ANSWERED_AT_ONCE[@]}"; do
    lines+=("2026-12-05 10:00:00:000 IBC: detected ${entry%%|*} entitled: ${entry#*|}; event=Opened")
    lines+=("2026-12-05 10:00:00:300 IBC: detected ${entry%%|*} entitled: ${entry#*|}; event=Closed")
  done
  printf '%s\n' "${lines[@]}" >"${LOG_DIR}/answered.log"
  run bash -c "{ cat '${LOG_DIR}/answered.log'; sleep 2; printf '%s\n' '${SENTINEL}'; } \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh' | jq -r .event"
  [ "$output" == "ibc_version" ]
}

# Windows that wait for a person and that nobody answers: the Gateway's rejected-login window
# when it is not the dialog its row reads, the password-expiry notice (this image sets
# DismissPasswordExpiryWarning=no), a Trades frame (IBC does nothing without ShowAllTrades) and
# the frame-only windows of IBC as dialogs.
@test "a window that nobody answers is reported, decorated or not" {
  export UNKNOWN_WINDOW_GRACE_S=0
  local entry
  for entry in "frame|Unrecognized Username or Password" \
    "frame|DUX000000 Existing session detected (Simulated Trading)" \
    "frame|DUX000000 Re-login is required (Simulated Trading)" \
    "frame|Password Notice" "frame|DUX000000 Password Notice (Simulated Trading)" \
    "frame|Trades" "dialog|NSE Compliance" "dialog|Password Notice"; do
    run classify "2026-12-05 10:00:00:000 IBC: detected ${entry%%|*} entitled: ${entry#*|}; event=Opened" "${SENTINEL}"
    [ "$output" == $'unknown_window\nibc_version' ] || { echo "${entry}: got '${output}'"; false; }
  done
}

# LoginFrameHandler wants a JFrame titled exactly "Login" or "New Login". A longer title, or a
# dialog of that title, is not IBC's login window.
@test "a title that only resembles the login frame is reported" {
  export UNKNOWN_WINDOW_GRACE_S=0
  local entry
  for entry in "dialog|Login" "dialog|New Login" "frame|DUX000000 Login (Simulated Trading)" \
    "frame|Login required" "dialog|Order Preview - AAPL"; do
    run classify "2026-12-05 10:00:00:000 IBC: detected ${entry%%|*} entitled: ${entry#*|}; event=Opened" "${SENTINEL}"
    [ "$output" == $'unknown_window\nibc_version' ] || { echo "${entry}: got '${output}'"; false; }
  done
}

# An empty title is exempt for frames only (review of 2026-12-05, S-4): the real logs show it
# on the Gateway's main frame between title changes, never on a dialog.
@test "a frame without a title is not reported, even with no grace period" {
  export UNKNOWN_WINDOW_GRACE_S=0
  run classify "2026-12-05 10:00:00:000 IBC: detected frame entitled: ; event=Opened" "${SENTINEL}"
  [ "$output" == "ibc_version" ]
}

# The generic lines of the list are for frames (review of 2026-12-05, R2): the Gateway's own
# windows and its start-up frame stay open as frames. Every DIALOG under such a title in the
# real logs (a confirmation titled "IBKR Gateway", the configuration dialog) closed within a
# second, so one still open is waiting for an answer. The code card prompt is not listed
# either (R3): IBC's second-factor handler leaves it open without a line when it cannot select
# a device.
@test "a dialog under a generic Gateway title, or a code card or configuration window, is reported when it stays open" {
  export UNKNOWN_WINDOW_GRACE_S=0
  local entry
  for entry in "dialog|IBKR Gateway" "dialog|IB Gateway" "dialog|Interactive Brokers Gateway" \
    "dialog|IBKR Trader Workstation" "dialog|Connection lost - IBKR Gateway" "dialog|** no title **" \
    "dialog|" \
    "dialog|Connecting to server (trying for another 19 seconds)" \
    "dialog|Attempt 3: connection error, will retry in 5 seconds" \
    "dialog|DUX000000 Trader Workstation Configuration (Simulated Trading)" "frame|Configuration" \
    "dialog|Security Code Card Authentication" \
    "frame|DUX000000 Security Code Card Authentication (Simulated Trading)"; do
    run classify "2026-12-05 10:00:00:000 IBC: detected ${entry%%|*} entitled: ${entry#*|}; event=Opened" "${SENTINEL}"
    [ "$output" == $'unknown_window\nibc_version' ] || { echo "${entry}: got '${output}'"; false; }
  done
}

# The four tests below come from reading IBC 3.24.2's source, not from a real log (L01): the
# first versions of these rows matched text IBC writes in another situation, or never writes.

@test "IBC's stop message is not a completed login (StopTask: 'Login has completed: exiting via ...')" {
  mkdir -p "${LOG_DIR}/state"
  echo stopping >"${LOG_DIR}/state/phase"
  run classify '2026-11-11 23:59:00:000 IBC: Login has completed: exiting via [File, Close] menu'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(cat "${LOG_DIR}/state/phase")" == "stopping" ]
}

@test "no classified line moves the phase out of stopping, stopped or exited" {
  mkdir -p "${LOG_DIR}/state"
  for phase in stopping stopped exited; do
    echo "${phase}" >"${LOG_DIR}/state/phase"
    run classify '2026-11-11 23:59:00:000 IBC: Login has completed' \
      '2026-11-11 23:59:00:100 IBC: Second Factor Authentication initiated' \
      '2026-11-11 23:59:00:200 IBC: version: 3.24.2'
    # The events are still reported: only the phase belongs to the entrypoint from here on.
    [ "$output" == $'login_completed\ntwofa_initiated\nibc_version' ]
    [ "$(cat "${LOG_DIR}/state/phase")" == "${phase}" ] || {
      echo "phase ${phase} became $(cat "${LOG_DIR}/state/phase")"
      return 1
    }
  done
}

@test "the daily restart is recognised from the start script's own line (no timestamp, no IBC prefix)" {
  run classify 'autorestart file found at /home/ibgateway/Jts/settings/abcdefgh/autorestart: authentication will not be required'
  [ "$output" == "daily_restart" ]
  [ "$(cat "${LOG_DIR}/state/phase")" == "restarting" ]
}

@test "the start script's other autorestart lines are not a restart" {
  run classify 'Finding autorestart file' \
    'WARNING: deleting extra autorestart file found at /home/ibgateway/Jts/settings/x/autorestart' \
    'WARNING: deleting first autorestart file found' \
    '2026-11-02 00:15:00:000 IBC: autorestart file found'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "a second-factor timeout is an event of its own" {
  run classify '2026-11-11 23:30:00:000 IBC: Re-login after second factor authentication timeout in 5 second'
  [ "$output" == "twofa_timeout" ]
}

@test "without TWOFA_MAX_PROMPTS the second factor is re-prompted without limit" {
  unset TWOFA_MAX_PROMPTS
  run classify \
    '2026-11-11 23:30:00:000 IBC: Second Factor Authentication initiated' \
    '2026-11-11 23:33:00:000 IBC: Second Factor Authentication initiated' \
    '2026-11-11 23:36:00:000 IBC: Second Factor Authentication initiated' \
    '2026-11-11 23:39:00:000 IBC: Second Factor Authentication initiated'
  [[ "$output" != *"needs_human"* ]]
  [ "$(cat "${LOG_DIR}/state/phase")" == "2fa-pending" ]
}

@test "after TWOFA_MAX_PROMPTS unanswered prompts the gateway asks for a human and stops IBC" {
  STUB="$(mktemp -d)"
  printf '%s\n' '#!/usr/bin/env bash' "printf '%s\n' \"\$*\" >>'${STUB}/calls'" >"${STUB}/ibc-cmd"
  chmod +x "${STUB}/ibc-cmd"
  export TWOFA_MAX_PROMPTS=2 IBC_CMD="${STUB}/ibc-cmd"
  run classify \
    '2026-11-11 23:30:00:000 IBC: Second Factor Authentication initiated' \
    '2026-11-11 23:33:00:000 IBC: Second Factor Authentication initiated' \
    '2026-11-11 23:36:00:000 IBC: Second Factor Authentication initiated'
  [ "$status" -eq 0 ]
  [ "$output" == $'twofa_initiated\ntwofa_initiated\ntwofa_initiated\nneeds_human' ]
  [ "$(cat "${LOG_DIR}/state/phase")" == "needs-human" ]
  # The stop request runs in the background; give it a moment, then expect exactly one STOP.
  for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "${STUB}/calls" ] && break; sleep 0.2; done
  [ "$(cat "${STUB}/calls")" == "STOP" ]
  rm -rf "${STUB}"
}

@test "a completed login resets the count of second-factor prompts" {
  export TWOFA_MAX_PROMPTS=2 IBC_CMD=/bin/true
  run classify \
    '2026-11-11 23:30:00:000 IBC: Second Factor Authentication initiated' \
    '2026-11-11 23:33:00:000 IBC: Second Factor Authentication initiated' \
    '2026-11-11 23:34:00:000 IBC: Login has completed' \
    '2026-11-12 23:30:00:000 IBC: Second Factor Authentication initiated' \
    '2026-11-12 23:33:00:000 IBC: Second Factor Authentication initiated'
  [[ "$output" != *"needs_human"* ]]
}

# The implicit prompt cap of a start after an expired session (ADR 0020, review Y3 and F1):
# start_ibc hands the classifier the cap the entrypoint computed for this start in
# BROKERSRE_FIRST_LOGIN_PROMPT_CAP (internal, not a setting). It applies only when
# TWOFA_MAX_PROMPTS sets no cap, and only until the start's first completed login: from then on
# the classifier applies TWOFA_MAX_PROMPTS as set (0, no cap). The re-review's probe 2: a capped
# start logged in, and the weekly prompts of the next week ended in needs_human.
@test "the implicit prompt cap holds the start's first login only, never the prompts after it" {
  local prompt='IBC: Second Factor Authentication initiated'
  unset TWOFA_MAX_PROMPTS
  export BROKERSRE_FIRST_LOGIN_PROMPT_CAP=3 IBC_CMD=/bin/true
  run classify \
    "2026-12-06 07:20:00:000 ${prompt}" \
    '2026-12-06 07:20:30:000 IBC: Login has completed' \
    "2026-12-13 06:00:00:000 ${prompt}" \
    "2026-12-13 06:03:10:000 ${prompt}" \
    "2026-12-13 06:06:20:000 ${prompt}" \
    "2026-12-13 06:09:30:000 ${prompt}"
  [ "$output" == $'twofa_initiated\nlogin_completed\ntwofa_initiated\ntwofa_initiated\ntwofa_initiated\ntwofa_initiated' ]
  [ "$(cat "${LOG_DIR}/state/phase")" == "2fa-pending" ]
  # Before the first completed login the implicit cap holds the start at the fourth prompt.
  rm -rf "${LOG_DIR}/state"
  run classify "2026-12-13 06:00:00:000 ${prompt}" "2026-12-13 06:03:10:000 ${prompt}" \
    "2026-12-13 06:06:20:000 ${prompt}" "2026-12-13 06:09:30:000 ${prompt}"
  [ "$output" == $'twofa_initiated\ntwofa_initiated\ntwofa_initiated\ntwofa_initiated\nneeds_human' ]
  [ "$(cat "${LOG_DIR}/state/phase")" == "needs-human" ]
}

@test "the implicit prompt cap holds across IBC relaunches until the start's first completed login" {
  # Verification of the F1 round (mutant m5): IBC's script starts IBC again within the same
  # start (a new `IBC: version:` line, the event ibc_version), and the prompts go on. A relaunch
  # is no completed login, so the implicit cap still counts every prompt.
  local prompt='IBC: Second Factor Authentication initiated' version='IBC: version: 3.24.2-rocketedge.2'
  unset TWOFA_MAX_PROMPTS
  export BROKERSRE_FIRST_LOGIN_PROMPT_CAP=3 IBC_CMD=/bin/true
  run classify \
    "2026-12-13 06:00:00:000 ${version}" "2026-12-13 06:00:10:000 ${prompt}" \
    "2026-12-13 06:04:00:000 ${version}" "2026-12-13 06:04:10:000 ${prompt}" \
    "2026-12-13 06:08:00:000 ${version}" "2026-12-13 06:08:10:000 ${prompt}" \
    "2026-12-13 06:12:00:000 ${version}" "2026-12-13 06:12:10:000 ${prompt}"
  [ "$output" == $'ibc_version\ntwofa_initiated\nibc_version\ntwofa_initiated\nibc_version\ntwofa_initiated\nibc_version\ntwofa_initiated\nneeds_human' ]
  [ "$(cat "${LOG_DIR}/state/phase")" == "needs-human" ]
}

@test "a TWOFA_MAX_PROMPTS that sets a cap applies before and after a completed login, whatever the implicit cap" {
  local prompt='IBC: Second Factor Authentication initiated'
  export BROKERSRE_FIRST_LOGIN_PROMPT_CAP=3 IBC_CMD=/bin/true
  TWOFA_MAX_PROMPTS=3 run classify \
    "2026-12-06 07:20:00:000 ${prompt}" \
    '2026-12-06 07:20:30:000 IBC: Login has completed' \
    "2026-12-13 06:00:00:000 ${prompt}" \
    "2026-12-13 06:03:10:000 ${prompt}" \
    "2026-12-13 06:06:20:000 ${prompt}" \
    "2026-12-13 06:09:30:000 ${prompt}"
  [ "$output" == $'twofa_initiated\nlogin_completed\ntwofa_initiated\ntwofa_initiated\ntwofa_initiated\ntwofa_initiated\nneeds_human' ]
  # The operator's cap, not the implicit one, holds the first login too.
  rm -rf "${LOG_DIR}/state"
  TWOFA_MAX_PROMPTS=5 run classify "2026-12-13 06:00:00:000 ${prompt}" "2026-12-13 06:03:10:000 ${prompt}" \
    "2026-12-13 06:06:20:000 ${prompt}" "2026-12-13 06:09:30:000 ${prompt}"
  [[ "$output" != *"needs_human"* ]]
}

@test "an implicit prompt cap that is not one to nine digits with no leading zero is no cap" {
  local prompt='IBC: Second Factor Authentication initiated' value
  unset TWOFA_MAX_PROMPTS
  export IBC_CMD=/bin/true
  for value in '' 0 03 three '3 ' 1000000000; do
    rm -rf "${LOG_DIR}/state"
    BROKERSRE_FIRST_LOGIN_PROMPT_CAP="${value}" run classify "2026-12-13 06:00:00:000 ${prompt}" \
      "2026-12-13 06:03:10:000 ${prompt}" "2026-12-13 06:06:20:000 ${prompt}" "2026-12-13 06:09:30:000 ${prompt}"
    [[ "$output" != *"needs_human"* ]] || { echo "[${value}] capped"; false; }
  done
}

@test "TWOFA_MAX_PROMPTS is read as the doctor reads it: ten or more digits are no cap, said nowhere" {
  # One reading for the classifier, the doctor and the entrypoint (twofa_max_prompts_setting):
  # the doctor warned that 0000000001 meant no cap while the classifier capped at 1, and bash's
  # test builtin cannot compare a number of 20 digits (it printed an error at every prompt).
  local value prompts=(
    '2026-11-11 23:30:00:000 IBC: Second Factor Authentication initiated'
    '2026-11-11 23:33:00:000 IBC: Second Factor Authentication initiated'
    '2026-11-11 23:36:00:000 IBC: Second Factor Authentication initiated'
  )
  export IBC_CMD=/bin/true
  for value in 0000000001 99999999999999999999; do
    rm -rf "${LOG_DIR}/state"
    printf '%s\n' "${prompts[@]}" \
      | TWOFA_MAX_PROMPTS="${value}" "${BROKERSRE_LIB}/classify-ibc-log.sh" >"${LOG_DIR}/out" 2>"${LOG_DIR}/err"
    ! grep -q needs_human "${LOG_DIR}/out" || { echo "${value} capped"; false; }
    [ ! -s "${LOG_DIR}/err" ] || { echo "${value}: $(cat "${LOG_DIR}/err")"; false; }
  done
  # Up to nine digits, leading zeros included, are a cap.
  rm -rf "${LOG_DIR}/state"
  TWOFA_MAX_PROMPTS=000000002 run classify "${prompts[@]}"
  [ "$output" == $'twofa_initiated\ntwofa_initiated\ntwofa_initiated\nneeds_human' ]
}

@test "the real fixtures are labelled as real and hold only IBC lines" {
  for name in ibc-real-failed-login.log ibc-real-paper-login.log; do
    REAL="${BATS_TEST_DIRNAME}/../../fixtures/${name}"
    run head -1 "${REAL}"
    [[ "$output" == "# REAL LOG, scrubbed"* ]] || { echo "${name}: ${output:0:60}"; false; }
    run bash -c "tail -n +2 '${REAL}' | grep -c -v -E '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]+ IBC: '"
    [ "$output" == "0" ] || { echo "${name}: ${output} lines that are not IBC lines"; false; }
  done
}

@test "the real daily-restart fixture is labelled as real; its one non-IBC line is the scrubbed autorestart line" {
  # The daily restart is recognised from the start script's own line, so the fixture keeps it,
  # with the per-user settings directory (derived from the login) replaced by a made-up name.
  REAL="${BATS_TEST_DIRNAME}/../../fixtures/ibc-real-paper-daily-restart.log"
  run head -1 "${REAL}"
  [[ "$output" == "# REAL LOG, scrubbed"* ]]
  run bash -c "tail -n +2 '${REAL}' | grep -v -E '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]+ IBC: '"
  [ "$output" == "autorestart file found at /home/ibgateway/Jts/settings/abcdefghijklmnopabcdefghijklmnopabcdefgh/autorestart: authentication will not be required" ]
}

@test "the real fixtures title their account windows with the made-up DUX000000 only" {
  # The Gateway puts the account id in front of these titles; a scrub that missed one would
  # publish a real id in this public repository.
  for name in ibc-real-paper-login.log ibc-real-paper-daily-restart.log; do
    REAL="${BATS_TEST_DIRNAME}/../../fixtures/${name}"
    run bash -c "grep -o -E 'entitled: [^ ;]+ (Exit Session Setting|Trader Workstation Configuration)' '${REAL}' \
      | cut -d' ' -f2 | sort -u"
    [ "$output" == "DUX000000" ] || { echo "${name}: ${output}"; false; }
  done
}

@test "the Re-login dialog's own reports are no event: IBC's Re-login to session line is" {
  run bash -c "printf '%s\n' \
    '2026-11-11 23:23:04:155 IBC: detected dialog entitled: Re-login is required; event=Opened' \
    '2026-11-11 23:23:04:158 IBC: detected dialog entitled: Re-login is required; event=Activated' \
    '2026-11-11 23:23:04:160 IBC: detected dialog entitled: Re-login is required; event=Focused' \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh'"
  [ -z "$output" ]
}

@test "a dialog that IBC reports as Opened, Activated and Focused is one event" {
  for title in "Unrecognized Username or Password"; do
    run bash -c "printf '%s\n' \
      '2026-11-11 23:23:04:155 IBC: detected dialog entitled: ${title}; event=Opened' \
      '2026-11-11 23:23:04:158 IBC: detected dialog entitled: ${title}; event=Activated' \
      '2026-11-11 23:23:04:160 IBC: detected dialog entitled: ${title}; event=Focused' \
      | '${BROKERSRE_LIB}/classify-ibc-log.sh' | grep -c -v '\"event\":\"login_latch_set\"'"
    # The dialog itself is one event (the record of a rejection is a second, different one).
    [ "$output" == "1" ]
  done
}

@test "the Gateway main window (same title as the login window) does not reset the phase" {
  mkdir -p "${LOG_DIR}/state"; echo logged-in > "${LOG_DIR}/state/phase"
  run bash -c "printf '%s\n' '2026-11-11 23:23:02:900 IBC: detected frame entitled: IBKR Gateway; event=Opened' | '${BROKERSRE_LIB}/classify-ibc-log.sh'"
  [ -z "$output" ]
  [ "$(cat "${LOG_DIR}/state/phase")" == "logged-in" ]
}

@test "timestamps are UTC ISO-8601 with milliseconds" {
  run bash -c "printf '%s\n' '2026-11-01 09:03:07:000 IBC: Login has completed' | '${BROKERSRE_LIB}/classify-ibc-log.sh' | jq -r .ts"
  [[ "$output" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z$ ]]
}

# --- H4: IBKR's weekly expiry of the session tokens (ADR 0020) ---------------------------------
# The message of the Gateway's "IBKR Gateway" dialog (seen on a screenshot of the paper soak,
# 2026-12-06), and the line the IBC fork 3.24.2-rocketedge.2 logs for it (GatewayDialogHandler,
# right after IBC's label echo). The line is synthetic until the first expiry on the new IBC.
EXPIRY_TEXT='Connection to server failed: The security tokens associated with your login credentials have expired (routinely) in accordance with our security protocols. Please manually enter your username and password to access IBKR Gateway.'
EXPIRY_LINE="2026-12-06 07:18:18:745 IBC: Gateway dialog text: ${EXPIRY_TEXT}"
EXPIRY_FIXTURE="${BATS_TEST_DIRNAME}/../../fixtures/ibc-real-session-expired.log"

# set_phase PHASE: the phase file as the entrypoint or the classifier left it.
set_phase() {
  mkdir -p "${LOG_DIR}/state"
  echo "$1" >"${LOG_DIR}/state/phase"
}

# marker_is_recent: the expired-session marker exists and holds an epoch of the last minute.
marker_is_recent() {
  local epoch now
  read -r epoch <"${RUN_DIR}/session-expired" || return 1
  [[ "${epoch}" =~ ^[0-9]+$ ]] || return 1
  now="$(date +%s)"
  [ "$((now - epoch))" -ge 0 ] && [ "$((now - epoch))" -le 60 ]
}

@test "the real expiry fixture is labelled as real; its one non-IBC line is the empty end of IBC's label echo" {
  run head -1 "${EXPIRY_FIXTURE}"
  [[ "$output" == "# REAL LOG, scrubbed"* ]]
  run bash -c "tail -n +2 '${EXPIRY_FIXTURE}' | grep -n -v -E '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]+ IBC: '"
  [ "$output" == "8:" ]
}

@test "REAL weekly expiry under IBC 3.24.2: nothing names the cause, the dialog is only an unknown window" {
  # Today's IBC echoes the dialog's labels only, so the classifier cannot tell an expired session
  # from any other dialog: the gap the IBC fork closes.
  export UNKNOWN_WINDOW_GRACE_S=0
  set_phase logged-in
  run bash -c "tail -n +2 '${EXPIRY_FIXTURE}' | '${BROKERSRE_LIB}/classify-ibc-log.sh' | jq -r .event"
  [ "$status" -eq 0 ]
  [ "$output" == "unknown_window" ]
  [ "$(cat "${LOG_DIR}/state/phase")" == "logged-in" ]
  [ ! -e "${RUN_DIR}/session-expired" ]
}

@test "the real expiry with the fork's dialog-text line: one session_expired, phase login, the marker, no unknown window" {
  export UNKNOWN_WINDOW_GRACE_S=1
  set_phase logged-in
  # The dialog opens and IBC echoes its labels (fixture lines 2 to 9), the fork's line follows,
  # then IBC's Activated and Focused reports of the same dialog (lines 10 and 11).
  { sed -n '2,9p' "${EXPIRY_FIXTURE}"; printf '%s\n' "${EXPIRY_LINE}"; sed -n '10,11p' "${EXPIRY_FIXTURE}"; } \
    >"${LOG_DIR}/expiry.log"
  # Input stays open past the grace period: the dialog would be reported by then if it still
  # counted as an unknown window.
  run bash -c "{ cat '${LOG_DIR}/expiry.log'; sleep 2; } | '${BROKERSRE_LIB}/classify-ibc-log.sh' | jq -r '.event + \" \" + .level'"
  [ "$status" -eq 0 ]
  [ "$output" == "session_expired warn" ]
  [ "$(cat "${LOG_DIR}/state/phase")" == "login" ]
  marker_is_recent
}

@test "the session_expired event carries fixed text, never IBKR's message" {
  set_phase logged-in
  run bash -c "printf '%s\n' '${EXPIRY_LINE}' | '${BROKERSRE_LIB}/classify-ibc-log.sh' | jq -r .msg"
  [ "$output" == "session_expired" ]
}

@test "the expiry text counts in a label echo, a continuation line, a Login error dump and in lower case" {
  local line
  for line in \
    "2026-12-06 07:18:18:744 IBC: ${EXPIRY_TEXT}" \
    'The security tokens associated with your login credentials have expired (routinely) in accordance with our security protocols.' \
    '<html><body>Connection to server failed: The security  tokens	associated with   your login credentials have expired (routinely)' \
    'security tokens associated with your login credentials have expired'; do
    set_phase logged-in
    rm -f "${RUN_DIR}/session-expired"
    run classify "${line}"
    [ "$output" == "session_expired" ] || { echo "not matched: ${line}"; false; }
    [ "$(cat "${LOG_DIR}/state/phase")" == "login" ]
    [ -e "${RUN_DIR}/session-expired" ]
  done
}

@test "the expiry text counts when the IBC fork has masked a user name that is one of its words" {
  # The fork shows [USERNAME] in place of a configured user name, as a whole word in any case
  # (SwingUtils.maskUserNames): a user name that equals a word of IBKR's phrase masks that word,
  # and a row on the plain words missed the expiry (review nit).
  local word text
  for word in security tokens associated with your login credentials have expired; do
    text="${EXPIRY_TEXT/ ${word} / [USERNAME] }"
    [ "${text}" != "${EXPIRY_TEXT}" ]
    set_phase logged-in
    run classify "2026-12-06 07:18:18:745 IBC: Gateway dialog text: ${text}"
    [ "$output" == "session_expired" ] || { echo "not matched with ${word} masked"; false; }
  done
  # The first word in sentence case, at the start of a continuation line, masked.
  run classify '[USERNAME] tokens associated with your login credentials have expired (routinely)'
  [ "$output" == "session_expired" ]
  # IBC masks the user name and the FIX user name: two words of the phrase masked.
  text="${EXPIRY_TEXT/ your login / [USERNAME] [USERNAME] }"
  run classify "2026-12-06 07:18:18:745 IBC: Gateway dialog text: ${text}"
  [ "$output" == "session_expired" ]
  # A mask stands for one word, never for two or for none.
  text="${EXPIRY_TEXT/ your login / [USERNAME] }"
  run classify "2026-12-06 07:18:18:745 IBC: Gateway dialog text: ${text}"
  [ -z "$output" ]
  text="${EXPIRY_TEXT/ your / [USERNAME] your }"
  run classify "2026-12-06 07:18:18:745 IBC: Gateway dialog text: ${text}"
  [ -z "$output" ]
}

@test "text that only resembles IBKR's expiry is no event" {
  local line
  set_phase logged-in
  for line in \
    '2026-12-06 07:18:18:745 IBC: Gateway dialog text: The security tokens associated with your login credentials will expire on Sunday' \
    '2026-12-06 07:18:18:745 IBC: Gateway dialog text: security tokens associated with your credentials have expired' \
    '2026-12-06 07:18:18:745 IBC: Gateway dialog text: security-tokens associated with your login credentials have expired' \
    '2026-12-06 07:18:18:745 IBC: Gateway dialog text: Connection to server failed: The specified user has multiple Paper Trading users associated with it'; do
    run classify "${line}"
    [ -z "$output" ] || { echo "matched: ${line}"; false; }
  done
  [ "$(cat "${LOG_DIR}/state/phase")" == "logged-in" ]
  [ ! -e "${RUN_DIR}/session-expired" ]
}

@test "an expiry from logged-in, login or restarting sets phase login and leaves the marker" {
  local phase
  for phase in logged-in login restarting; do
    set_phase "${phase}"
    rm -f "${RUN_DIR}/session-expired"
    run classify "${EXPIRY_LINE}"
    [ "$output" == "session_expired" ]
    [ "$(cat "${LOG_DIR}/state/phase")" == "login" ] || { echo "${phase} became $(cat "${LOG_DIR}/state/phase")"; false; }
    marker_is_recent || { echo "no marker from ${phase}"; false; }
  done
}

@test "an expiry in any other phase changes no phase and leaves no marker (a person or the entrypoint has it)" {
  local phase
  for phase in needs-human existing-session 2fa-pending stopping stopped exited test-mode starting; do
    set_phase "${phase}"
    run classify "${EXPIRY_LINE}"
    # The event still tells the operator.
    [ "$output" == "session_expired" ]
    [ "$(cat "${LOG_DIR}/state/phase")" == "${phase}" ] || { echo "${phase} became $(cat "${LOG_DIR}/state/phase")"; false; }
    [ ! -e "${RUN_DIR}/session-expired" ] || { echo "marker from ${phase}"; false; }
  done
}

@test "an expiry without a phase file leaves no marker" {
  run classify "${EXPIRY_LINE}"
  [ "$output" == "session_expired" ]
  [ ! -e "${RUN_DIR}/session-expired" ]
}

@test "the session_expired row is the table's first row, so no other row can take its lines" {
  run bash -c "grep -v -E '^(#|$)' '${IBC_PATTERNS}' | head -1 | cut -f1,3,4"
  [ "$output" == $'session_expired\t\twarn' ]
}

@test "a completed login after the expiry removes the marker" {
  set_phase logged-in
  run classify "${EXPIRY_LINE}" '2026-12-06 07:19:30:000 IBC: Login has completed'
  [ "$output" == $'session_expired\nlogin_completed' ]
  [ "$(cat "${LOG_DIR}/state/phase")" == "logged-in" ]
  [ ! -e "${RUN_DIR}/session-expired" ]
}

@test "a completed login removes the marker before it writes logged-in, whatever its phase row says" {
  # The watchdog trips from logged-in when it finds the marker: a marker still there when
  # logged-in is written would end the fresh login (review G1). The library is copied and
  # phase_write wrapped to record, at each write, whether the marker exists.
  local lib="${LOG_DIR}/lib" table="${LOG_DIR}/patterns.tsv"
  cp -R "${BROKERSRE_LIB}/." "${lib}/"
  cat >>"${lib}/log.sh" <<'WRAP'
eval "orig_$(declare -f phase_write)"
phase_write() {
  if [ -e "${RUN_DIR}/session-expired" ]; then
    echo "$1 marker" >>"${LOG_DIR}/writes"
  else
    echo "$1 none" >>"${LOG_DIR}/writes"
  fi
  orig_phase_write "$@"
}
WRAP
  set_phase logged-in
  run bash -c "printf '%s\n' '${EXPIRY_LINE}' '2026-12-06 07:19:30:000 IBC: Login has completed' \
    | '${lib}/classify-ibc-log.sh' | jq -r .event"
  [ "$output" == $'session_expired\nlogin_completed' ]
  [ "$(cat "${LOG_DIR}/writes")" == $'login none\nlogged-in none' ] || { cat "${LOG_DIR}/writes"; false; }
  # Keyed to the event, not to its phase: a table whose login_completed row sets no phase
  # still removes the marker.
  sed -E 's/^(login_completed\t[^\t]*\t)logged-in\t/\1\t/' "${IBC_PATTERNS}" >"${table}"
  ! cmp -s "${table}" "${IBC_PATTERNS}" || false
  rm -f "${LOG_DIR}/writes"
  set_phase logged-in
  run bash -c "printf '%s\n' '${EXPIRY_LINE}' '2026-12-06 07:19:30:000 IBC: Login has completed' \
    | IBC_PATTERNS='${table}' '${lib}/classify-ibc-log.sh' | jq -r .event"
  [ "$output" == $'session_expired\nlogin_completed' ]
  [ "$(cat "${LOG_DIR}/writes")" == "login none" ]
  [ ! -e "${RUN_DIR}/session-expired" ]
}

@test "IBC's stop message after the expiry keeps the marker (it is no login)" {
  set_phase logged-in
  run classify "${EXPIRY_LINE}" '2026-12-06 07:36:34:043 IBC: Login has completed: exiting via [File, Close] menu'
  [ "$output" == "session_expired" ]
  marker_is_recent
}

@test "a phase file that cannot be written still leaves the marker" {
  if [ "$(id -u)" -eq 0 ]; then skip "root ignores directory permissions"; fi
  set_phase logged-in
  chmod 0500 "${LOG_DIR}/state"
  run classify "${EXPIRY_LINE}"
  [ "$output" == "session_expired" ]
  [ "$(cat "${LOG_DIR}/state/phase")" == "logged-in" ]
  marker_is_recent
}

@test "after the second-factor cap no expiry leaves a marker, even when needs-human could not be written" {
  if [ "$(id -u)" -eq 0 ]; then skip "root ignores directory permissions"; fi
  export TWOFA_MAX_PROMPTS=1 IBC_CMD=/bin/true
  set_phase logged-in
  chmod 0500 "${LOG_DIR}/state"
  run classify \
    '2026-12-06 07:00:00:000 IBC: Second Factor Authentication initiated' \
    '2026-12-06 07:03:10:000 IBC: Second Factor Authentication initiated' \
    "${EXPIRY_LINE}"
  [ "$output" == $'twofa_initiated\ntwofa_initiated\nneeds_human\nsession_expired' ]
  [ ! -e "${RUN_DIR}/session-expired" ]
}

@test "an expiry that asks for no trip keeps following IBKR's dialog, which is then reported" {
  # Only a requested trip ends the dialog. In 2fa-pending (or a stop, or the prompt cap's hold)
  # the dialog stays open, and nothing but unknown_window would point a person at it (review
  # nit: forget_windows ran before the phase checks).
  # The timeline starts at an anchor's event, as with the marker elsewhere, but the marker
  # would move 2fa-pending to login: the anchor is IBC's scenario-5 line, an event (the leading
  # existing_session) that changes no phase. The report must come within 2 s of the dialog
  # (the old bound gave 2.5 s, which left a report 2 s late only half a second).
  export UNKNOWN_WINDOW_GRACE_S=1
  local phase anchor='2026-12-06 07:17:00:000 IBC: Continue this session and let the other session exit (scenario 5)'
  for phase in 2fa-pending stopping; do
    set_phase "${phase}"
    run bash -c "{ printf '%s\n' '${anchor}'; await_event existing_session; \
      sed -n '7p' '${EXPIRY_FIXTURE}'; printf '%s\n' '${EXPIRY_LINE}'; await_event unknown_window 1 2; } \
      | '${BROKERSRE_LIB}/classify-ibc-log.sh' | record_events | jq -r .event"
    [ "$output" == $'existing_session\nsession_expired\nunknown_window' ] || { echo "${phase}: ${output}"; false; }
    [ "$(cat "${LOG_DIR}/state/phase")" == "${phase}" ] || { echo "the anchor moved ${phase}"; false; }
  done
  # From logged-in the trip is asked for and the dialog is no longer waited for.
  set_phase logged-in
  run bash -c "{ sed -n '7p' '${EXPIRY_FIXTURE}'; printf '%s\n' '${EXPIRY_LINE}'; sleep 2.5; } \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh' | jq -r .event"
  [ "$output" == "session_expired" ]
}

@test "an expiry after the prompt cap's hold removes a marker an earlier expiry left" {
  # The hold may have failed to write needs-human (a full log volume), so the phase can still
  # read logged-in, where the watchdog would trip on a marker left from before the hold.
  if [ "$(id -u)" -eq 0 ]; then skip "root ignores directory permissions"; fi
  export TWOFA_MAX_PROMPTS=1 IBC_CMD=/bin/true
  set_phase logged-in
  chmod 0500 "${LOG_DIR}/state"
  run classify \
    "${EXPIRY_LINE}" \
    '2026-12-06 07:20:00:000 IBC: Second Factor Authentication initiated' \
    '2026-12-06 07:23:10:000 IBC: Second Factor Authentication initiated'
  [ "$output" == $'session_expired\ntwofa_initiated\ntwofa_initiated\nneeds_human' ]
  marker_is_recent
  run classify \
    '2026-12-06 07:30:00:000 IBC: Second Factor Authentication initiated' \
    '2026-12-06 07:33:10:000 IBC: Second Factor Authentication initiated' \
    "${EXPIRY_LINE}"
  [ "$output" == $'twofa_initiated\ntwofa_initiated\nneeds_human\nsession_expired' ]
  [ ! -e "${RUN_DIR}/session-expired" ]
}

@test "a marker that cannot be written is said on stderr and the classifier goes on" {
  if [ "$(id -u)" -eq 0 ]; then skip "root ignores directory permissions"; fi
  set_phase logged-in
  chmod 0500 "${RUN_DIR}"
  run bash -c "printf '%s\n' '${EXPIRY_LINE}' '2026-12-06 07:19:30:000 IBC: Login has completed' \
    | '${BROKERSRE_LIB}/classify-ibc-log.sh' 2>'${LOG_DIR}/stderr' | jq -r .event"
  [ "$status" -eq 0 ]
  [ "$output" == $'session_expired\nlogin_completed' ]
  [ "$(cat "${LOG_DIR}/stderr")" == "classify-ibc-log: cannot write ${RUN_DIR}/session-expired: the liveness watchdog will not end the expired session" ]
}
