#!/usr/bin/env bats
# Unit tests for liveness.sh, the watchdog for a hung Gateway (ADR 0019, H3).
#
# What is tested: the watchdog acts only in phase logged-in, only after LIVENESS_GRACE_S in that
# phase, and only after LIVENESS_FAILURES consecutive failed API handshakes; any other phase or
# one success starts it over. When it trips it reports api_unresponsive once, marks the trip for
# the entrypoint, sets phase stopping and ends the Gateway: IBC's STOP first, SIGTERM to the JVM
# after LIVENESS_STOP_GRACE_S, SIGKILL after LIVENESS_KILL_GRACE_S. Every probe, signal and the
# clock are hooks, so nothing here talks to a Gateway or waits for real intervals.
#
# H4 (ADR 0020): a marker the classifier leaves for a session IBKR expired makes the next tick
# ask for the relogin trip, with no grace period and no probe; the trip runs only from
# logged-in, login or restarting, reports session_expired_relogin, marks the trip for the
# entrypoint, removes the autorestart files that hold the expired tokens and ends the Gateway
# as H3 does.

bats_require_minimum_version 1.5.0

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
  # The image sets TWS_SETTINGS_PATH; the H4 trip removes autorestart files below it, so the
  # tests point it at a scratch directory of their own.
  export TWS_SETTINGS_PATH="${WORK}/settings"
  mkdir -p "${TWS_SETTINGS_PATH}"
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
  # Stand-in JVMs a stand-in script started (they outlive a script that was killed).
  if [ -f "${WORK}/jvm.pids" ]; then xargs -r kill -KILL <"${WORK}/jvm.pids" 2>/dev/null || true; fi
  # A test that failed while a directory was read-only must not leave it undeletable.
  chmod -R u+rwx "${WORK}" 2>/dev/null || true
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

# --- H4: a session IBKR expired is ended for a fresh login (ADR 0020) -------------------------
# The classifier writes ${RUN_DIR}/session-expired when IBC logged IBKR's expiry text while the
# Gateway was logged in, logging in or restarting; the watchdog consumes it.

# expire_session: the classifier's marker, as it writes it.
expire_session() {
  printf '%s\n' 999990 >"${RUN_DIR}/session-expired"
}

# relogin_events: how many session_expired_relogin events were emitted.
relogin_events() {
  if [ -f "${EVENTS}" ]; then grep -c '"event":"session_expired_relogin"' "${EVENTS}" || true; else printf '0'; fi
}

@test "a marker makes the next tick ask for the relogin trip, without a grace period or a probe" {
  # The default grace period (180 s) has not begun: H4 does not wait for it.
  expire_session
  tick_at 1000000
  [ "${TICK}" -eq 20 ]
  [ ! -e "${RUN_DIR}/session-expired" ]
  [ "$(handshakes)" = "0" ]
}

@test "without a marker the tick is H3's alone" {
  tick_at 1000000
  [ "${TICK}" -eq 0 ]
  [ "$(handshakes)" = "0" ]
}

@test "the relogin trip from logged-in, login or restarting: stopping, one event, its marker, STOP" {
  local phase
  export LIVENESS_STOP_GRACE_S=1
  liveness_read_settings
  for phase in logged-in login restarting; do
    printf '%s\n' "${phase}" >"${LOG_DIR}/state/phase"
    rm -f "${EVENTS}" "${CALLS}" "${RUN_DIR}/relogin-tripped"
    printf 'yes\n' >"${WORK}/alive"
    LIVENESS_NOW=1000000 liveness_relogin_trip
    [ "$(cat "${LOG_DIR}/state/phase")" = "stopping" ] || { echo "from ${phase}: $(cat "${LOG_DIR}/state/phase")"; false; }
    [ "$(relogin_events)" = "1" ]
    jq -e 'select(.event == "session_expired_relogin") | .src == "healthcheck" and .level == "warn"' "${EVENTS}"
    # The session was useful until the trip: the budget counts the start as living until now.
    [ "$(cat "${RUN_DIR}/relogin-tripped")" = "1000000" ]
    grep -qx 'ibc-cmd STOP' "${CALLS}"
  done
  # H3's marker and event are not used: the entrypoint and the sidecar tell the two apart.
  [ ! -e "${RUN_DIR}/liveness-tripped" ]
  ! grep -q api_unresponsive "${EVENTS}"
}

@test "in any other phase the relogin trip is abandoned: no event, no marker, nothing stopped" {
  local phase rc
  liveness_read_settings
  for phase in needs-human existing-session 2fa-pending stopping stopped exited test-mode starting; do
    printf '%s\n' "${phase}" >"${LOG_DIR}/state/phase"
    expire_session
    tick_at 1000000
    [ "${TICK}" -eq 20 ]
    LIVENESS_STREAK=3
    rc=0
    LIVENESS_NOW=1000000 liveness_relogin_trip || rc=$?
    [ "${rc}" -eq 1 ] || { echo "from ${phase}: ${rc}"; false; }
    [ "$(cat "${LOG_DIR}/state/phase")" = "${phase}" ]
    # The marker is gone, so a later phase never trips on an old expiry.
    [ ! -e "${RUN_DIR}/session-expired" ]
    [ "${LIVENESS_STREAK}" -eq 0 ]
  done
  [ ! -e "${RUN_DIR}/relogin-tripped" ]
  [ ! -e "${CALLS}" ]
  [ "$(relogin_events)" = "0" ]
}

@test "after an abandoned relogin trip H3 still watches" {
  export LIVENESS_GRACE_S=0 LIVENESS_FAILURES=1
  printf 'needs-human\n' >"${LOG_DIR}/state/phase"
  expire_session
  tick_at 1000000
  [ "${TICK}" -eq 20 ]
  ! LIVENESS_NOW=1000000 liveness_relogin_trip
  printf 'logged-in\n' >"${LOG_DIR}/state/phase"
  tick_at 1000030
  [ "${TICK}" -eq 10 ]
}

@test "the relogin trip ends IBC's start script first, so no new Gateway starts from the old tokens" {
  local rc=0
  export LIVENESS_STOP_GRACE_S=5
  sleep 300 &
  IBC_STANDIN=$!
  export LIVENESS_IBC_PID="${IBC_STANDIN}"
  liveness_read_settings
  LIVENESS_NOW=1000000 liveness_relogin_trip
  run cat "${CALLS}"
  [ "${lines[0]}" = "ibc-script ended" ]
  [ "${lines[1]}" = "ibc-cmd STOP" ]
  wait "${IBC_STANDIN}" || rc=$?
  IBC_STANDIN=""
  [ "${rc}" -eq 137 ]
}

@test "a Gateway that ends on its own during the relogin trip is not started again by IBC's script" {
  # IBC's ibcstart.sh decides on a new start whenever its JVM ends: from an autorestart file (the
  # expired tokens, before the trip removed them) or cold (a COLDRESTART file, a login-dialog or
  # second-factor timeout), which pushes a second factor. The stand-in script below starts a new
  # stand-in JVM (`sleep`) whenever the last one ends and records it. The find stand-in ends the
  # JVM at the trip's first removal, as a Gateway closing by itself would, and waits until the
  # script has either relaunched or is gone: only a script ended before the removal starts none.
  export LIVENESS_STOP_GRACE_S=1
  bash -c 'while :; do sleep 300 & jvm=$!; printf "%s\n" "${jvm}" >>"${WORK}/jvm.pids"; printf "%s\n" "${jvm}" >"${WORK}/jvm.pid"; wait "${jvm}"; printf "ibc-script relaunched the Gateway\n" >>"${CALLS}"; done' \
    >/dev/null 2>&1 3>&- &
  IBC_STANDIN=$!
  export LIVENESS_IBC_PID="${IBC_STANDIN}"
  local waited=0
  while [ ! -s "${WORK}/jvm.pid" ] && [ "${waited}" -lt 50 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  mkdir -p "${WORK}/fakebin"
  printf '%s\n' '#!/usr/bin/env bash' \
    'if [ ! -e "${WORK}/find-called" ]; then' \
    '  : >"${WORK}/find-called"' \
    '  kill "$(cat "${WORK}/jvm.pid")" 2>/dev/null' \
    '  for _ in $(seq 1 30); do' \
    '    if grep -q relaunched "${CALLS}" 2>/dev/null; then break; fi' \
    '    case "$(ps -o stat= -p "${LIVENESS_IBC_PID}" 2>/dev/null)" in "" | Z*) break ;; esac' \
    '    sleep 0.1' \
    '  done' \
    'fi' \
    'exec /usr/bin/find "$@"' >"${WORK}/fakebin/find"
  chmod +x "${WORK}/fakebin/find"
  liveness_read_settings
  PATH="${WORK}/fakebin:${PATH}" LIVENESS_NOW=1000000 liveness_relogin_trip
  [ -e "${WORK}/find-called" ]
  run cat "${CALLS}"
  [ "${output}" = $'ibc-script ended\nibc-cmd STOP' ] || { echo "calls: ${output}"; false; }
}

@test "the relogin trip removes the autorestart files ibcstart.sh would use, before and after the stop" {
  # ibcstart.sh (find_auto_restart) starts the Gateway without a login from a regular file named
  # autorestart exactly one directory below TWS_SETTINGS_PATH; such a file holds the expired
  # tokens. The command server stand-in says whether one is still there at STOP, and leaves a
  # new one behind (as a Gateway could while it stops).
  local s="${TWS_SETTINGS_PATH}"
  export LIVENESS_STOP_GRACE_S=1
  mkdir -p "${s}/abcdefgh" "${s}/ijklmnop/deeper" "${s}/qrstuvwx" "${WORK}/elsewhere"
  : >"${s}/abcdefgh/autorestart"
  # Kept: a file of another name, one deeper, one at the top (none starts a Gateway without a
  # login), and a symbolic link (find -type f, as IBC's, does not follow it).
  : >"${s}/abcdefgh/autorestart.bak"
  : >"${s}/ijklmnop/deeper/autorestart"
  : >"${s}/autorestart"
  : >"${WORK}/elsewhere/target"
  ln -s "${WORK}/elsewhere/target" "${s}/qrstuvwx/autorestart"
  printf '%s\n' '#!/usr/bin/env bash' \
    'if [ -e "${TWS_SETTINGS_PATH}/abcdefgh/autorestart" ]; then printf "autorestart present\n" >>"${CALLS}"; fi' \
    'printf "ibc-cmd %s\n" "$*" >>"${CALLS}"' \
    'mkdir -p "${TWS_SETTINGS_PATH}/yzabcdef" && : >"${TWS_SETTINGS_PATH}/yzabcdef/autorestart"' \
    'printf "no\n" >"${WORK}/alive"' >"${WORK}/bin/ibc-cmd-autorestart"
  chmod +x "${WORK}/bin/ibc-cmd-autorestart"
  LIVENESS_IBC_CMD="${WORK}/bin/ibc-cmd-autorestart"
  liveness_read_settings
  LIVENESS_NOW=1000000 liveness_relogin_trip
  run cat "${CALLS}"
  [ "${output}" = "ibc-cmd STOP" ]
  [ ! -e "${s}/abcdefgh/autorestart" ]
  [ ! -e "${s}/yzabcdef/autorestart" ]
  [ -e "${s}/abcdefgh/autorestart.bak" ]
  [ -e "${s}/ijklmnop/deeper/autorestart" ]
  [ -e "${s}/autorestart" ]
  [ -L "${s}/qrstuvwx/autorestart" ]
  [ -e "${WORK}/elsewhere/target" ]
}

@test "a settings path that is unset, relative, / or not a directory removes nothing and says so" {
  local value
  : >"${WORK}/a-file"
  # /. /./ and /../ are / too (review probe E): find /. -mindepth 2 -maxdepth 2 would sweep
  # /*/autorestart. So is a path that climbs out of a directory to the root.
  for value in "" "relative/settings" "/" "//" "/." "/./" "/../" "${WORK}/../../../../../../.." \
    "${WORK}/missing" "${WORK}/a-file"; do
    TWS_SETTINGS_PATH="${value}" run --separate-stderr liveness_remove_autorestart
    [ "${status}" -eq 0 ]
    [[ "${stderr}" == "liveness: TWS_SETTINGS_PATH is not an absolute directory other than /"* ]] || { echo "${value}: ${stderr}"; false; }
  done
}

@test "a settings path given with . and .. is removed below its canonical directory only" {
  local s="${TWS_SETTINGS_PATH}"
  mkdir -p "${s}/abcdefgh" "${WORK}/other/abcdefgh"
  : >"${s}/abcdefgh/autorestart"
  : >"${WORK}/other/abcdefgh/autorestart"
  TWS_SETTINGS_PATH="${WORK}/other/../settings/." run --separate-stderr liveness_remove_autorestart
  [ "${status}" -eq 0 ]
  [ -z "${stderr}" ]
  [ ! -e "${s}/abcdefgh/autorestart" ]
  [ -e "${WORK}/other/abcdefgh/autorestart" ]
}

@test "a removal that does not finish is ended within its bound and said on stderr" {
  # A find that never returns (a settings path on a volume that hangs): the removal is bounded
  # like the watchdog's other looks, so the trip goes on to stop the Gateway.
  printf '%s\n' '#!/usr/bin/env bash' 'exec sleep 120' >"${WORK}/bin/find"
  chmod +x "${WORK}/bin/find"
  SECONDS=0
  PATH="${WORK}/bin:${PATH}" run --separate-stderr timeout 30 bash -c \
    "source '${BROKERSRE_LIB}/log.sh'; source '${BROKERSRE_LIB}/liveness.sh'; liveness_remove_autorestart"
  [ "${status}" -eq 0 ]
  [ "${SECONDS}" -lt 15 ]
  [[ "${stderr}" == *"liveness: removing the autorestart files below ${TWS_SETTINGS_PATH} did not finish within 5 s"* ]]
}

@test "a relative settings path is refused even where it names a directory with an autorestart file" {
  # Only the absolute-path check can refuse this one: the directory exists (relative to the
  # working directory), is not /, and holds a file the removal would take.
  cd "${WORK}"
  mkdir -p relative/settings/abcdefgh
  : >relative/settings/abcdefgh/autorestart
  TWS_SETTINGS_PATH="relative/settings" run --separate-stderr liveness_remove_autorestart
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == "liveness: TWS_SETTINGS_PATH is not an absolute directory other than /"* ]]
  [ -e relative/settings/abcdefgh/autorestart ]
}

@test "a removal that fails is said on stderr and the relogin trip still stops the Gateway" {
  if [ "$(id -u)" -eq 0 ]; then skip "root ignores directory permissions"; fi
  export LIVENESS_STOP_GRACE_S=1
  mkdir -p "${TWS_SETTINGS_PATH}/abcdefgh"
  : >"${TWS_SETTINGS_PATH}/abcdefgh/autorestart"
  chmod 0500 "${TWS_SETTINGS_PATH}/abcdefgh"
  liveness_read_settings
  run --separate-stderr bash -c "source '${BROKERSRE_LIB}/log.sh'; source '${BROKERSRE_LIB}/liveness.sh'; liveness_init_state; LIVENESS_NOW=1000000 liveness_relogin_trip"
  chmod 0700 "${TWS_SETTINGS_PATH}/abcdefgh"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"liveness: removing the autorestart files below ${TWS_SETTINGS_PATH} failed"* ]]
  grep -qx 'ibc-cmd STOP' "${CALLS}"
}

@test "a marker that cannot be removed is acted on once and said once; H3 goes on watching" {
  # Review probe G: with RUN_DIR read-only every tick answered 20, so H3 never ran again, and a
  # later fresh login (phase logged-in) would have been ended by the stale marker.
  if [ "$(id -u)" -eq 0 ]; then skip "root ignores directory permissions"; fi
  export LIVENESS_GRACE_S=0 LIVENESS_FAILURES=1
  liveness_read_settings
  expire_session
  chmod 0500 "${RUN_DIR}"
  tick_at 1000000 2>"${WORK}/stderr1"
  [ "${TICK}" -eq 20 ]
  [ "$(cat "${WORK}/stderr1")" = "liveness: cannot remove ${RUN_DIR}/session-expired: acting on it once; a new expiry is acted on when the classifier writes another epoch" ]
  # The trip was abandoned (a person's phase), then a fresh login: the same marker is not
  # acted on again, the tick is H3's (no answer: it trips), and nothing more is said.
  tick_at 1000030 2>"${WORK}/stderr2"
  [ "${TICK}" -eq 10 ]
  [ "$(handshakes)" = "1" ]
  tick_at 1000060 2>"${WORK}/stderr3"
  [ "${TICK}" -eq 10 ]
  [ ! -s "${WORK}/stderr2" ]
  [ ! -s "${WORK}/stderr3" ]
  # A new expiry (another epoch in the same file) is acted on.
  chmod 0700 "${RUN_DIR}"
  printf '%s\n' 999999 >"${RUN_DIR}/session-expired"
  chmod 0500 "${RUN_DIR}"
  tick_at 1000090 2>/dev/null
  chmod 0700 "${RUN_DIR}"
  [ "${TICK}" -eq 20 ]
}

@test "a trip marker's line is read quietly: nothing, and no error, when it is gone or unreadable" {
  # Review nit: the entrypoint read the markers with `read <file 2>/dev/null`; bash opens the
  # file before it applies the later 2>/dev/null, so a marker that had gone or could not be read
  # put bash's own error into the container's output.
  printf '%s\n' 1000000 >"${RUN_DIR}/relogin-tripped"
  run --separate-stderr liveness_marker_value "${RUN_DIR}/relogin-tripped"
  [ "$status" -eq 0 ]
  [ "$output" = "1000000" ]
  [ -z "$stderr" ]
  run --separate-stderr liveness_marker_value "${RUN_DIR}/liveness-tripped"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ -z "$stderr" ] || { echo "stderr: ${stderr}"; false; }
  if [ "$(id -u)" -eq 0 ]; then skip "root reads a file of mode 0000"; fi
  chmod 0000 "${RUN_DIR}/relogin-tripped"
  run --separate-stderr liveness_marker_value "${RUN_DIR}/relogin-tripped"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ -z "$stderr" ] || { echo "stderr: ${stderr}"; false; }
}

@test "a marker removed and written again with the same epoch is a new request" {
  expire_session
  tick_at 1000000
  [ "${TICK}" -eq 20 ]
  # Written again before any tick saw the path empty: the removal succeeded, so it is new.
  expire_session
  tick_at 1000030
  [ "${TICK}" -eq 20 ]
  tick_at 1000060
  [ "${TICK}" -eq 0 ]
  expire_session
  tick_at 1000090
  [ "${TICK}" -eq 20 ]
}

@test "the loop consumes a marker, trips without a failed probe and ends by itself" {
  export LIVENESS_INTERVAL_S=1 LIVENESS_STOP_GRACE_S=1
  expire_session
  run timeout 20 bash "${BROKERSRE_LIB}/liveness.sh"
  [ "${status}" -eq 0 ]
  [ "$(relogin_events)" = "1" ]
  [ "$(handshakes)" = "0" ]
  grep -qx 'ibc-cmd STOP' "${CALLS}"
  [ "$(cat "${LOG_DIR}/state/phase")" = "stopping" ]
}

@test "the loop goes on watching after an abandoned relogin trip" {
  # The phase stays needs-human throughout, so nothing races the abandon; that H3 still trips
  # afterwards is the tick test above.
  local rc=0 waited=0
  export LIVENESS_INTERVAL_S=1
  printf 'needs-human\n' >"${LOG_DIR}/state/phase"
  expire_session
  bash "${BROKERSRE_LIB}/liveness.sh" 3>&- >/dev/null 2>&1 &
  LOOP_PID=$!
  while [ -e "${RUN_DIR}/session-expired" ] && [ "${waited}" -lt 100 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  [ ! -e "${RUN_DIR}/session-expired" ]
  # Two more intervals: a loop that ended on the abandoned trip would be gone by now.
  sleep 2.5
  kill -0 "${LOOP_PID}"
  kill -TERM "${LOOP_PID}"
  wait "${LOOP_PID}" || rc=$?
  LOOP_PID=""
  [ "${rc}" -eq 0 ]
  [ "$(relogin_events)" = "0" ]
  [ "$(cat "${LOG_DIR}/state/phase")" = "needs-human" ]
  [ ! -e "${CALLS}" ]
}

@test "LIVENESS_ACTION=none switches H4 off with H3: a marker stays and nothing is stopped" {
  export LIVENESS_ACTION=none
  expire_session
  run timeout 5 bash "${BROKERSRE_LIB}/liveness.sh"
  [ "${status}" -eq 0 ]
  [ -e "${RUN_DIR}/session-expired" ]
  [ ! -e "${CALLS}" ]
}
