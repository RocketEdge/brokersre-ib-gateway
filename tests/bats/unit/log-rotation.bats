#!/usr/bin/env bats
# Unit tests for rotating-append.sh (size-capped log writer) and tail-gateway-logs.sh (mirror
# of the Gateway's own logs). A long-running gateway must not fill its log volume, rotation
# must not lose a line, and a container restart must not copy the same lines twice.

bats_require_minimum_version 1.5.0

setup() {
  : "${BROKERSRE_LIB:?set BROKERSRE_LIB to rootfs/usr/local/lib/brokersre}"
  WORK="$(mktemp -d)"
  LOG="${WORK}/out.log"
  unset LOG_MAX_BYTES LOG_KEEP
}

teardown() {
  # Stop any mirror started by a test (and any tail it left behind: every such process has the
  # scratch path in its arguments), then remove the scratch directory.
  if [ -n "${MIRROR_PID:-}" ]; then
    pkill -P "${MIRROR_PID}" 2>/dev/null || true
    kill "${MIRROR_PID}" 2>/dev/null || true
  fi
  pkill -f "${WORK}/settings" 2>/dev/null || true
  rm -rf "${WORK}"
}

# start_mirror [STDERR_FILE]: run tail-gateway-logs.sh in the background against the scratch
# directories. Output is discarded (standard error goes to STDERR_FILE when given) and bats'
# own descriptor 3 is closed, otherwise bats waits for the background process before it
# reports the test.
start_mirror() {
  TWS_SETTINGS_PATH="${WORK}/settings" LOG_DIR="${WORK}/logs" MIRROR_INTERVAL_S=1 \
    "${BROKERSRE_LIB}/tail-gateway-logs.sh" >/dev/null 2>"${1:-/dev/null}" 3>&- &
  MIRROR_PID=$!
}

# wait_until <seconds> <command...>: poll instead of sleeping a fixed time.
wait_until() {
  local deadline=$((SECONDS + $1))
  shift
  until "$@" 2>/dev/null; do
    if ((SECONDS >= deadline)); then return 1; fi
    sleep 0.2
  done
}

lines_in() { wc -l <"$1"; }

@test "lines are appended to the file and passed through when asked" {
  run bash -c "printf 'one\ntwo\n' | '${BROKERSRE_LIB}/rotating-append.sh' '${LOG}' --passthrough"
  [ "$status" -eq 0 ]
  [ "$output" == $'one\ntwo' ]
  [ "$(cat "${LOG}")" == $'one\ntwo' ]
}

@test "without --passthrough nothing is written to stdout" {
  run bash -c "printf 'one\n' | '${BROKERSRE_LIB}/rotating-append.sh' '${LOG}'"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(cat "${LOG}")" == "one" ]
}

@test "an existing file is appended to, never truncated" {
  printf 'old\n' >"${LOG}"
  printf 'new\n' | "${BROKERSRE_LIB}/rotating-append.sh" "${LOG}"
  [ "$(cat "${LOG}")" == $'old\nnew' ]
}

@test "a final line without a newline is kept" {
  printf 'one\ntwo' | "${BROKERSRE_LIB}/rotating-append.sh" "${LOG}"
  [ "$(cat "${LOG}")" == $'one\ntwo' ]
}

@test "the file rotates at LOG_MAX_BYTES and no line is lost or split" {
  # 40 lines of 10 bytes each with a 100-byte cap: generations hold whole lines only.
  for i in $(seq -w 1 40); do printf 'line-%s--\n' "${i}"; done >"${WORK}/in.txt"
  LOG_MAX_BYTES=100 LOG_KEEP=9 "${BROKERSRE_LIB}/rotating-append.sh" "${LOG}" <"${WORK}/in.txt"
  [ -f "${LOG}.1" ]
  for f in "${LOG}" "${LOG}".[0-9]; do
    [ "$(stat -c %s "${f}")" -le 100 ]
  done
  # Oldest generation first: .3 .2 .1 then the live file reproduce the input exactly.
  cat $(ls -r "${LOG}".[0-9]) "${LOG}" >"${WORK}/joined.txt"
  cmp "${WORK}/in.txt" "${WORK}/joined.txt"
}

@test "only LOG_KEEP old generations are kept, so disk use is bounded" {
  for i in $(seq -w 1 200); do printf 'line-%s-\n' "${i}"; done |
    LOG_MAX_BYTES=100 LOG_KEEP=2 "${BROKERSRE_LIB}/rotating-append.sh" "${LOG}"
  [ -f "${LOG}.1" ]
  [ -f "${LOG}.2" ]
  [ ! -e "${LOG}.3" ]
  # The newest lines are the ones that survive.
  tail -1 "${LOG}" | grep -q -x 'line-200-'
}

@test "a single line longer than the cap is written whole, not dropped" {
  long="$(printf 'x%.0s' $(seq 1 300))"
  printf 'a\n%s\nb\n' "${long}" | LOG_MAX_BYTES=100 LOG_KEEP=5 "${BROKERSRE_LIB}/rotating-append.sh" "${LOG}"
  cat "${LOG}".[0-9] "${LOG}" | grep -q -x "${long}"
}

@test "an invalid LOG_MAX_BYTES falls back to the default instead of rotating every line" {
  printf 'one\ntwo\n' | LOG_MAX_BYTES=banana "${BROKERSRE_LIB}/rotating-append.sh" "${LOG}"
  [ "$(cat "${LOG}")" == $'one\ntwo' ]
  [ ! -e "${LOG}.1" ]
}

@test "a state file that cannot be written says nothing on stderr and every line still arrives" {
  # bash opens a redirect's file before a later 2>/dev/null applies: `printf >state.tmp
  # 2>/dev/null` put bash's own "Is a directory" into the container's output (JSON only).
  mkdir "${WORK}/state.tmp"
  run --separate-stderr bash -c "printf 'one\ntwo\n' | '${BROKERSRE_LIB}/rotating-append.sh' '${LOG}' --state '${WORK}/state' id 0"
  [ "$status" -eq 0 ]
  [ -z "$stderr" ] || {
    echo "stderr: ${stderr}"
    false
  }
  [ "$(cat "${LOG}")" == $'one\ntwo' ]
  [ ! -e "${WORK}/state" ]
}

@test "the mirror copies the Gateway launcher log into the log volume" {
  mkdir -p "${WORK}/settings" "${WORK}/logs"
  printf 'l1\nl2\nl3\n' >"${WORK}/settings/launcher.log"
  start_mirror
  wait_until 10 bash -c "[ \"\$(wc -l <'${WORK}/logs/jts/launcher.log')\" = 3 ]"
  printf 'l4\n' >>"${WORK}/settings/launcher.log"
  wait_until 10 bash -c "[ \"\$(wc -l <'${WORK}/logs/jts/launcher.log')\" = 4 ]"
  [ "$(cat "${WORK}/logs/jts/launcher.log")" == $'l1\nl2\nl3\nl4' ]
}

@test "a restart of the mirror continues where it stopped instead of copying everything again" {
  mkdir -p "${WORK}/settings" "${WORK}/logs"
  printf 'l1\nl2\nl3\n' >"${WORK}/settings/launcher.log"
  start_mirror
  wait_until 10 bash -c "[ \"\$(wc -l <'${WORK}/logs/jts/launcher.log')\" = 3 ]"
  # Stop it the way the entrypoint does (SIGTERM), as on a container stop.
  kill "${MIRROR_PID}"
  wait "${MIRROR_PID}" 2>/dev/null || true
  MIRROR_PID=""
  printf 'l4\nl5\n' >>"${WORK}/settings/launcher.log"
  start_mirror
  wait_until 10 bash -c "[ \"\$(wc -l <'${WORK}/logs/jts/launcher.log')\" -ge 5 ]"
  sleep 1
  [ "$(cat "${WORK}/logs/jts/launcher.log")" == $'l1\nl2\nl3\nl4\nl5' ]
}

@test "a launcher log replaced by a new file (Gateway restart) is mirrored from its start" {
  mkdir -p "${WORK}/settings" "${WORK}/logs"
  printf 'old1\nold2\n' >"${WORK}/settings/launcher.log"
  start_mirror
  wait_until 10 bash -c "[ \"\$(wc -l <'${WORK}/logs/jts/launcher.log')\" = 2 ]"
  printf 'new1\n' >"${WORK}/settings/launcher.log.next"
  mv -f "${WORK}/settings/launcher.log.next" "${WORK}/settings/launcher.log"
  wait_until 10 bash -c "[ \"\$(wc -l <'${WORK}/logs/jts/launcher.log')\" = 3 ]"
  [ "$(cat "${WORK}/logs/jts/launcher.log")" == $'old1\nold2\nnew1' ]
}

@test "a tail that dies is replaced, so the mirror does not stop silently" {
  mkdir -p "${WORK}/settings" "${WORK}/logs"
  printf 'l1\n' >"${WORK}/settings/launcher.log"
  start_mirror
  wait_until 10 bash -c "[ \"\$(wc -l <'${WORK}/logs/jts/launcher.log')\" = 1 ]"
  pkill -f "follow=descriptor ${WORK}/settings/launcher.log"
  sleep 0.5
  printf 'l2\n' >>"${WORK}/settings/launcher.log"
  wait_until 10 bash -c "[ \"\$(wc -l <'${WORK}/logs/jts/launcher.log')\" = 2 ]"
  [ "$(cat "${WORK}/logs/jts/launcher.log")" == $'l1\nl2' ]
}

# Called directly (not through bash -c), so pgrep -f cannot match a shell whose own command
# line holds the pattern.
launcher_tail_running() { pgrep -f "follow=descriptor ${WORK}/settings/launcher.log" >/dev/null; }
launcher_tail_gone() { ! launcher_tail_running; }
# process_gone PID: true once PID has ended (bash reaps its background children itself).
process_gone() { ! kill -0 "$1" 2>/dev/null; }
# mkfifo_calls_at_least N: true once the stand-in mkfifo below ran N times.
mkfifo_calls_at_least() { [ -s "${MKFIFO_CALLS}" ] && [ "$(wc -l <"${MKFIFO_CALLS}")" -ge "$1" ]; }

@test "stopping the mirror ends its tail, so the writer drains and the mirror exits" {
  # The mirror kills the pid it kept from `tail ... &` ($!). Were that a subshell with the
  # tail as its child (what `{ tail ...; } 2>/dev/null &` gives), the kill would leave the tail
  # holding the pipe open, the writer would never see its end, and the stop would hang.
  mkdir -p "${WORK}/settings" "${WORK}/logs"
  printf 'l1\n' >"${WORK}/settings/launcher.log"
  start_mirror
  wait_until 10 bash -c "[ \"\$(wc -l <'${WORK}/logs/jts/launcher.log')\" = 1 ]"
  launcher_tail_running
  kill "${MIRROR_PID}"
  wait_until 10 launcher_tail_gone
  wait_until 10 process_gone "${MIRROR_PID}"
  MIRROR_PID=""
  # The writer recorded the position it reached when the tail ended.
  [ "$(cut -d' ' -f2 "${WORK}/logs/jts/.mirror/launcher.state")" == "3" ]
}

@test "a pipe the tail cannot open says nothing on stderr and the mirror goes on" {
  # bash opens a redirect's file before a later 2>/dev/null applies: `tail ... >fifo
  # 2>/dev/null &` put bash's own "Permission denied" into the container's output (JSON only).
  if [ "$(id -u)" -eq 0 ]; then skip "root opens a file of mode 0444 for writing"; fi
  mkdir -p "${WORK}/settings" "${WORK}/logs" "${WORK}/run" "${WORK}/bin"
  printf 'l1\n' >"${WORK}/settings/launcher.log"
  # A stand-in mkfifo that leaves an empty read-only FILE where the pipe should be: the reading
  # end (rotating-append.sh) opens it and finds it empty, the tail's `>` cannot open it.
  printf '%s\n' '#!/usr/bin/env bash' 'printf "%s\n" "$1" >>"${MKFIFO_CALLS}"' ': >"$1"' 'chmod 0444 "$1"' >"${WORK}/bin/mkfifo"
  chmod +x "${WORK}/bin/mkfifo"
  export MKFIFO_CALLS="${WORK}/mkfifo-calls" PATH="${WORK}/bin:${PATH}" RUN_DIR="${WORK}/run"
  start_mirror "${WORK}/stderr"
  # The mirror makes a new pipe only after it found the previous tail dead (kill -0), so by
  # the third call two tails have failed to open theirs.
  wait_until 15 mkfifo_calls_at_least 3
  [ ! -s "${WORK}/stderr" ] || {
    echo "stderr: $(cat "${WORK}/stderr")"
    false
  }
  kill -0 "${MIRROR_PID}"
}
