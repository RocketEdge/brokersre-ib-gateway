#!/usr/bin/env bats
# Unit tests for restart-budget.sh, the crash-loop breaker (ADR 0019, H2).
#
# Why it exists: every container restart is a full IBKR login (on a live account a second-factor
# push to a phone), and a restart policy never gives up. The budget counts the quick failures of
# recent starts and, past RESTART_BUDGET of them, makes the next start hold for a person instead
# of logging in again. The rule under test (a streak, counted from the newest start back):
#   only starts AFTER the last requested stop count; a start is a quick failure when it lived
#   less than RESTART_BUDGET_MIN_UPTIME_S and began within RESTART_BUDGET_WINDOW_S of the start
#   after it (the newest: of now). The first start that lived longer, began earlier, or lies in
#   the future (a clock stepped back) ends the streak. A start's life ends at its `end` line,
#   else at the next start (a kill writes nothing), else now.
# Why a streak and not "starts within the last WINDOW": with a window of 1800 s and a budget of
# 5, a failure that recurs more than 360 s apart was never held, and every watchdog trip takes
# longer than that (review of 2026-12-05, C1).
# A record that cannot be read never holds a start. The clock is the RESTART_BUDGET_NOW hook.

bats_require_minimum_version 1.5.0

setup() {
  : "${BROKERSRE_LIB:?set BROKERSRE_LIB to rootfs/usr/local/lib/brokersre}"
  WORK="$(mktemp -d)"
  export LOG_DIR="${WORK}/logs" BOOT_ID="0123456789abcdef"
  unset RESTART_BUDGET RESTART_BUDGET_WINDOW_S RESTART_BUDGET_MIN_UPTIME_S RESTART_BUDGET_NOW
  mkdir -p "${LOG_DIR}/state"
  RECORD="${LOG_DIR}/state/restart-budget"
  set -u
  source "${BROKERSRE_LIB}/log.sh"
  source "${BROKERSRE_LIB}/restart-budget.sh"
}

teardown() {
  rm -rf "${WORK}"
}

# starts_every GAP COUNT FIRST: append COUNT start lines GAP seconds apart from epoch FIRST,
# with no end lines (each one killed or ended without a record).
starts_every() {
  local gap="$1" count="$2" t="$3" i
  for ((i = 1; i <= count; i++)); do
    printf 'v1 start %s b%015d\n' "${t}" "${i}" >>"${RECORD}"
    t=$((t + gap))
  done
}

@test "no record: no quick failure and the budget is not exhausted" {
  export RESTART_BUDGET_NOW=1000000
  run restart_budget_quick_failures
  [ "${status}" -eq 0 ]
  [ "${output}" = "0" ]
  run restart_budget_exhausted
  [ "${status}" -eq 1 ]
}

@test "five starts that each lived a minute exhaust the default budget of five" {
  starts_every 60 5 1000000
  export RESTART_BUDGET_NOW=$((1000000 + 5 * 60))
  run restart_budget_quick_failures
  [ "${output}" = "5" ]
  run restart_budget_exhausted
  [ "${status}" -eq 0 ]
}

@test "four quick failures stay within the default budget" {
  starts_every 60 4 1000000
  export RESTART_BUDGET_NOW=$((1000000 + 4 * 60))
  run restart_budget_quick_failures
  [ "${output}" = "4" ]
  run restart_budget_exhausted
  [ "${status}" -eq 1 ]
}

# ended_starts_every GAP COUNT FIRST KIND LIFE: append COUNT starts GAP seconds apart from epoch
# FIRST, each with an end line of KIND LIFE seconds after its start.
ended_starts_every() {
  local gap="$1" count="$2" t="$3" kind="$4" life="$5" i
  for ((i = 1; i <= count; i++)); do
    printf 'v1 start %s e%015d\nv1 end %s e%015d %s\n' "${t}" "${i}" $((t + life)) "${i}" "${kind}" >>"${RECORD}"
    t=$((t + gap))
  done
}

@test "a hung Gateway the watchdog ends every 450 s is held by the sixth start (defaults)" {
  # The default watchdog cycle: login, 180 s grace, six failed probes 30 s apart, the stop and the
  # restart: about 380 to 600 s. With the former window rule (1800 s) only four fitted.
  ended_starts_every 450 5 1000000 liveness 20
  export RESTART_BUDGET_NOW=$((1000000 + 5 * 450))
  run restart_budget_quick_failures
  [ "${output}" = "5" ]
  run restart_budget_exhausted
  [ "${status}" -eq 0 ]
}

@test "failures 361 s apart exhaust the default budget" {
  ended_starts_every 361 5 1000000 ibc 300
  export RESTART_BUDGET_NOW=$((1000000 + 5 * 361))
  run restart_budget_exhausted
  [ "${status}" -eq 0 ]
}

@test "a gap longer than the window between two starts ends the streak" {
  # Two quick failures, then 2000 s of nothing (the container stayed down), then two more.
  ended_starts_every 60 2 1000000 ibc 30
  ended_starts_every 60 2 1002060 ibc 30
  export RESTART_BUDGET_NOW=1002180
  run restart_budget_quick_failures
  [ "${output}" = "2" ]
}

@test "the newest start must lie within the window of now" {
  # Five quick failures, then the container was started by hand a day later.
  ended_starts_every 60 5 1000000 ibc 30
  export RESTART_BUDGET_NOW=$((1000240 + 86400))
  run restart_budget_quick_failures
  [ "${output}" = "0" ]
  run restart_budget_exhausted
  [ "${status}" -eq 1 ]
}

@test "a start that lived long ends the streak of quick failures before it" {
  ended_starts_every 60 3 1000000 ibc 30
  # A healthy run of an hour, then two quick failures.
  printf '%s\n' 'v1 start 1000180 f000000000000001' 'v1 end 1003780 f000000000000001 ibc' >>"${RECORD}"
  ended_starts_every 60 2 1003800 ibc 30
  export RESTART_BUDGET_NOW=1003920
  run restart_budget_quick_failures
  [ "${output}" = "2" ]
}

@test "a start recorded in the future (the clock was stepped back) never holds" {
  ended_starts_every 60 5 2000000 ibc 30
  export RESTART_BUDGET_NOW=1000000
  run restart_budget_quick_failures
  [ "${output}" = "0" ]
  run restart_budget_exhausted
  [ "${status}" -eq 1 ]
}

@test "an end before its own start (a clock step) is not a quick failure" {
  printf '%s\n' 'v1 start 1000000 g000000000000001' 'v1 end 999000 g000000000000001 ibc' >"${RECORD}"
  export RESTART_BUDGET_NOW=1000060
  run restart_budget_quick_failures
  [ "${output}" = "0" ]
}

@test "an epoch with a leading zero is skipped and nothing but the count is printed" {
  printf '%s\n' 'v1 start 0999999 h000000000000001' 'v1 end 0999999 h000000000000001 ibc' >"${RECORD}"
  starts_every 60 2 1000000
  export RESTART_BUDGET_NOW=1000120
  run restart_budget_quick_failures
  [ "${output}" = "2" ]
}

@test "a budget above 49 can be reached: the record keeps two lines per counted start" {
  local t=1000000 i
  export RESTART_BUDGET=80
  for ((i = 0; i < 85; i++)); do
    # Every container start has a boot id of its own; end lines are matched by it.
    BOOT_ID="$(printf 'c%015d' "${i}")"
    RESTART_BUDGET_NOW="${t}" restart_budget_record_start
    RESTART_BUDGET_NOW=$((t + 30)) restart_budget_record_end ibc
    t=$((t + 60))
  done
  export RESTART_BUDGET_NOW="${t}"
  run restart_budget_quick_failures
  [ "${output}" -ge 80 ]
  run restart_budget_exhausted
  [ "${status}" -eq 0 ]
}

@test "a start that lived at least the minimum uptime is not a quick failure" {
  starts_every 600 3 1000000
  export RESTART_BUDGET_NOW=$((1000000 + 3 * 600))
  run restart_budget_quick_failures
  [ "${output}" = "0" ]
}

@test "the end line, not the next start, ends a recorded life" {
  printf '%s\n' 'v1 start 1000000 b000000000000001' 'v1 end 1000030 b000000000000001 ibc' \
    'v1 start 1000700 b000000000000002' >"${RECORD}"
  export RESTART_BUDGET_NOW=1000760
  # The first lived 30 s by its end line (quick); measured to the next start it would be 700 s.
  run restart_budget_quick_failures
  [ "${output}" = "2" ]
}

@test "the newest start without an end line lives until now" {
  printf '%s\n' 'v1 start 1000000 b000000000000001' >"${RECORD}"
  RESTART_BUDGET_NOW=1000100 run restart_budget_quick_failures
  [ "${output}" = "1" ]
  RESTART_BUDGET_NOW=1000700 run restart_budget_quick_failures
  [ "${output}" = "0" ]
}

@test "a requested stop gives the next start a fresh budget" {
  starts_every 60 5 1000000
  printf '%s\n' 'v1 start 1000300 b000000000000006' 'v1 end 1000320 b000000000000006 requested' >>"${RECORD}"
  export RESTART_BUDGET_NOW=1000330
  run restart_budget_quick_failures
  [ "${output}" = "0" ]
  run restart_budget_exhausted
  [ "${status}" -eq 1 ]
}

@test "quick failures after a requested stop count again" {
  starts_every 60 5 1000000
  printf '%s\n' 'v1 start 1000300 b000000000000006' 'v1 end 1000320 b000000000000006 requested' >>"${RECORD}"
  starts_every 60 2 1000400
  export RESTART_BUDGET_NOW=1000520
  run restart_budget_quick_failures
  [ "${output}" = "2" ]
}

@test "a failed preflight is a quick failure like any other unrequested end" {
  local i
  for i in 1 2 3 4 5; do
    printf 'v1 start %s b00000000000000%s\nv1 end %s b00000000000000%s preflight\n' \
      $((1000000 + i * 60)) "${i}" $((1000001 + i * 60)) "${i}" >>"${RECORD}"
  done
  export RESTART_BUDGET_NOW=1000400
  run restart_budget_quick_failures
  [ "${output}" = "5" ]
}

@test "unreadable lines are skipped and never hold a start" {
  printf '%s\n' 'garbage' 'v2 start 1000000 b000000000000001' 'v1 start notanumber b1' \
    'v1 start 1000000' 'v1 end 1000001 b000000000000009 exploded' >"${RECORD}"
  starts_every 60 4 1000000
  export RESTART_BUDGET_NOW=1000240
  run restart_budget_quick_failures
  [ "${output}" = "4" ]
  run restart_budget_exhausted
  [ "${status}" -eq 1 ]
}

@test "a record that is not a readable file never holds a start" {
  mkdir "${RECORD}"
  export RESTART_BUDGET_NOW=1000000
  run restart_budget_quick_failures
  [ "${output}" = "0" ]
  run restart_budget_exhausted
  [ "${status}" -eq 1 ]
}

@test "RESTART_BUDGET=0 switches the breaker off" {
  starts_every 10 20 1000000
  export RESTART_BUDGET=0 RESTART_BUDGET_NOW=1000200
  run restart_budget_exhausted
  [ "${status}" -eq 1 ]
}

@test "the limit, the window and the minimum uptime are settings" {
  starts_every 100 2 1000000
  export RESTART_BUDGET=2 RESTART_BUDGET_WINDOW_S=300 RESTART_BUDGET_MIN_UPTIME_S=150
  export RESTART_BUDGET_NOW=1000200
  run restart_budget_quick_failures
  [ "${output}" = "2" ]
  run restart_budget_exhausted
  [ "${status}" -eq 0 ]
  RESTART_BUDGET_MIN_UPTIME_S=50 run restart_budget_quick_failures
  [ "${output}" = "0" ]
  RESTART_BUDGET_WINDOW_S=99 run restart_budget_quick_failures
  [ "${output}" = "0" ]
}

@test "record_end takes the moment the start stopped being useful" {
  RESTART_BUDGET_NOW=1000000 restart_budget_record_start
  # The watchdog's last answered handshake, before the end itself.
  RESTART_BUDGET_NOW=1000500 restart_budget_record_end liveness 1000100
  # This start's own moment means a life of 0 s (the API never answered).
  RESTART_BUDGET_NOW=1000500 restart_budget_record_end liveness 1000000
  # Before this start (a clock step), in the future, or not a plain number: now (fails open).
  RESTART_BUDGET_NOW=1000500 restart_budget_record_end liveness 999000
  RESTART_BUDGET_NOW=1000500 restart_budget_record_end liveness 1000900
  RESTART_BUDGET_NOW=1000500 restart_budget_record_end liveness 01000100
  run cat "${RECORD}"
  [ "${lines[1]}" = "v1 end 1000100 0123456789abcdef liveness" ]
  [ "${lines[2]}" = "v1 end 1000000 0123456789abcdef liveness" ]
  [ "${lines[3]}" = "v1 end 1000500 0123456789abcdef liveness" ]
  [ "${lines[4]}" = "v1 end 1000500 0123456789abcdef liveness" ]
  [ "${lines[5]}" = "v1 end 1000500 0123456789abcdef liveness" ]
}

@test "an invalid setting means its default and is named for the preflight" {
  starts_every 60 5 1000000
  export RESTART_BUDGET=many RESTART_BUDGET_WINDOW_S=-5 RESTART_BUDGET_MIN_UPTIME_S=0
  export RESTART_BUDGET_NOW=1000300
  run restart_budget_exhausted
  [ "${status}" -eq 0 ]
  run restart_budget_invalid_settings
  [ "${output}" = "RESTART_BUDGET RESTART_BUDGET_WINDOW_S RESTART_BUDGET_MIN_UPTIME_S" ]
  unset RESTART_BUDGET RESTART_BUDGET_WINDOW_S RESTART_BUDGET_MIN_UPTIME_S
  run restart_budget_invalid_settings
  [ "${output}" = "" ]
}

@test "record_start and record_end append one versioned line each" {
  RESTART_BUDGET_NOW=1000000 restart_budget_record_start
  RESTART_BUDGET_NOW=1000042 restart_budget_record_end ibc
  run cat "${RECORD}"
  [ "${lines[0]}" = "v1 start 1000000 0123456789abcdef" ]
  [ "${lines[1]}" = "v1 end 1000042 0123456789abcdef ibc" ]
  [ "${#lines[@]}" -eq 2 ]
}

@test "record_end refuses a kind it does not know and writes nothing" {
  run restart_budget_record_end exploded
  [ "${status}" -eq 1 ]
  [ ! -e "${RECORD}" ]
}

@test "every kind of end is accepted" {
  local kind
  for kind in requested ibc liveness preflight session_expired; do
    RESTART_BUDGET_NOW=1000000 restart_budget_record_end "${kind}"
  done
  run cat "${RECORD}"
  [ "${#lines[@]}" -eq 5 ]
  [ "${lines[3]}" = "v1 end 1000000 0123456789abcdef preflight" ]
  [ "${lines[4]}" = "v1 end 1000000 0123456789abcdef session_expired" ]
}

@test "the record keeps its last 100 lines" {
  starts_every 1 150 1000000
  RESTART_BUDGET_NOW=2000000 restart_budget_record_start
  run cat "${RECORD}"
  [ "${#lines[@]}" -eq 100 ]
  [ "${lines[99]}" = "v1 start 2000000 0123456789abcdef" ]
  [ "${lines[0]}" = "v1 start 1000051 b000000000000052" ]
}

@test "a record that cannot be written fails softly" {
  mkdir "${RECORD}"
  run restart_budget_record_start
  [ "${status}" -eq 1 ]
  run restart_budget_record_end ibc
  [ "${status}" -eq 1 ]
  [ -d "${RECORD}" ]
}

@test "a record whose temporary file cannot be created fails softly and says nothing on stderr" {
  # bash opens a redirect's file before a later 2>/dev/null applies: `{ ...; } >tmp
  # 2>/dev/null` put bash's own "Permission denied" into the container's output (JSON only).
  if [ "$(id -u)" -eq 0 ]; then skip "root ignores directory permissions"; fi
  starts_every 60 2 1000000
  cp "${RECORD}" "${WORK}/before"
  chmod 0500 "${LOG_DIR}/state"
  run --separate-stderr restart_budget_record_start
  local start_status="${status}" start_stderr="${stderr}"
  run --separate-stderr restart_budget_record_end ibc
  chmod 0700 "${LOG_DIR}/state"
  [ "${start_status}" -eq 1 ]
  [ -z "${start_stderr}" ] || {
    echo "stderr of record_start: ${start_stderr}"
    false
  }
  [ "${status}" -eq 1 ]
  [ -z "${stderr}" ] || {
    echo "stderr of record_end: ${stderr}"
    false
  }
  cmp "${WORK}/before" "${RECORD}"
}

@test "without a clock hook the real clock is used" {
  restart_budget_record_start
  read -r _ _ epoch _ <"${RECORD}"
  [ "$((EPOCHSECONDS - epoch))" -le 5 ]
}

# --- H4: re-logins after IBKR expired the session (ADR 0020) -----------------------------------
# A session_expired end is an end like any other for the streak, and a second, separate rule caps
# re-logins that each lived long: RESTART_BUDGET_RELOGINS=N (default 2; 0 = off) allows N
# automatic re-logins after expired sessions recorded after the last requested stop and within
# the last 24 h; the start after the (N+1)-th such end holds.

# relogin_end BOOT START END: one start that the watchdog ended for an expired session.
relogin_end() {
  printf 'v1 start %s %s\nv1 end %s %s session_expired\n' "$2" "$1" "$3" "$1" >>"${RECORD}"
}

@test "an expired session that ends a start quickly is a quick failure like any other unrequested end" {
  # The starts are 700 s apart (within the 1800 s window) and each one's session_expired end
  # comes 1 s after it: only that end makes them quick failures. Without it each start would
  # live until the next one (700 s, above RESTART_BUDGET_MIN_UPTIME_S), and the newest until
  # now (700 s too), so no streak at all.
  local i
  for i in 1 2 3 4 5; do
    relogin_end "b00000000000000${i}" $((1000000 + i * 700)) $((1000001 + i * 700))
  done
  export RESTART_BUDGET_NOW=$((1000000 + 6 * 700)) RESTART_BUDGET_RELOGINS=0
  run restart_budget_quick_failures
  [ "${output}" = "5" ]
}

@test "the default allows two re-logins within 24 h: the start after the second expiry logs in" {
  relogin_end b000000000000001 1000000 1036000
  export RESTART_BUDGET_NOW=1036060
  run restart_budget_relogins_exhausted
  [ "${status}" -eq 1 ]
  relogin_end b000000000000002 1036060 1072000
  export RESTART_BUDGET_NOW=1072060
  run restart_budget_quick_failures
  [ "${output}" = "0" ]
  run restart_budget_relogins
  [ "${output}" = "2" ]
  # restart_budget_relogins_exhausted returns 1 here; `||` keeps bats from failing on it.
  restart_budget_relogins_exhausted || true
  [ "${RESTART_BUDGET_RELOGIN_COUNT}" = "2" ]
  [ "${RESTART_BUDGET_RELOGIN_LIMIT}" = "2" ]
  run restart_budget_relogins_exhausted
  [ "${status}" -eq 1 ]
}

@test "the default holds the start after the third expiry within 24 h, though each lived long" {
  relogin_end b000000000000001 1000000 1036000
  relogin_end b000000000000002 1036060 1072000
  relogin_end b000000000000003 1072060 1108000
  export RESTART_BUDGET_NOW=1108060
  run restart_budget_quick_failures
  [ "${output}" = "0" ]
  restart_budget_relogins_exhausted
  [ "${RESTART_BUDGET_RELOGIN_COUNT}" = "3" ]
  [ "${RESTART_BUDGET_RELOGIN_LIMIT}" = "2" ]
}

@test "RESTART_BUDGET_RELOGINS=1 allows one re-login and holds the start after the second expiry" {
  export RESTART_BUDGET_RELOGINS=1
  relogin_end b000000000000001 1000000 1036000
  export RESTART_BUDGET_NOW=1036060
  run restart_budget_relogins_exhausted
  [ "${status}" -eq 1 ]
  relogin_end b000000000000002 1036060 1072000
  export RESTART_BUDGET_NOW=1072060
  restart_budget_relogins_exhausted
  [ "${RESTART_BUDGET_RELOGIN_COUNT}" = "2" ]
  [ "${RESTART_BUDGET_RELOGIN_LIMIT}" = "1" ]
}

@test "a re-login more than 24 h ago does not count; one exactly 24 h ago does" {
  relogin_end b000000000000001 1000000 1036000
  relogin_end b000000000000002 1036060 1100000
  export RESTART_BUDGET_NOW=$((1036000 + 86401))
  run restart_budget_relogins
  [ "${output}" = "1" ]
  export RESTART_BUDGET_NOW=$((1036000 + 86400))
  run restart_budget_relogins
  [ "${output}" = "2" ]
}

@test "a requested stop resets the re-login count" {
  relogin_end b000000000000001 1000000 1036000
  relogin_end b000000000000002 1036060 1038000
  printf '%s\n' 'v1 start 1038060 b000000000000003' 'v1 end 1040000 b000000000000003 requested' >>"${RECORD}"
  relogin_end b000000000000004 1040060 1072000
  export RESTART_BUDGET_NOW=1072060
  run restart_budget_relogins
  [ "${output}" = "1" ]
  run restart_budget_relogins_exhausted
  [ "${status}" -eq 1 ]
}

@test "only session_expired ends are re-logins" {
  local kind i=1
  for kind in ibc liveness preflight; do
    printf 'v1 start %s b00000000000000%s\nv1 end %s b00000000000000%s %s\n' \
      $((1000000 + i * 40000)) "${i}" $((1030000 + i * 40000)) "${i}" "${kind}" >>"${RECORD}"
    i=$((i + 1))
  done
  export RESTART_BUDGET_NOW=1200000
  run restart_budget_relogins
  [ "${output}" = "0" ]
}

@test "a re-login recorded in the future (the clock was stepped back) does not count" {
  relogin_end b000000000000001 1000000 1036000
  relogin_end b000000000000002 1036060 1072000
  export RESTART_BUDGET_NOW=1050000
  run restart_budget_relogins
  [ "${output}" = "1" ]
}

# revoke_after_read_check: shadow the test builtin `[` in this shell so that the record turns
# unreadable (mode 0000) right after restart-budget.sh checked `[ ! -r <record> ]`: the race
# that check leaves open (the record replaced, or its mode changed, before the loop opens it),
# made deterministic. Every other `[` behaves as the builtin. Remove it with `unset -f '['`.
revoke_after_read_check() {
  [() {
    local rc=0
    builtin [ "$@" || rc=$?
    if builtin [ "$#" -eq 4 ] && builtin [ "$1 $2 $3" = "! -r ${RECORD}" ]; then chmod 0000 "${RECORD}"; fi
    return "${rc}"
  }
}

@test "a record that turns unreadable after its check holds nothing and says nothing on stderr" {
  # Both loops read the record with `done <file 2>/dev/null`: bash opens the file before the
  # later 2>/dev/null applies, so a record that could not be opened put bash's own "Permission
  # denied" into the container's output (JSON only).
  if [ "$(id -u)" -eq 0 ]; then skip "root reads a file of mode 0000"; fi
  local i quick_output quick_stderr
  for i in 1 2 3 4 5; do
    relogin_end "b00000000000000${i}" $((1000000 + i * 700)) $((1000001 + i * 700))
  done
  export RESTART_BUDGET_NOW=$((1000000 + 6 * 700))
  # Readable, the record holds five quick failures and five re-logins.
  run restart_budget_quick_failures
  [ "${output}" = "5" ]
  run restart_budget_relogins
  [ "${output}" = "5" ]
  revoke_after_read_check
  run --separate-stderr restart_budget_quick_failures
  quick_output="${output}" quick_stderr="${stderr}"
  chmod 0600 "${RECORD}"
  run --separate-stderr restart_budget_relogins
  unset -f '['
  chmod 0600 "${RECORD}"
  [ "${quick_output}" = "0" ]
  [ -z "${quick_stderr}" ] || {
    echo "stderr of quick_failures: ${quick_stderr}"
    false
  }
  [ "${output}" = "0" ]
  [ -z "${stderr}" ] || {
    echo "stderr of relogins: ${stderr}"
    false
  }
}

@test "RESTART_BUDGET_RELOGINS=0 never holds, a larger cap holds later, and it is apart from RESTART_BUDGET" {
  relogin_end b000000000000001 1000000 1036000
  relogin_end b000000000000002 1036060 1072000
  relogin_end b000000000000003 1072060 1072100
  export RESTART_BUDGET_NOW=1072160
  RESTART_BUDGET_RELOGINS=0 run restart_budget_relogins_exhausted
  [ "${status}" -eq 1 ]
  RESTART_BUDGET_RELOGINS=3 run restart_budget_relogins_exhausted
  [ "${status}" -eq 1 ]
  relogin_end b000000000000004 1072160 1072200
  export RESTART_BUDGET_NOW=1072260
  RESTART_BUDGET_RELOGINS=3 run restart_budget_relogins_exhausted
  [ "${status}" -eq 0 ]
  # The quick-failure breaker switched off leaves the re-login cap in force.
  RESTART_BUDGET=0 RESTART_BUDGET_RELOGINS=3 run restart_budget_relogins_exhausted
  [ "${status}" -eq 0 ]
}

@test "an invalid RESTART_BUDGET_RELOGINS means the default and is named for the preflight" {
  relogin_end b000000000000001 1000000 1036000
  relogin_end b000000000000002 1036060 1072000
  export RESTART_BUDGET_NOW=1072060
  local value
  for value in many -1 2.5 " 2" 1234567890; do
    RESTART_BUDGET_RELOGINS="${value}" run restart_budget_invalid_settings
    [ "${output}" = "RESTART_BUDGET_RELOGINS" ] || { echo "'${value}': ${output}"; false; }
    # The default allows these two re-logins...
    RESTART_BUDGET_RELOGINS="${value}" run restart_budget_relogins_exhausted
    [ "${status}" -eq 1 ] || { echo "'${value}' held after two"; false; }
  done
  relogin_end b000000000000003 1072060 1108000
  export RESTART_BUDGET_NOW=1108060
  for value in many -1 2.5 " 2" 1234567890; do
    # ...and holds after the third.
    RESTART_BUDGET_RELOGINS="${value}" run restart_budget_relogins_exhausted
    [ "${status}" -eq 0 ] || { echo "'${value}' did not hold after three"; false; }
  done
}

@test "the record keeps the lines of one more re-login than the cap allows" {
  local t=1000000 i
  export RESTART_BUDGET_RELOGINS=80
  for ((i = 0; i < 85; i++)); do
    BOOT_ID="$(printf 'c%015d' "${i}")"
    RESTART_BUDGET_NOW="${t}" restart_budget_record_start
    RESTART_BUDGET_NOW=$((t + 700)) restart_budget_record_end session_expired
    t=$((t + 800))
  done
  export RESTART_BUDGET_NOW="${t}"
  run restart_budget_relogins
  [ "${output}" -ge 81 ]
  run restart_budget_relogins_exhausted
  [ "${status}" -eq 0 ]
}

# --- TWOFA_MAX_PROMPTS, read one way by the classifier, the doctor and the entrypoint ---------

@test "TWOFA_MAX_PROMPTS is read one way: one to nine digits as a decimal number, anything else 0" {
  local value expected pair
  for pair in "3:3" "03:3" "000000003:3" "999999999:999999999" "0:0" ":0" "0000000003:0" \
    "1234567890:0" "99999999999999999999:0" "x:0" "-1:0" " 3:0" "3 :0" "2.5:0" "+3:0"; do
    value="${pair%:*}"
    expected="${pair##*:}"
    TWOFA_MAX_PROMPTS="${value}" run twofa_max_prompts_setting
    [ "${output}" = "${expected}" ] || { echo "'${value}': ${output}"; false; }
  done
  unset TWOFA_MAX_PROMPTS
  run twofa_max_prompts_setting
  [ "${output}" = "0" ]
}

# --- The second-factor prompt cap after an expiry re-login (review Y3) --------------------------
# A re-login after an expired session authenticates in full, so a live account's phone is asked
# for a second factor, and with TWOFA_MAX_PROMPTS unset or 0 IBC asks again about every 190 s
# without end. A start whose record holds a session_expired end within the last 24 h (after the
# last requested stop) therefore begins with a prompt cap of 3 unless TWOFA_MAX_PROMPTS sets one;
# the classifier drops that cap at the start's first completed login (review F1, classify.bats).

@test "a start within 24 h after an expiry begins with a prompt cap of 3 when TWOFA_MAX_PROMPTS sets none" {
  unset TWOFA_MAX_PROMPTS
  relogin_end b000000000000001 1000000 1036000
  export RESTART_BUDGET_NOW=1036060
  run restart_budget_prompt_cap
  [ "${output}" = "3" ]
  TWOFA_MAX_PROMPTS=0 run restart_budget_prompt_cap
  [ "${output}" = "3" ]
  TWOFA_MAX_PROMPTS=many run restart_budget_prompt_cap
  [ "${output}" = "3" ]
  # The re-login cap switched off does not switch the prompt cap off.
  RESTART_BUDGET_RELOGINS=0 run restart_budget_prompt_cap
  [ "${output}" = "3" ]
}

@test "a TWOFA_MAX_PROMPTS that sets a cap is used as set, with or without an expiry" {
  export TWOFA_MAX_PROMPTS=5
  run restart_budget_prompt_cap
  [ "${output}" = "5" ]
  relogin_end b000000000000001 1000000 1036000
  export RESTART_BUDGET_NOW=1036060
  run restart_budget_prompt_cap
  [ "${output}" = "5" ]
  TWOFA_MAX_PROMPTS=1 run restart_budget_prompt_cap
  [ "${output}" = "1" ]
}

@test "without an expiry within 24 h after the last requested stop the prompt cap stays unbounded" {
  unset TWOFA_MAX_PROMPTS
  run restart_budget_prompt_cap
  [ "${output}" = "0" ]
  relogin_end b000000000000001 1000000 1036000
  export RESTART_BUDGET_NOW=$((1036000 + 86401))
  run restart_budget_prompt_cap
  [ "${output}" = "0" ]
  export RESTART_BUDGET_NOW=$((1036000 + 86400))
  run restart_budget_prompt_cap
  [ "${output}" = "3" ]
  printf '%s\n' 'v1 start 1036060 b000000000000002' 'v1 end 1040000 b000000000000002 requested' >>"${RECORD}"
  export RESTART_BUDGET_NOW=1040060
  run restart_budget_prompt_cap
  [ "${output}" = "0" ]
  # Other ends are no expiry.
  printf '%s\n' 'v1 start 1040060 b000000000000003' 'v1 end 1040100 b000000000000003 liveness' >>"${RECORD}"
  export RESTART_BUDGET_NOW=1040160
  run restart_budget_prompt_cap
  [ "${output}" = "0" ]
}
