#!/usr/bin/env bats
# Unit tests for restart-budget.sh, the crash-loop breaker (ADR 0019, H2).
#
# Why it exists: every container restart is a full IBKR login (on a live account a second-factor
# push to a phone), and a restart policy never gives up. The budget counts the quick failures of
# recent starts and, past RESTART_BUDGET of them, makes the next start hold for a person instead
# of logging in again. The rule under test:
#   a quick failure is a start AFTER the last requested stop, begun within
#   RESTART_BUDGET_WINDOW_S, that lived less than RESTART_BUDGET_MIN_UPTIME_S; a start's life
#   ends at its `end` line, else at the next start (a kill writes nothing), else now.
# A record that cannot be read never holds a start. The clock is the RESTART_BUDGET_NOW hook.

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

@test "starts older than the window are not counted" {
  local i
  # Five starts 60 s apart, each ended by IBC 30 s later (so every life is quick, whatever now).
  for i in 0 1 2 3 4; do
    printf 'v1 start %s b00000000000000%s\nv1 end %s b00000000000000%s ibc\n' \
      $((1000000 + i * 60)) "${i}" $((1000030 + i * 60)) "${i}" >>"${RECORD}"
  done
  # 1800 s window: the first three starts (1000000, 1000060, 1000120) are older than now - 1800.
  export RESTART_BUDGET_NOW=$((1000000 + 1800 + 121))
  run restart_budget_quick_failures
  [ "${output}" = "2" ]
}

@test "a start that lived at least the minimum uptime is not a quick failure" {
  starts_every 600 3 1000000
  export RESTART_BUDGET_NOW=$((1000000 + 3 * 600))
  run restart_budget_quick_failures
  [ "${output}" = "0" ]
}

@test "the end line, not the next start, ends a recorded life" {
  printf '%s\n' 'v1 start 1000000 b000000000000001' 'v1 end 1000030 b000000000000001 ibc' \
    'v1 start 1000700 b000000000000002' 'v1 end 1001400 b000000000000002 ibc' >"${RECORD}"
  export RESTART_BUDGET_NOW=1001460
  # The first lived 30 s (quick); the second 700 s (not quick), although the next start came later.
  run restart_budget_quick_failures
  [ "${output}" = "1" ]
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
  for kind in requested ibc liveness preflight; do
    RESTART_BUDGET_NOW=1000000 restart_budget_record_end "${kind}"
  done
  run cat "${RECORD}"
  [ "${#lines[@]}" -eq 4 ]
  [ "${lines[3]}" = "v1 end 1000000 0123456789abcdef preflight" ]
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

@test "without a clock hook the real clock is used" {
  restart_budget_record_start
  read -r _ _ epoch _ <"${RECORD}"
  [ "$((EPOCHSECONDS - epoch))" -le 5 ]
}
