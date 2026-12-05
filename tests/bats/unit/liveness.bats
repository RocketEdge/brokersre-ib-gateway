#!/usr/bin/env bats
# Unit tests for liveness.sh, the watchdog for a hung Gateway (ADR 0019, H3).
#
# What is tested: the watchdog acts only in phase logged-in, only after LIVENESS_GRACE_S in that
# phase, and only after LIVENESS_FAILURES consecutive failed API handshakes; any other phase or
# one success starts it over. When it trips it reports api_unresponsive once, marks the trip for
# the entrypoint, sets phase stopping and ends the Gateway: IBC's STOP first, SIGTERM to the JVM
# after LIVENESS_STOP_GRACE_S, SIGKILL after LIVENESS_KILL_GRACE_S. Every probe, signal and the
# clock are hooks, so nothing here talks to a Gateway or waits for real intervals.

setup() {
  : "${BROKERSRE_LIB:?set BROKERSRE_LIB to rootfs/usr/local/lib/brokersre}"
  WORK="$(mktemp -d)"
  export LOG_DIR="${WORK}/logs" RUN_DIR="${WORK}/run" BOOT_ID="0123456789abcdef"
  export TRADING_MODE="paper" CALLS="${WORK}/calls"
  unset LIVENESS_ACTION LIVENESS_INTERVAL_S LIVENESS_FAILURES LIVENESS_GRACE_S \
    LIVENESS_TIMEOUT_S LIVENESS_STOP_GRACE_S LIVENESS_KILL_GRACE_S LIVENESS_NOW \
    LIVENESS_HANDSHAKE LIVENESS_IBC_CMD LIVENESS_PGREP LIVENESS_PKILL LIVENESS_IBC_PID API_PORT
  IBC_STANDIN=""
  mkdir -p "${LOG_DIR}/state" "${RUN_DIR}" "${WORK}/bin"
  EVENTS="${LOG_DIR}/events/events.jsonl"
  printf 'logged-in\n' >"${LOG_DIR}/state/phase"
  # Stand-ins. The handshake answers with the status in ${WORK}/handshake (0 or 1) and records
  # its arguments. The JVM is alive while ${WORK}/alive says yes; it dies on exactly the action
  # named in ${WORK}/dies_on (STOP, TERM, KILL or never). The command server and the signals
  # are recorded in ${CALLS}, in order.
  printf '%s\n' '#!/usr/bin/env bash' 'printf "handshake %s\n" "$*" >>"${CALLS}"' \
    'exit "$(cat "${WORK}/handshake" 2>/dev/null || echo 1)"' >"${WORK}/bin/handshake"
  # With LIVENESS_IBC_PID set, the command server stand-in first records whether IBC's start
  # script (that process) still runs when STOP is sent (a zombie counts as ended).
  printf '%s\n' '#!/usr/bin/env bash' \
    'if [ -n "${LIVENESS_IBC_PID:-}" ]; then' \
    '  case "$(ps -o stat= -p "${LIVENESS_IBC_PID}" 2>/dev/null)" in' \
    '    "" | Z*) printf "ibc-script ended\n" >>"${CALLS}" ;;' \
    '    *) printf "ibc-script running\n" >>"${CALLS}" ;;' \
    '  esac' \
    'fi' \
    'printf "ibc-cmd %s\n" "$*" >>"${CALLS}"' \
    'if [ -e "${WORK}/stop_fails" ]; then exit 1; fi' \
    'if [ "$(cat "${WORK}/dies_on")" = "$1" ]; then printf "no\n" >"${WORK}/alive"; fi' >"${WORK}/bin/ibc-cmd"
  printf '%s\n' '#!/usr/bin/env bash' '[ "$(cat "${WORK}/alive" 2>/dev/null)" = "yes" ]' >"${WORK}/bin/pgrep"
  printf '%s\n' '#!/usr/bin/env bash' 'printf "pkill %s\n" "$*" >>"${CALLS}"' \
    'if [ "-$(cat "${WORK}/dies_on")" = "$1" ]; then printf "no\n" >"${WORK}/alive"; fi' >"${WORK}/bin/pkill"
  printf 'yes\n' >"${WORK}/alive"
  printf 'STOP\n' >"${WORK}/dies_on"
  chmod +x "${WORK}/bin/"*
  export WORK LIVENESS_HANDSHAKE="${WORK}/bin/handshake" LIVENESS_IBC_CMD="${WORK}/bin/ibc-cmd"
  export LIVENESS_PGREP="${WORK}/bin/pgrep" LIVENESS_PKILL="${WORK}/bin/pkill"
  printf '1\n' >"${WORK}/handshake"
  set -u
  source "${BROKERSRE_LIB}/log.sh"
  source "${BROKERSRE_LIB}/liveness.sh"
  liveness_init_state
}

teardown() {
  if [ -n "${LOOP_PID:-}" ]; then kill -KILL "${LOOP_PID}" 2>/dev/null || true; fi
  if [ -n "${IBC_STANDIN:-}" ]; then kill -KILL "${IBC_STANDIN}" 2>/dev/null || true; fi
  rm -rf "${WORK}"
}

# tick_at EPOCH: one evaluation step of the watchdog at the given time; sets TICK (0 or 10).
tick_at() {
  TICK=0
  LIVENESS_NOW="$1" liveness_tick || TICK=$?
}

# handshakes: print how many handshakes were made (0 when nothing was recorded at all).
handshakes() {
  if [ -f "${CALLS}" ]; then grep -c '^handshake' "${CALLS}" || true; else printf '0'; fi
}

@test "outside logged-in the API is never probed" {
  local phase
  export LIVENESS_GRACE_S=0
  for phase in starting login 2fa-pending restarting existing-session needs-human stopping; do
    printf '%s\n' "${phase}" >"${LOG_DIR}/state/phase"
    tick_at 1000000
    [ "${TICK}" -eq 0 ]
  done
  [ "$(handshakes)" = "0" ]
}

@test "no probe during the grace period after the login" {
  export LIVENESS_GRACE_S=180
  tick_at 1000000
  tick_at 1000179
  [ "$(handshakes)" = "0" ]
  tick_at 1000180
  [ "$(handshakes)" = "1" ]
}

@test "it trips on exactly the LIVENESS_FAILURES-th consecutive failure" {
  local i
  export LIVENESS_GRACE_S=0 LIVENESS_FAILURES=3
  for i in 1 2; do
    tick_at $((1000000 + i))
    [ "${TICK}" -eq 0 ]
  done
  tick_at 1000003
  [ "${TICK}" -eq 10 ]
}

@test "one answered handshake starts the count over" {
  export LIVENESS_GRACE_S=0 LIVENESS_FAILURES=3
  tick_at 1000001
  tick_at 1000002
  printf '0\n' >"${WORK}/handshake"
  tick_at 1000003
  printf '1\n' >"${WORK}/handshake"
  tick_at 1000004
  tick_at 1000005
  [ "${TICK}" -eq 0 ]
  tick_at 1000006
  [ "${TICK}" -eq 10 ]
}

@test "leaving logged-in starts the count and the grace period over" {
  export LIVENESS_GRACE_S=10 LIVENESS_FAILURES=2
  tick_at 1000000
  tick_at 1000010
  [ "${TICK}" -eq 0 ]
  printf 'restarting\n' >"${LOG_DIR}/state/phase"
  tick_at 1000020
  printf 'logged-in\n' >"${LOG_DIR}/state/phase"
  tick_at 1000025
  tick_at 1000034
  [ "$(handshakes)" = "1" ]
  tick_at 1000035
  tick_at 1000036
  [ "${TICK}" -eq 10 ]
}

@test "the probe is the API handshake on the trading mode's port with the timeout" {
  export LIVENESS_GRACE_S=0 LIVENESS_TIMEOUT_S=7
  tick_at 1000000
  grep -qx 'handshake 127.0.0.1 4002 7' "${CALLS}"
  TRADING_MODE=live
  tick_at 1000001
  grep -qx 'handshake 127.0.0.1 4001 7' "${CALLS}"
}

@test "the defaults: exit, 30 s, 6 failures, 180 s grace, 5 s timeout, 60 s and 30 s to stop" {
  liveness_read_settings
  [ "${LIVENESS_ACTION_EFFECTIVE}" = "exit" ]
  [ "${LIVENESS_INTERVAL}" = "30" ]
  [ "${LIVENESS_FAILURES_MAX}" = "6" ]
  [ "${LIVENESS_GRACE}" = "180" ]
  [ "${LIVENESS_TIMEOUT}" = "5" ]
  [ "${LIVENESS_STOP_GRACE}" = "60" ]
  [ "${LIVENESS_KILL_GRACE}" = "30" ]
}

@test "an invalid setting means its default and is named for the preflight" {
  export LIVENESS_ACTION=restart LIVENESS_INTERVAL_S=0 LIVENESS_FAILURES=x LIVENESS_GRACE_S=-1
  export LIVENESS_TIMEOUT_S=0 LIVENESS_STOP_GRACE_S=abc LIVENESS_KILL_GRACE_S=1.5
  liveness_read_settings
  [ "${LIVENESS_ACTION_EFFECTIVE}" = "exit" ]
  [ "${LIVENESS_INTERVAL}" = "30" ]
  [ "${LIVENESS_FAILURES_MAX}" = "6" ]
  run liveness_invalid_settings
  [ "${output}" = "LIVENESS_ACTION LIVENESS_INTERVAL_S LIVENESS_FAILURES LIVENESS_GRACE_S LIVENESS_TIMEOUT_S LIVENESS_STOP_GRACE_S LIVENESS_KILL_GRACE_S" ]
  unset LIVENESS_ACTION LIVENESS_INTERVAL_S LIVENESS_FAILURES LIVENESS_GRACE_S LIVENESS_TIMEOUT_S \
    LIVENESS_STOP_GRACE_S LIVENESS_KILL_GRACE_S
  export LIVENESS_ACTION=none LIVENESS_GRACE_S=0
  run liveness_invalid_settings
  [ "${output}" = "" ]
}

@test "a trip reports once, marks the trip, sets stopping and asks IBC to STOP" {
  export LIVENESS_FAILURES=6 LIVENESS_INTERVAL_S=30 LIVENESS_STOP_GRACE_S=5
  liveness_read_settings
  liveness_trip
  [ "$(grep -c '"event":"api_unresponsive"' "${EVENTS}")" -eq 1 ]
  jq -e 'select(.event == "api_unresponsive") | .src == "healthcheck" and .level == "error"
    and .data.failures == "6" and .data.interval_s == "30" and .data.port == "4002"' "${EVENTS}"
  [ -f "${RUN_DIR}/liveness-tripped" ]
  [ "$(cat "${LOG_DIR}/state/phase")" = "stopping" ]
  grep -qx 'ibc-cmd STOP' "${CALLS}"
  ! grep -q '^pkill' "${CALLS}"
}

@test "the trip writes the last answered handshake into the marker" {
  # The restart budget counts a trip's start as living until then, not until the trip.
  export LIVENESS_GRACE_S=0 LIVENESS_FAILURES=2 LIVENESS_STOP_GRACE_S=1
  printf '0\n' >"${WORK}/handshake"
  tick_at 1000000
  tick_at 1000030
  printf '1\n' >"${WORK}/handshake"
  tick_at 1000060
  tick_at 1000090
  [ "${TICK}" -eq 10 ]
  liveness_trip
  [ "$(cat "${RUN_DIR}/liveness-tripped")" = "1000030" ]
}

@test "a trip of an API that never answered writes never into the marker" {
  export LIVENESS_GRACE_S=0 LIVENESS_FAILURES=2 LIVENESS_STOP_GRACE_S=1
  tick_at 1000000
  tick_at 1000030
  [ "${TICK}" -eq 10 ]
  liveness_trip
  [ "$(cat "${RUN_DIR}/liveness-tripped")" = "never" ]
}

@test "a trip is abandoned when the phase has left logged-in since the last probe" {
  # The phase is read before the probes; IBC may have moved it on meanwhile (a re-login, or
  # needs-human, which must hold and never exit into the restart policy).
  local phase rc
  export LIVENESS_STOP_GRACE_S=1
  liveness_read_settings
  for phase in needs-human login restarting; do
    printf '%s\n' "${phase}" >"${LOG_DIR}/state/phase"
    LIVENESS_STREAK=6
    rc=0
    liveness_trip || rc=$?
    [ "${rc}" -eq 1 ]
    [ "$(cat "${LOG_DIR}/state/phase")" = "${phase}" ]
    [ "${LIVENESS_STREAK}" -eq 0 ]
  done
  [ ! -e "${RUN_DIR}/liveness-tripped" ]
  [ ! -e "${CALLS}" ]
  [ ! -e "${EVENTS}" ] || ! grep -q api_unresponsive "${EVENTS}"
}

@test "a STOP that could not be sent goes straight to SIGTERM, without the STOP grace" {
  export LIVENESS_STOP_GRACE_S=30 LIVENESS_KILL_GRACE_S=5
  printf 'TERM\n' >"${WORK}/dies_on"
  : >"${WORK}/stop_fails"
  liveness_read_settings
  SECONDS=0
  liveness_stop_gateway
  [ "${SECONDS}" -lt 5 ]
  run cat "${CALLS}"
  [ "${lines[0]}" = "ibc-cmd STOP" ]
  [ "${lines[1]}" = 'pkill -TERM -f ibcalpha\.ibc' ]
  [ "${#lines[@]}" -eq 2 ]
}

@test "a pgrep or pkill that hangs cannot hold the stop for ever" {
  # Reading a stuck process's command line can block; each look is bounded.
  export LIVENESS_STOP_GRACE_S=1 LIVENESS_KILL_GRACE_S=1
  printf '%s\n' '#!/usr/bin/env bash' 'exec sleep 120' >"${WORK}/bin/hang"
  chmod +x "${WORK}/bin/hang"
  export LIVENESS_PGREP="${WORK}/bin/hang" LIVENESS_PKILL="${WORK}/bin/hang"
  liveness_read_settings
  SECONDS=0
  liveness_stop_gateway
  [ "${SECONDS}" -lt 40 ]
}

@test "the stop takes its grace periods as arguments (the entrypoint's shutdown uses it)" {
  export LIVENESS_STOP_GRACE_S=60 LIVENESS_KILL_GRACE_S=60
  printf 'never\n' >"${WORK}/dies_on"
  liveness_read_settings
  SECONDS=0
  liveness_stop_gateway 1 1
  [ "${SECONDS}" -lt 10 ]
  run cat "${CALLS}"
  [ "${lines[2]}" = 'pkill -KILL -f ibcalpha\.ibc' ]
}

@test "LIVENESS_ACTION accepts none, off and no, in any case" {
  local value
  for value in none NONE off Off no NO; do
    LIVENESS_ACTION="${value}" liveness_read_settings
    [ "${LIVENESS_ACTION_EFFECTIVE}" = "none" ]
    LIVENESS_ACTION="${value}" run liveness_invalid_settings
    [ "${output}" = "" ]
  done
  LIVENESS_ACTION=EXIT liveness_read_settings
  [ "${LIVENESS_ACTION_EFFECTIVE}" = "exit" ]
}

@test "a Gateway that ignores STOP gets SIGTERM, then SIGKILL" {
  export LIVENESS_STOP_GRACE_S=1 LIVENESS_KILL_GRACE_S=1
  printf 'never\n' >"${WORK}/dies_on"
  liveness_read_settings
  liveness_stop_gateway
  run cat "${CALLS}"
  [ "${#lines[@]}" -eq 3 ]
  [ "${lines[0]}" = "ibc-cmd STOP" ]
  [ "${lines[1]}" = 'pkill -TERM -f ibcalpha\.ibc' ]
  [ "${lines[2]}" = 'pkill -KILL -f ibcalpha\.ibc' ]
}

@test "a Gateway that ends on SIGTERM gets no SIGKILL" {
  export LIVENESS_STOP_GRACE_S=1 LIVENESS_KILL_GRACE_S=5
  printf 'TERM\n' >"${WORK}/dies_on"
  liveness_read_settings
  liveness_stop_gateway
  run cat "${CALLS}"
  [ "${#lines[@]}" -eq 2 ]
  [ "${lines[0]}" = "ibc-cmd STOP" ]
  [ "${lines[1]}" = 'pkill -TERM -f ibcalpha\.ibc' ]
}

@test "a Gateway that ends on STOP gets no signal at all, and the wait ends early" {
  export LIVENESS_STOP_GRACE_S=30
  liveness_read_settings
  SECONDS=0
  liveness_stop_gateway
  [ "${SECONDS}" -lt 5 ]
  run cat "${CALLS}"
  [ "${#lines[@]}" -eq 1 ]
  [ "${lines[0]}" = "ibc-cmd STOP" ]
}

@test "the trip ends IBC's start script before it stops the Gateway, so no new Gateway starts" {
  # IBC's ibcstart.sh starts a new Gateway when the one it waits for ends while an autorestart
  # file exists; the watchdog must take that script away first. A sleeping process stands in.
  local rc=0
  export LIVENESS_STOP_GRACE_S=5
  sleep 300 &
  IBC_STANDIN=$!
  export LIVENESS_IBC_PID="${IBC_STANDIN}"
  liveness_read_settings
  liveness_trip
  run cat "${CALLS}"
  [ "${lines[0]}" = "ibc-script ended" ]
  [ "${lines[1]}" = "ibc-cmd STOP" ]
  wait "${IBC_STANDIN}" || rc=$?
  IBC_STANDIN=""
  [ "${rc}" -eq 137 ]
}

@test "only a process id above 1 is taken from LIVENESS_IBC_PID (never 0 or -1: a process group)" {
  local value
  for value in "" abc 0 1 -1 "1 2" 12a 99999999999; do
    LIVENESS_IBC_PID="${value}" run liveness_ibc_script_pid
    [ "${status}" -eq 1 ]
    [ "${output}" = "" ]
  done
  LIVENESS_IBC_PID=4711 run liveness_ibc_script_pid
  [ "${output}" = "4711" ]
  LIVENESS_IBC_PID=0042 run liveness_ibc_script_pid
  [ "${output}" = "42" ]
}

@test "LIVENESS_ACTION=none: the script ends at once and probes nothing" {
  export LIVENESS_ACTION=none
  run timeout 5 bash "${BROKERSRE_LIB}/liveness.sh"
  [ "${status}" -eq 0 ]
  [ ! -e "${CALLS}" ]
}

@test "the loop trips, stops the Gateway and ends by itself" {
  export LIVENESS_INTERVAL_S=1 LIVENESS_GRACE_S=0 LIVENESS_FAILURES=2 LIVENESS_STOP_GRACE_S=1
  run timeout 20 bash "${BROKERSRE_LIB}/liveness.sh"
  [ "${status}" -eq 0 ]
  [ "$(grep -c '"event":"api_unresponsive"' "${EVENTS}")" -eq 1 ]
  [ "$(handshakes)" = "2" ]
  grep -qx 'ibc-cmd STOP' "${CALLS}"
}

@test "SIGTERM ends the loop at once, without a trip" {
  # Descriptors closed: an orphaned sleep must not keep bats waiting if the trap is missing. The
  # exit status tells a handled TERM (0, the loop ended) from death by the signal (143).
  local rc=0 waited=0
  export LIVENESS_INTERVAL_S=3600 LIVENESS_GRACE_S=3600
  bash "${BROKERSRE_LIB}/liveness.sh" 3>&- >/dev/null 2>&1 &
  LOOP_PID=$!
  sleep 0.5
  kill -TERM "${LOOP_PID}"
  while kill -0 "${LOOP_PID}" 2>/dev/null && [ "${waited}" -lt 30 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  run kill -0 "${LOOP_PID}"
  [ "${status}" -ne 0 ]
  wait "${LOOP_PID}" || rc=$?
  LOOP_PID=""
  [ "${rc}" -eq 0 ]
  [ ! -e "${EVENTS}" ] || ! grep -q api_unresponsive "${EVENTS}"
}
