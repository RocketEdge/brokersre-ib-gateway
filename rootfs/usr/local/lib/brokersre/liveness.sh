#!/usr/bin/env bash
# Liveness watchdog: end a logged-in Gateway whose API has stopped answering (ADR 0019, H3), and
# a Gateway whose session IBKR has expired (ADR 0020, H4).
#
# Why: a Gateway JVM can stay alive with its API port open and yet never answer again (a dead
# API thread, a deadlock, a garbage-collection spiral). The health check reports that, but
# nothing acts on `unhealthy`, so such a Gateway stays dead until a person notices. The only cure
# is a new Gateway: this watchdog ends the hung one, the entrypoint then exits 75 and the
# container's restart policy starts a new login. The restart budget (restart-budget.sh) counts
# that end, so a Gateway that hangs at every start ends in a hold for a person, not in a loop.
#
# This is the one place where the image ends a Gateway on its own (invariant 6 as amended by
# ADR 0019 and ADR 0020). It never answers, types or bypasses anything, and makes no API
# request: the probe is the TWS API handshake only (api-handshake.sh: no client id, no request).
# H3 acts only in phase logged-in, so a login, a second factor, a daily restart or a stop is never
# disturbed. H4 acts in logged-in, login or restarting, and only on the classifier's word that
# IBC logged IBKR's expiry text and no login completed since; a state that waits for a person
# (needs-human, existing-session, 2fa-pending) or a stop is never disturbed.
#
# H4 (ADR 0020): IBKR invalidates a Gateway's restart tokens every Sunday at 01:00 US/Eastern;
# the next authentication fails into a modal dialog that waits for a manual login, while the
# phase still says logged-in and the handshake still answers. The IBC fork logs the dialog's
# text, the classifier turns IBKR's words into session_expired and leaves
# ${RUN_DIR}/session-expired (its content is the epoch of the event). At the next tick, before H3
# and without its grace period, the watchdog removes that marker and runs the relogin trip
# (liveness_relogin_trip); a marker it cannot remove is acted on once (the watchdog remembers its
# content) and said once on stderr, and H3 goes on from the next tick. The trip: phase
# stopping only from logged-in, login or restarting (else nothing more), session_expired_relogin
# (warn), ${RUN_DIR}/relogin-tripped (the epoch of the trip, for the entrypoint and the budget),
# IBC's start script ended, the autorestart files that hold the expired tokens removed before
# and after the stop, the Gateway stopped as in step 5 below. The entrypoint exits 75 with the
# end cause session_expired; the restart budget caps such ends per day (RESTART_BUDGET_RELOGINS).
#
# Usage:
#   liveness.sh          run until SIGTERM/SIGINT (exit 0), or until it has ended a hung Gateway
#                        or one whose session expired (exit 0); with LIVENESS_ACTION=none it
#                        exits 0 at once (H3 and H4 off)
#   source liveness.sh   define the functions only (the unit tests do this)
#
# Rule: every LIVENESS_INTERVAL_S, while the phase is logged-in and has been for at least
# LIVENESS_GRACE_S, run the handshake against 127.0.0.1 on the trading mode's API port with a
# LIVENESS_TIMEOUT_S timeout. Any other phase starts the count and the grace period over; one
# answer starts the count over (and is remembered as the last answer). After LIVENESS_FAILURES
# failures in a row:
#   1. move the phase from logged-in to stopping in one step under the phase lock
#      (phase_write --only-from=logged-in): when IBC has meanwhile written another phase
#      (needs-human, a re-login), the trip is abandoned and the count starts over, so a state
#      that waits for a person is never turned into an exit. stopping closes the relay, and
#      IBC's late lines cannot move it back;
#   2. emit api_unresponsive (error, src healthcheck, data: failures, interval_s, port);
#   3. write ${RUN_DIR}/liveness-tripped, which tells the entrypoint why IBC ended; it holds the
#      epoch of the last answered handshake, or `never`, for the restart budget (a start that
#      the watchdog ended was useful only until then);
#   4. end IBC's start script (LIVENESS_IBC_PID) with SIGKILL, so that it cannot start a new
#      Gateway when this one ends (see liveness_end_ibc_script); the entrypoint, whose wait for
#      that script now returns, waits for this watchdog to finish step 5;
#   5. ask IBC to STOP through its command server; when STOP was delivered, wait up to
#      LIVENESS_STOP_GRACE_S for the JVM to end; then SIGTERM it, wait up to
#      LIVENESS_KILL_GRACE_S, then SIGKILL it (liveness_stop_gateway, which the entrypoint's
#      own shutdown also uses).
#
# Settings (an invalid value means the default; liveness_invalid_settings names them):
#   LIVENESS_ACTION        exit (default) | none, off or no, in any case (no watchdog: the
#                          behaviour before ADR 0019)
#   LIVENESS_INTERVAL_S    seconds between probes (default 30, at least 1)
#   LIVENESS_FAILURES      failures in a row that end the Gateway (default 6, at least 1)
#   LIVENESS_GRACE_S       seconds in logged-in before the first probe (default 180)
#   LIVENESS_TIMEOUT_S     timeout of one handshake, seconds (default 5, at least 1)
#   LIVENESS_STOP_GRACE_S  seconds the JVM has to end after STOP (default 60)
#   LIVENESS_KILL_GRACE_S  seconds it has to end after SIGTERM (default 30)
# Reads: LOG_DIR, RUN_DIR, BOOT_ID, TRADING_MODE, API_PORT (optional), IBC_COMMAND_SERVER_PORT,
# TWS_SETTINGS_PATH (H4: where the autorestart files are), LIVENESS_IBC_PID (the process id of
# IBC's start script; the entrypoint sets it).
# Test hooks: LIVENESS_NOW (epoch seconds), LIVENESS_HANDSHAKE (command taking host, port and
# timeout), LIVENESS_IBC_CMD (command taking STOP), LIVENESS_PGREP and LIVENESS_PKILL (commands
# taking pgrep/pkill arguments).

BROKERSRE_LIB="${BROKERSRE_LIB:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
if ! declare -F log_event_data >/dev/null; then
  # shellcheck source=/dev/null
  source "${BROKERSRE_LIB}/log.sh"
fi

# The JVM of IBC and the Gateway, as the health check identifies it.
LIVENESS_JVM_PATTERN='ibcalpha\.ibc'

# liveness_setting NAME DEFAULT MIN: print NAME as a whole number when it is one of at most nine
# digits and at least MIN, else DEFAULT (unset and empty also mean DEFAULT).
liveness_setting() {
  local name="$1" default="$2" min="$3" value
  value="${!name:-}"
  if [[ "${value}" =~ ^[0-9]{1,9}$ ]] && [ "$((10#${value}))" -ge "${min}" ]; then
    printf '%s' "$((10#${value}))"
  else
    printf '%s' "${default}"
  fi
}

# liveness_numeric_specs: the numeric settings as NAME:DEFAULT:MIN, in the documented order.
liveness_numeric_specs() {
  printf '%s\n' LIVENESS_INTERVAL_S:30:1 LIVENESS_FAILURES:6:1 LIVENESS_GRACE_S:180:0 \
    LIVENESS_TIMEOUT_S:5:1 LIVENESS_STOP_GRACE_S:60:0 LIVENESS_KILL_GRACE_S:30:0
}

# liveness_invalid_settings: print the names of the settings set to an invalid value, space
# separated, in the documented order (empty when none). The preflight reports them.
liveness_invalid_settings() {
  local out="" spec name min value
  case "${LIVENESS_ACTION:-}" in
    "" | [Ee][Xx][Ii][Tt] | [Nn][Oo][Nn][Ee] | [Oo][Ff][Ff] | [Nn][Oo]) ;;
    *) out="LIVENESS_ACTION" ;;
  esac
  while IFS= read -r spec; do
    name="${spec%%:*}"
    min="${spec##*:}"
    value="${!name:-}"
    [ -n "${value}" ] || continue
    if ! [[ "${value}" =~ ^[0-9]{1,9}$ ]] || [ "$((10#${value}))" -lt "${min}" ]; then
      out+="${out:+ }${name}"
    fi
  done < <(liveness_numeric_specs)
  printf '%s' "${out}"
}

# liveness_read_settings: set the effective settings as globals: LIVENESS_ACTION_EFFECTIVE,
# LIVENESS_INTERVAL, LIVENESS_FAILURES_MAX, LIVENESS_GRACE, LIVENESS_TIMEOUT,
# LIVENESS_STOP_GRACE, LIVENESS_KILL_GRACE.
liveness_read_settings() {
  # off and no are accepted beside none (and any case): a switch-off that leaves the watchdog
  # on because of a word is a trap (the login latch is switched off with `off`).
  case "${LIVENESS_ACTION:-}" in
    [Nn][Oo][Nn][Ee] | [Oo][Ff][Ff] | [Nn][Oo]) LIVENESS_ACTION_EFFECTIVE="none" ;;
    *) LIVENESS_ACTION_EFFECTIVE="exit" ;;
  esac
  LIVENESS_INTERVAL="$(liveness_setting LIVENESS_INTERVAL_S 30 1)"
  LIVENESS_FAILURES_MAX="$(liveness_setting LIVENESS_FAILURES 6 1)"
  LIVENESS_GRACE="$(liveness_setting LIVENESS_GRACE_S 180 0)"
  LIVENESS_TIMEOUT="$(liveness_setting LIVENESS_TIMEOUT_S 5 1)"
  LIVENESS_STOP_GRACE="$(liveness_setting LIVENESS_STOP_GRACE_S 60 0)"
  LIVENESS_KILL_GRACE="$(liveness_setting LIVENESS_KILL_GRACE_S 30 0)"
}

# liveness_init_state: start with no failure, no logged-in stretch and no answer seen.
liveness_init_state() {
  LIVENESS_STREAK=0
  LIVENESS_SINCE=""
  LIVENESS_LAST_OK=""
  LIVENESS_STOP_REQUESTED=0
  LIVENESS_SLEEP_PID=""
  LIVENESS_MARKER_SEEN=""
  liveness_read_settings
}

# liveness_now: the current time in epoch seconds (LIVENESS_NOW when it is a whole number).
liveness_now() {
  if [[ "${LIVENESS_NOW:-}" =~ ^[0-9]{1,12}$ ]]; then
    printf '%s' "${LIVENESS_NOW}"
  else
    printf '%s' "${EPOCHSECONDS}"
  fi
}

# liveness_phase: the phase token from the phase file, or `unknown`.
liveness_phase() {
  local phase=""
  if [ -r "${LOG_DIR:-/var/log/ibgateway}/state/phase" ]; then
    read -r phase <"${LOG_DIR:-/var/log/ibgateway}/state/phase" || true
  fi
  printf '%s' "${phase:-unknown}"
}

# liveness_marker_value FILE: print the first line of a trip marker this watchdog wrote
# (liveness-tripped: the last answered handshake or `never`; relogin-tripped: the moment of the
# trip), or nothing when the marker has gone or cannot be read; always returns 0 and never
# writes to stderr. The entrypoint reads the markers through it after IBC has ended. Why the
# braces: bash opens a redirect's file before it applies a later 2>/dev/null, so
# `read <file 2>/dev/null` put bash's own error into the container's output (review nit).
liveness_marker_value() {
  local value=""
  { read -r value <"$1"; } 2>/dev/null || true
  printf '%s' "${value}"
}

# liveness_port: the Gateway's API port: API_PORT when it is a number, else 4001 for
# TRADING_MODE=live and 4002 otherwise.
liveness_port() {
  if [[ "${API_PORT:-}" =~ ^[0-9]{1,5}$ ]]; then
    printf '%s' "${API_PORT}"
  elif [ "${TRADING_MODE:-paper}" = "live" ]; then
    printf '4001'
  else
    printf '4002'
  fi
}

# liveness_probe: return 0 when the API answers the handshake within LIVENESS_TIMEOUT.
liveness_probe() {
  "${LIVENESS_HANDSHAKE:-${BROKERSRE_LIB}/api-handshake.sh}" 127.0.0.1 "$(liveness_port)" "${LIVENESS_TIMEOUT}" >/dev/null 2>&1
}

# liveness_tick: one evaluation step (see the rule in the header). Returns 20 when the
# classifier's expired-session marker was there (H4; it is removed here, and the caller runs the
# relogin trip, which decides by the phase), 10 when the failures in a row have reached
# LIVENESS_FAILURES (the caller then trips), 0 otherwise. The marker is looked at first and
# without the grace period: IBKR's dialog is its own statement that the session is over.
# LIVENESS_MARKER_SEEN holds `seen:<content>` of a marker that was acted on but could not be
# removed, and is empty otherwise: such a marker (a read-only RUN_DIR, review probe G) returned
# 20 at every tick, so H3 never ran again and a later fresh login was ended. It is now acted on
# once and said once on stderr. A marker that was removed is forgotten at once: a file at that
# path afterwards is a new write. The classifier writes the epoch of each event, so a new expiry
# behind a stuck marker is a new content (one in the same second as the last is not seen).
liveness_tick() {
  local phase now content again marker="${RUN_DIR:-/run/brokersre}/session-expired"
  liveness_read_settings
  if [ -e "${marker}" ]; then
    content=""
    { read -r content <"${marker}"; } 2>/dev/null || true
    if [ "${LIVENESS_MARKER_SEEN:-}" != "seen:${content}" ]; then
      LIVENESS_MARKER_SEEN=""
      rm -f "${marker}" 2>/dev/null || true
      if [ -e "${marker}" ]; then
        again=""
        { read -r again <"${marker}"; } 2>/dev/null || true
        # A different content is a new write that raced the removal: the next tick acts on it.
        if [ "${again}" = "${content}" ]; then
          LIVENESS_MARKER_SEEN="seen:${content}"
          echo "liveness: cannot remove ${marker}: acting on it once; a new expiry is acted on when the classifier writes another epoch" >&2
        fi
      fi
      return 20
    fi
  else
    LIVENESS_MARKER_SEEN=""
  fi
  phase="$(liveness_phase)"
  now="$(liveness_now)"
  if [ "${phase}" != "logged-in" ]; then
    LIVENESS_SINCE=""
    LIVENESS_STREAK=0
    return 0
  fi
  if [ -z "${LIVENESS_SINCE}" ]; then LIVENESS_SINCE="${now}"; fi
  if [ $((now - LIVENESS_SINCE)) -lt "${LIVENESS_GRACE}" ]; then return 0; fi
  if liveness_probe; then
    LIVENESS_STREAK=0
    LIVENESS_LAST_OK="${now}"
    return 0
  fi
  LIVENESS_STREAK=$((LIVENESS_STREAK + 1))
  if [ "${LIVENESS_STREAK}" -ge "${LIVENESS_FAILURES_MAX}" ]; then return 10; fi
  return 0
}

# liveness_gateway_alive: return 0 while the IBC/Gateway JVM runs. The look is bounded to 2 s
# (SIGKILL 1 s later): pgrep reads every process's command line, which can block on a process
# stuck in memory reclaim, a plausible state for a hung JVM. A look that timed out counts as
# alive, so the stop goes on to its next step instead of believing the JVM gone. (A pgrep in
# uninterruptible sleep cannot be ended by any signal; that case stays unbounded.)
liveness_gateway_alive() {
  local rc=0
  timeout -k 1 2 "${LIVENESS_PGREP:-pgrep}" -f "${LIVENESS_JVM_PATTERN}" >/dev/null 2>&1 || rc=$?
  [ "${rc}" -eq 0 ] || [ "${rc}" -eq 124 ] || [ "${rc}" -eq 137 ]
}

# liveness_signal_jvm SIGNAL: send SIGNAL (TERM or KILL) to the JVM, bounded like the look.
liveness_signal_jvm() {
  timeout -k 1 5 "${LIVENESS_PKILL:-pkill}" "-$1" -f "${LIVENESS_JVM_PATTERN}" >/dev/null 2>&1 || true
}

# liveness_wait_gone SECONDS: wait up to SECONDS for the JVM to end, looking twice a second.
# Returns 0 when it has ended, 1 when it still runs.
liveness_wait_gone() {
  local -i limit=$(($1 * 2)) looked=0
  while liveness_gateway_alive; do
    if [ "${looked}" -ge "${limit}" ]; then return 1; fi
    sleep 0.5
    looked+=1
  done
  return 0
}

# liveness_ibc_script_pid: print the process id of IBC's start script from LIVENESS_IBC_PID
# (set by the entrypoint) and return 0, or print nothing and return 1 when the value is not a
# whole number above 1 of at most ten digits. Never 0 or a negative number: `kill` would take
# those for a process group or for every process.
liveness_ibc_script_pid() {
  local pid="${LIVENESS_IBC_PID:-}"
  [[ "${pid}" =~ ^[0-9]{1,10}$ ]] || return 1
  [ "$((10#${pid}))" -gt 1 ] || return 1
  printf '%s' "$((10#${pid}))"
}

# liveness_end_ibc_script: end IBC's start script (ibcstart.sh) with SIGKILL, before the Gateway
# is stopped. Why: the script starts a new Gateway by itself when the one it waits for ends while
# an autorestart file exists, which the Gateway leaves after its first daily restart (IBC 3.24
# ibcstart.sh: the `while :` loop and find_auto_restart). That Gateway would come up under phase
# stopping, which nothing moves on, and the entrypoint, which waits for the script, would never
# see IBC end. SIGKILL, not SIGTERM: the script traps TERM, forwards it to the JVM and then
# decides on a new start as before. The JVM is a process of its own and keeps its output pipe;
# the steps after this one end it, and the entrypoint waits for this watchdog to finish them.
# Without a valid LIVENESS_IBC_PID nothing is done. Always returns 0.
liveness_end_ibc_script() {
  local pid
  pid="$(liveness_ibc_script_pid)" || return 0
  kill -KILL "${pid}" 2>/dev/null || true
}

# liveness_stop_gateway [STOP_GRACE] [KILL_GRACE]: end IBC's start script (see
# liveness_end_ibc_script), then the JVM: IBC's STOP (a tidy logout), then SIGTERM, then
# SIGKILL. The graces default to LIVENESS_STOP_GRACE_S and LIVENESS_KILL_GRACE_S; the
# entrypoint's shutdown passes its own. A hung JVM may never process STOP (IBC handles it on the
# same JVM), which is why the signals follow. The STOP grace is waited only when STOP was
# delivered (ibc-cmd exit 0): a disabled or refused command server, or one that did not answer
# within the `timeout` (a command server on a hung JVM may accept and never answer), means
# SIGTERM at once. Always returns 0.
liveness_stop_gateway() {
  local stop_grace="${1:-${LIVENESS_STOP_GRACE:-60}}" kill_grace="${2:-${LIVENESS_KILL_GRACE:-30}}" rc=0
  liveness_end_ibc_script
  timeout 15 "${LIVENESS_IBC_CMD:-${BROKERSRE_LIB}/ibc-cmd.sh}" STOP >/dev/null 2>&1 || rc=$?
  if [ "${rc}" -eq 0 ]; then liveness_wait_gone "${stop_grace}" && return 0; fi
  liveness_signal_jvm TERM
  liveness_wait_gone "${kill_grace}" && return 0
  liveness_signal_jvm KILL
  return 0
}

# liveness_trip: end the hung Gateway (steps 1 to 5 of the header). Returns 1 without doing
# anything else when the phase is no longer logged-in (step 1; the count and the grace period
# start over), 0 after the Gateway was ended. The marker is written before step 4, so the
# entrypoint knows why the script ended when its wait returns.
liveness_trip() {
  local port rc=0
  phase_write stopping --only-from=logged-in || rc=$?
  if [ "${rc}" -eq 3 ]; then
    LIVENESS_STREAK=0
    LIVENESS_SINCE=""
    return 1
  fi
  port="$(liveness_port)"
  log_event_data healthcheck error api_unresponsive \
    "$(json_object failures "${LIVENESS_FAILURES_MAX}" interval_s "${LIVENESS_INTERVAL}" port "${port}")" \
    "the Gateway's API did not answer ${LIVENESS_FAILURES_MAX} handshakes in a row, ${LIVENESS_INTERVAL} s apart, while logged in: ending the Gateway so that the container's restart policy starts a new login (LIVENESS_ACTION=none switches this off)"
  mkdir -p "${RUN_DIR:-/run/brokersre}" 2>/dev/null || true
  { printf '%s\n' "${LIVENESS_LAST_OK:-never}" >"${RUN_DIR:-/run/brokersre}/liveness-tripped"; } 2>/dev/null || true
  liveness_stop_gateway
  return 0
}

# liveness_remove_autorestart: delete the autorestart files IBC's start script would start a
# Gateway from without a login: regular files named autorestart exactly one directory below
# TWS_SETTINGS_PATH, which is what ibcstart.sh's find_auto_restart uses (`find -type f`, no
# -L, so a symbolic link is neither used there nor removed here). After IBKR expired the session
# such a file holds the expired tokens, and a start that found it would launch the Gateway into
# the same dialog. Only when TWS_SETTINGS_PATH is absolute and its canonical form (`realpath -m`:
# `.`, `..`, repeated slashes and symbolic links resolved) is a directory other than / (anything
# else: one line on stderr, nothing removed). Why canonical: `/.`, `/./` and `/../` are / too,
# and `find /. -mindepth 2 -maxdepth 2` would sweep every /*/autorestart (review probe E). The
# absolute check comes first, on the value as given: realpath would turn a relative path into
# one below the watchdog's working directory. The find runs on the canonical path and is bounded
# to 5 s (SIGKILL 1 s later), like the watchdog's looks at the processes: a settings volume that
# hangs must not keep the trip from stopping the Gateway. A removal that fails or does not
# finish is said on stderr; the caller goes on. Always returns 0.
liveness_remove_autorestart() {
  local settings="${TWS_SETTINGS_PATH:-}" canonical="" rc=0
  if [[ "${settings}" == /* ]]; then
    canonical="$(realpath -m -- "${settings}" 2>/dev/null)" || canonical=""
  fi
  if [[ "${canonical}" != /* ]] || [[ "${canonical}" =~ ^/+$ ]] || [ ! -d "${canonical}" ]; then
    echo "liveness: TWS_SETTINGS_PATH is not an absolute directory other than / ('${settings}'): no autorestart file removed" >&2
    return 0
  fi
  timeout -k 1 5 find "${canonical}" -mindepth 2 -maxdepth 2 -type f -name autorestart -delete 2>/dev/null || rc=$?
  if [ "${rc}" -eq 124 ] || [ "${rc}" -eq 137 ]; then
    echo "liveness: removing the autorestart files below ${settings} did not finish within 5 s" >&2
  elif [ "${rc}" -ne 0 ]; then
    echo "liveness: removing the autorestart files below ${settings} failed" >&2
  fi
  return 0
}

# liveness_relogin_trip: end a Gateway whose session IBKR expired (H4, ADR 0020), when the
# classifier's marker was there at the last tick. Returns 1 without doing anything else when
# the phase is none of logged-in, login and restarting (the move to stopping happens in one
# step under the phase lock; a phase that waits for a person, the prompt cap's hold or one of
# the entrypoint's is never turned into an exit; H3's count starts over), 0 after the Gateway
# was ended. Steps: phase stopping; session_expired_relogin (warn); ${RUN_DIR}/relogin-tripped
# with the current epoch (the session was useful until now, for the restart budget), written
# before IBC's script ends so the entrypoint knows why; IBC's start script ended, before the
# first removal (ibcstart.sh decides on a new start whenever its JVM ends, from an autorestart
# file or cold after a login-dialog or second-factor timeout or a COLDRESTART file: a Gateway
# that ended by itself while the removal ran would be started again until the stop below ends
# the script; liveness_stop_gateway sends the same SIGKILL again to a script that is gone); the
# autorestart files removed; the Gateway stopped as for H3 (STOP, TERM, KILL; behind IBKR's
# modal dialog STOP was seen to start the Gateway's shutdown, tests/fixtures/
# ibc-real-session-expired.log lines 14 to 25, a log that ends before the Gateway exited, so
# TERM and KILL remain for a shutdown that does not finish); the autorestart files
# removed again (the removal before the stop covers a watchdog killed during it, the one after
# it a file the Gateway wrote while it stopped).
liveness_relogin_trip() {
  local rc=0
  phase_write stopping --only-from=logged-in,login,restarting || rc=$?
  if [ "${rc}" -eq 3 ]; then
    LIVENESS_STREAK=0
    LIVENESS_SINCE=""
    return 1
  fi
  log_event healthcheck warn session_expired_relogin \
    "IBKR expired the Gateway's session (IBC logged IBKR's expiry text): ending the Gateway so that the container's restart policy starts a new login with full authentication, which asks a live account for its second factor (LIVENESS_ACTION=none switches this off)"
  mkdir -p "${RUN_DIR:-/run/brokersre}" 2>/dev/null || true
  { printf '%s\n' "$(liveness_now)" >"${RUN_DIR:-/run/brokersre}/relogin-tripped"; } 2>/dev/null || true
  liveness_end_ibc_script
  liveness_remove_autorestart
  liveness_stop_gateway
  liveness_remove_autorestart
  return 0
}

# liveness_request_stop: SIGTERM/SIGINT handler: end the loop at once (the pending sleep is
# killed so the wait returns).
liveness_request_stop() {
  LIVENESS_STOP_REQUESTED=1
  if [ -n "${LIVENESS_SLEEP_PID}" ]; then kill "${LIVENESS_SLEEP_PID}" 2>/dev/null || true; fi
}

# liveness_pause SECONDS: an interruptible sleep (see liveness_request_stop).
liveness_pause() {
  [ "${LIVENESS_STOP_REQUESTED}" -eq 0 ] || return 0
  sleep "$1" &
  LIVENESS_SLEEP_PID=$!
  # A signal that arrived before the pid was known found nothing to kill: look once more.
  if [ "${LIVENESS_STOP_REQUESTED}" -ne 0 ]; then kill "${LIVENESS_SLEEP_PID}" 2>/dev/null || true; fi
  wait "${LIVENESS_SLEEP_PID}" 2>/dev/null || true
  LIVENESS_SLEEP_PID=""
}

# liveness_main: the loop (see Usage). Returns 0.
liveness_main() {
  liveness_init_state
  if [ "${LIVENESS_ACTION_EFFECTIVE}" = "none" ]; then return 0; fi
  trap liveness_request_stop TERM INT
  local tick
  while [ "${LIVENESS_STOP_REQUESTED}" -eq 0 ]; do
    tick=0
    liveness_tick || tick=$?
    if [ "${tick}" -ne 0 ]; then
      [ "${LIVENESS_STOP_REQUESTED}" -eq 0 ] || break
      # An abandoned trip (the phase moved on) goes back to watching.
      case "${tick}" in
        20) if liveness_relogin_trip; then return 0; fi ;;
        *) if liveness_trip; then return 0; fi ;;
      esac
    fi
    liveness_pause "${LIVENESS_INTERVAL}"
  done
  return 0
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  set -u
  liveness_main
fi
