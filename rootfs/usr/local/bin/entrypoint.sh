#!/usr/bin/env bash
# Container entrypoint (run under tini). Orchestrates: ports, config rendering, Xvfb, optional
# VNC, the socat relay, the Gateway log mirror and IBC itself; on SIGTERM asks IBC to STOP the
# Gateway tidily through the command server before stopping the helpers.
#
# Stdout carries only structured JSON events (log contract v2); raw IBC/Gateway output goes to
# ${LOG_DIR}. With IBC_LAUNCH=no everything except IBC starts, which is how the offline tests
# prove rendering, secrets handling, the relay and the read-only filesystem without a login.
set -euo pipefail

BROKERSRE_LIB="${BROKERSRE_LIB:-/usr/local/lib/brokersre}"
# `docker compose run --rm ib-gateway doctor [--json] [--online]`: run the preflight instead of
# the gateway and exit with its status (0 no check failed, 1 a check failed, 2 usage error).
if [ "${1:-}" = "doctor" ]; then
  shift
  exec "${BROKERSRE_LIB}/doctor.sh" "$@"
fi
# shellcheck source=/dev/null
source "${BROKERSRE_LIB}/common.sh"
# shellcheck source=/dev/null
source "${BROKERSRE_LIB}/render-config.sh"
# shellcheck source=/dev/null
source "${BROKERSRE_LIB}/start-xvfb.sh"
# shellcheck source=/dev/null
source "${BROKERSRE_LIB}/start-vnc.sh"
# shellcheck source=/dev/null
source "${BROKERSRE_LIB}/start-socat.sh"
# shellcheck source=/dev/null
source "${BROKERSRE_LIB}/java-env.sh"
# shellcheck source=/dev/null
source "${BROKERSRE_LIB}/start-ibc.sh"
# shellcheck source=/dev/null
source "${BROKERSRE_LIB}/login-latch.sh"
# shellcheck source=/dev/null
source "${BROKERSRE_LIB}/restart-budget.sh"
# Functions only (sourced): the stop sequence the shutdown shares with the watchdog, and the
# watchdog's settings.
# shellcheck source=/dev/null
source "${BROKERSRE_LIB}/liveness.sh"

IBC_PID="" XVFB_PID="" VNC_PID="" SOCAT_PID="" TAIL_PID="" SAMPLER_PID="" LIVENESS_PID=""
# Restart budget (ADR 0019, H2): BUDGET_ACTIVE=yes once this start is recorded (IBC_LAUNCH
# is not no); BUDGET_EXHAUSTED=yes when the quick failures before it reached RESTART_BUDGET, or
# IBKR expired the session more often within 24 h than RESTART_BUDGET_RELOGINS allows re-logins
# (ADR 0020);
# BUDGET_HOLD_REASON names which (restart_budget_exhausted or relogin_budget_exhausted).
BUDGET_ACTIVE="no" BUDGET_EXHAUSTED="no" BUDGET_HOLD_REASON=""
CONTAINER_START_EPOCH="${EPOCHSECONDS}"

# hold_for_human: keep the container up, in the phase it has, until it is stopped.
#
# For the states in which only a person can go on (phase needs-human). Exiting instead would
# hand the container to its restart policy, which starts the next login at once, and the next:
# exactly what those states must prevent. The container stays up and unhealthy; SIGTERM still
# runs the normal shutdown through the trap. Never returns.
hold_for_human() {
  while true; do
    sleep 3600 &
    wait $! 2>/dev/null || true
  done
}

# hold_restart_budget: hold this start because the restart budget is exhausted (ADR 0019, H2).
#
# The starts before it each ended within RESTART_BUDGET_MIN_UPTIME_S, so another login would
# most likely end the same way, and every login of a live account pushes a second factor to a
# phone. Like the login latch: phase needs-human, one needs_human event that names the budget
# and the way out, the credentials dropped before the one child of this state (the sampler)
# starts, then hold. A requested stop (docker restart) records `requested` and so gives the
# next start a fresh budget. Uses BUDGET_HOLD_REASON and RESTART_BUDGET_COUNT and
# RESTART_BUDGET_LIMIT (restart_budget_exhausted) or RESTART_BUDGET_RELOGIN_COUNT and
# RESTART_BUDGET_RELOGIN_LIMIT (restart_budget_relogins_exhausted, ADR 0020: the watchdog ended
# COUNT Gateways whose session IBKR expired within 24 h, one more than the LIMIT re-logins
# allowed, so LIMIT re-logins came before this start). Never returns.
hold_restart_budget() {
  local window min_uptime
  window="$(restart_budget_setting RESTART_BUDGET_WINDOW_S 1800 1)"
  min_uptime="$(restart_budget_setting RESTART_BUDGET_MIN_UPTIME_S 600 1)"
  set_phase needs-human
  if [ "${BUDGET_HOLD_REASON}" = "relogin_budget_exhausted" ]; then
    log_event_data entrypoint error needs_human \
      "$(json_object reason relogin_budget_exhausted relogins "${RESTART_BUDGET_RELOGIN_COUNT}" budget "${RESTART_BUDGET_RELOGIN_LIMIT}" window_s 86400)" \
      "re-login budget exhausted: IBKR expired the session ${RESTART_BUDGET_RELOGIN_COUNT} times within 24 h, more than the ${RESTART_BUDGET_RELOGIN_LIMIT} re-logins RESTART_BUDGET_RELOGINS allows, so no login is attempted. IBKR expires a session once a week: look at the events of those starts (session_expired, session_expired_relogin) and, with SCREENSHOTS=yes, at the screenshots taken when each session expired (screens/*-session_expired.xwd on the log volume; the watchdog ended those Gateways, so their dialogs are gone), then restart the container (docker restart): a requested stop gives the next start a fresh budget. RESTART_BUDGET_RELOGINS=0 switches this cap off"
  else
    log_event_data entrypoint error needs_human \
      "$(json_object reason restart_budget_exhausted quick_failures "${RESTART_BUDGET_COUNT}" budget "${RESTART_BUDGET_LIMIT}" window_s "${window}" min_uptime_s "${min_uptime}")" \
      "restart budget exhausted: ${RESTART_BUDGET_COUNT} starts within ${window} s each ended within ${min_uptime} s, so no login is attempted. Find the cause in the events of those starts (ibc_exited, api_unresponsive, session_expired_relogin, doctor_failed), then restart the container (docker restart): a requested stop gives the next start a fresh budget. RESTART_BUDGET=0 switches the breaker off"
  fi
  unset TWS_USERID TWS_PASSWORD VNC_SERVER_PASSWORD
  "${BROKERSRE_LIB}/sampler.sh" &
  SAMPLER_PID=$!
  hold_for_human
}

# stop_liveness: end the liveness watchdog at once (SIGTERM ends its loop; see liveness.sh).
# Does not wait. Safe to call twice and without a watchdog.
stop_liveness() {
  if [ -n "${LIVENESS_PID}" ]; then kill -TERM "${LIVENESS_PID}" 2>/dev/null || true; fi
}

# stop_sampler: ask the sampler for its last sample and wait for it, at most 6 s.
#
# The last sample is what reports an OOM kill of the Gateway: the 30 s loop would be too late,
# because the container ends right after IBC and the counter lives in this container's cgroup.
# The wait is bounded and ends with SIGKILL, so a sampler held up by a volume that hangs cannot
# delay the container's exit. Safe to call twice and without a sampler.
stop_sampler() {
  local waited=0
  if [ -z "${SAMPLER_PID}" ]; then return 0; fi
  kill -TERM "${SAMPLER_PID}" 2>/dev/null || true
  while kill -0 "${SAMPLER_PID}" 2>/dev/null && [ "${waited}" -lt 60 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  kill -KILL "${SAMPLER_PID}" 2>/dev/null || true
  SAMPLER_PID=""
}

# shellcheck disable=SC2317,SC2329  # invoked through the TERM/INT trap, which shellcheck cannot follow
shutdown() {
  trap - TERM INT
  log_event entrypoint info shutdown_requested "SIGTERM/SIGINT received; stopping IB Gateway tidily"
  # Recorded first: should the stop outlast Docker's grace period and end in SIGKILL, the next
  # start still knows that this end was asked for (ADR 0019, H2).
  if [ "${BUDGET_ACTIVE}" = "yes" ]; then restart_budget_record_end requested || true; fi
  stop_liveness
  set_phase stopping
  if [ -n "${IBC_PID}" ] && kill -0 "${IBC_PID}" 2>/dev/null; then
    # IBC's start script goes first (SIGKILL), then the Gateway: STOP through the command server
    # (waited for up to 60 s when delivered), SIGTERM, 10 s, SIGKILL. The same sequence as the
    # watchdog's (liveness_stop_gateway). Why the script first: it starts a new Gateway when the
    # one it waits for ends while an autorestart file exists, which the Gateway leaves after its
    # first daily restart, and a stop must never log in again (review of 2026-12-05, S8; before,
    # the stop sent STOP, the script relaunched, and the container was killed at Docker's grace).
    LIVENESS_IBC_PID="${IBC_PID}" liveness_stop_gateway 60 10
    # Reap the killed script here, its job notice discarded: the output is JSON events only.
    wait "${IBC_PID}" 2>/dev/null || true
  fi
  stop_sampler
  for p in "${TAIL_PID}" "${SOCAT_PID}" "${VNC_PID}" "${XVFB_PID}"; do
    if [ -n "${p}" ]; then kill "${p}" 2>/dev/null || true; fi
  done
  pkill -x socat 2>/dev/null || true
  log_event entrypoint info shutdown_complete "all processes stopped"
  set_phase stopped
  exit 0
}
trap shutdown TERM INT

# Fail fast and legibly when a writable path is not writable by this uid. A tmpfs mounted
# without uid=1000,gid=1000 is root-owned 0755 (docs/env-vars.md, "Read-only root filesystem").
for dir in "${LOG_DIR}" "${RUN_DIR}" "${TWS_SETTINGS_PATH}"; do
  if ! mkdir -p "${dir}" 2>/dev/null || [ ! -w "${dir}" ]; then
    log_event entrypoint error dirs_not_writable "${dir} is not writable by uid $(id -u) (owner $(stat -c '%u:%g mode %a' "${dir}" 2>/dev/null || echo missing)); mount tmpfs with uid=1000,gid=1000 when running read-only"
    exit 1
  fi
done
mkdir -p "${LOG_DIR}/ibc" "${LOG_DIR}/jts" "${LOG_DIR}/state" "${LOG_DIR}/events" "${LOG_DIR}/metrics"
# From here on every event carries this start's boot id and a sequence number (log.sh).
new_boot_id
set_phase starting
log_event_data entrypoint info container_start \
  "$(json_object gateway_version "${IB_GATEWAY_VERSION}" channel "${IB_GATEWAY_CHANNEL}" ibc_version "${IBC_VERSION}" ibc_release "${IBC_RELEASE_TAG:-}" trading_mode "${TRADING_MODE:-}" instance "${IBGW_INSTANCE:-default}")" \
  "brokersre-ib-gateway ${IB_GATEWAY_VERSION} (${IB_GATEWAY_CHANNEL}) IBC ${IBC_VERSION} starting as uid $(id -u)"

# Restart budget (restart-budget.sh, ADR 0019, H2): count the quick failures of the starts
# before this one, then record this start, before anything can reach IBKR. A start that is
# over budget is held further down (after the preflight, so its findings are still reported).
# Not in test mode (IBC_LAUNCH=no): no login, so nothing to bound.
if [ "${IBC_LAUNCH}" != "no" ]; then
  BUDGET_ACTIVE="yes"
  if restart_budget_exhausted; then
    BUDGET_EXHAUSTED="yes" BUDGET_HOLD_REASON="restart_budget_exhausted"
  elif restart_budget_relogins_exhausted; then
    BUDGET_EXHAUSTED="yes" BUDGET_HOLD_REASON="relogin_budget_exhausted"
  fi
  restart_budget_record_start || true
fi
# Second-factor prompt cap this start begins with (reviews Y3 and F1, ADR 0020):
# TWOFA_MAX_PROMPTS when it sets one, else 3 when the start follows a session_expired end within
# 24 h with no requested end since, else 0. The implicit 3 lasts until the start's first
# completed login; then the classifier applies TWOFA_MAX_PROMPTS as set. Not exported: start_ibc
# hands it to the classifier only, as BROKERSRE_FIRST_LOGIN_PROMPT_CAP, and render_config reports
# it (config_rendered data.twofa_max_prompts); the operator's TWOFA_MAX_PROMPTS and the
# configuration fingerprint stay as set.
# shellcheck disable=SC2034  # read by start_ibc (start-ibc.sh) and config_data (render-config.sh)
EFFECTIVE_PROMPT_CAP="$(restart_budget_prompt_cap)"

# Preflight (doctor.sh): name every configuration problem and its fix before anything starts.
# A start is stopped only on positive evidence that a check failed: exit status 1 AND the
# verdict `fail` in the result file this run wrote (DOCTOR_STRICT=no turns a failure into a
# warning and the verdict into `warn`). Any other non-zero end is a defect of the preflight
# itself, which must never stop a gateway: it is logged and the start continues, with the
# checks further down (dirs, credentials, Java home) still behind it.
# It runs before render_config because it inspects the secret files.
doctor_result_file="${DOCTOR_RESULT_FILE:-${RUN_DIR}/doctor.result}"
doctor_status=0
doctor_verdict=""
rm -f "${doctor_result_file}" 2>/dev/null || true
"${BROKERSRE_LIB}/doctor.sh" --startup || doctor_status=$?
if [ -r "${doctor_result_file}" ]; then read -r doctor_verdict <"${doctor_result_file}" || true; fi
if [ "${doctor_status}" -eq 1 ] && [ "${doctor_verdict}" = "fail" ]; then
  # Over budget, a failing preflight holds instead of exiting: a configuration error stops after
  # the budget rather than looping for ever (L33). Within it, it exits as before and counts.
  if [ "${BUDGET_EXHAUSTED}" = "yes" ]; then hold_restart_budget; fi
  if [ "${BUDGET_ACTIVE}" = "yes" ]; then restart_budget_record_end preflight || true; fi
  set_phase exited
  exit 1
elif [ "${doctor_status}" -ne 0 ]; then
  log_event doctor warn doctor_warning "the preflight could not run or ended abnormally (exit status ${doctor_status}); the start continues"
fi

# Rejected-login latch (login-latch.sh): when IBKR rejected these very credentials at an
# earlier start, do not send them again. The fingerprint (modification times of the secret
# files, never their content) is taken here, while the credential variables still exist, and
# exported for the classifier, which records a rejection of this start under it.
LOGIN_CRED_FINGERPRINT="$(credential_fingerprint)"
export LOGIN_CRED_FINGERPRINT
if [ "${IBC_LAUNCH}" != "no" ] && login_latch_apply; then
  set_phase needs-human
  log_event entrypoint error login_rejected_latched "IBKR rejected these credentials at ${LOGIN_LATCH_SINCE} and the secret files have not changed since, so no login is attempted. Correct the secret files and start the container again (credentials passed as variables: set LOGIN_LATCH=clear for one start)"
  # No login means no configuration is rendered, which is where the credentials normally
  # leave this shell: drop them here, before the one child of this state starts.
  unset TWS_USERID TWS_PASSWORD VNC_SERVER_PASSWORD
  # The resource samples go on, so a reader of the log volume sees a gateway that is up and
  # waiting, not one that fell silent.
  "${BROKERSRE_LIB}/sampler.sh" &
  SAMPLER_PID=$!
  hold_for_human
fi
if [ "${BUDGET_EXHAUSTED}" = "yes" ]; then hold_restart_budget; fi

set_ports
render_config
# Before any helper starts: a Java home that cannot be written must stop the container here,
# not leave a half-started one behind (java-env.sh explains why the Gateway needs it).
java_env
start_xvfb
start_vnc
start_socat
"${BROKERSRE_LIB}/tail-gateway-logs.sh" &
TAIL_PID=$!
# Resource sampler: metrics/metrics.jsonl plus the oom_kill, disk_low, login_stalled and
# memory_high events. Started after render_config, so no secret is left in its environment.
"${BROKERSRE_LIB}/sampler.sh" &
SAMPLER_PID=$!

if [ "${IBC_LAUNCH}" = "no" ]; then
  log_event entrypoint warn ibc_not_launched "IBC_LAUNCH=no: IBC and IB Gateway are NOT started (test mode)"
  set_phase test-mode
  wait "${SOCAT_PID}"
  exit 0
fi

# The watchdog's trip markers and the classifier's expired-session marker of an earlier start
# must not explain this start's end, nor end this start's Gateway: without a tmpfs,
# /run/brokersre survives `docker restart`.
rm -f "${RUN_DIR}/liveness-tripped" "${RUN_DIR}/relogin-tripped" "${RUN_DIR}/session-expired" 2>/dev/null || true
start_ibc
# Liveness watchdog (liveness.sh, ADR 0019, H3, and ADR 0020, H4): ends a logged-in Gateway
# whose API stopped answering, and a Gateway whose session IBKR expired. It gets the process id
# of IBC's start script, which it ends first so that the script cannot start a new Gateway (see
# liveness_end_ibc_script). LIVENESS_ACTION=none (or off, no): none.
liveness_read_settings
if [ "${LIVENESS_ACTION_EFFECTIVE}" = "exit" ]; then
  LIVENESS_IBC_PID="${IBC_PID}" "${BROKERSRE_LIB}/liveness.sh" &
  LIVENESS_PID=$!
fi
rc=0
# stderr of the wait goes nowhere: when IBC's start script dies of a signal (the watchdog's
# SIGKILL, an OOM kill), bash reports the job as a plain-text "Killed" line on stderr, which
# would break the log contract (the container's output is JSON events only).
wait "${IBC_PID}" 2>/dev/null || rc=$?
ended_phase="$(current_phase)"
end_cause="ibc"
useful_until=""

# wait_for_watchdog: the watchdog ended IBC's start script and is now ending the Gateway JVM (at
# most about LIVENESS_STOP_GRACE_S + LIVENESS_KILL_GRACE_S + 15 s, plus the bounded looks and,
# for H4, the two removals of the autorestart files): let it finish, so the container does not
# end under a Gateway that is still logging out. The wait is capped (review S7): a watchdog that
# never returns must not leave the container in phase stopping, neither exited nor held; the
# container's end then takes the JVM with it.
wait_for_watchdog() {
  local cap waited
  [ -n "${LIVENESS_PID}" ] || return 0
  cap=$((LIVENESS_STOP_GRACE + LIVENESS_KILL_GRACE + 60))
  for ((waited = 0; waited < cap * 2; waited++)); do
    kill -0 "${LIVENESS_PID}" 2>/dev/null || break
    sleep 0.5
  done
  kill -KILL "${LIVENESS_PID}" 2>/dev/null || true
  wait "${LIVENESS_PID}" 2>/dev/null || true
}

if [ -e "${RUN_DIR}/liveness-tripped" ]; then
  end_cause="liveness"
  wait_for_watchdog
  # The marker holds the last answered handshake, or `never`: the start was useful until then
  # (for the restart budget; a start that never answered lived 0 s).
  useful_until="$(liveness_marker_value "${RUN_DIR}/liveness-tripped")"
  if [ "${useful_until}" = "never" ]; then useful_until="${RESTART_BUDGET_STARTED_AT:-}"; fi
elif [ -e "${RUN_DIR}/relogin-tripped" ]; then
  # H4 (ADR 0020): IBKR expired the session and the watchdog ended the Gateway for a new login.
  # The marker holds the moment of the trip, until which the session was useful.
  end_cause="session_expired"
  wait_for_watchdog
  useful_until="$(liveness_marker_value "${RUN_DIR}/relogin-tripped")"
fi
stop_liveness
if [ "${ended_phase}" = "needs-human" ]; then
  log_event_data ibc warn ibc_exited \
    "$(json_object ibc_status "${rc}" phase "${ended_phase}" uptime_s "$((EPOCHSECONDS - CONTAINER_START_EPOCH))" cause "${end_cause}")" \
    "IBC process exited with status ${rc}"
  # IBC was stopped on purpose because only a person can go on (for example: the second factor
  # was not approved after TWOFA_MAX_PROMPTS prompts). Exiting here would let a restart policy
  # start the next login at once, and the next, defeating the cap. The container stays up,
  # unhealthy, with the phase needs-human, until a person restarts it; SIGTERM still runs the
  # normal shutdown through the trap.
  log_event entrypoint error needs_human "IBC has stopped and the gateway waits for a person; restart the container to log in again"
  hold_for_human
fi
# Nobody asked IBC to end (ADR 0019, H1): exit 75 (EX_TEMPFAIL), whatever IBC's own status, so
# that every restart policy, `on-failure` ones included, starts a new login; the restart budget
# counts this end, so a start that keeps failing ends in a hold instead of a loop.
log_event_data ibc warn ibc_exited \
  "$(json_object ibc_status "${rc}" phase "${ended_phase}" uptime_s "$((EPOCHSECONDS - CONTAINER_START_EPOCH))" cause "${end_cause}" exit_code 75)" \
  "IBC process exited with status ${rc}"
if [ "${BUDGET_ACTIVE}" = "yes" ]; then restart_budget_record_end "${end_cause}" "${useful_until}" || true; fi
stop_sampler
set_phase exited
exit 75
