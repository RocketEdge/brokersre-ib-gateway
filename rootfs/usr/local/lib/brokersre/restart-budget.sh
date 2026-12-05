#!/usr/bin/env bash
# Restart budget: a crash-loop breaker for the container (ADR 0019, H2).
#
# Why: a restart policy never gives up, and every container start is a full IBKR login (on a
# live account a second-factor push to a phone). A Gateway that logs in and falls over again, a
# JVM that dies at every start or a preflight that fails every time would loop for ever at
# Docker's pace of one start a minute. The budget lets such a loop heal by restarting a few
# times, then makes the next start hold for a person (phase needs-human) instead of logging in.
#
# Record: ${LOG_DIR}/state/restart-budget on the log volume (next to the login latch), one line
# per fact, oldest first, at most 100 lines:
#     v1 start <epoch> <boot_id>            written by every start, before anything reaches IBKR
#     v1 end <epoch> <boot_id> <kind>       written by an end the entrypoint sees; kind is
#                                           requested (SIGTERM/SIGINT), ibc (IBC ended unasked),
#                                           liveness (the watchdog stopped a hung Gateway) or
#                                           preflight (the preflight failed)
# A kill (OOM, SIGKILL, a host crash) writes nothing: that start's life ends at the next start.
#
# Rule: a quick failure is a start AFTER the last `requested` end, begun within the last
# RESTART_BUDGET_WINDOW_S seconds, that lived less than RESTART_BUDGET_MIN_UPTIME_S. A start's
# life ends at its own `end` line, else at the next start, else now. The budget is exhausted when
# the quick failures reach RESTART_BUDGET. A requested stop therefore gives the next start a
# fresh budget: holding a container ends only that way, so whoever looked at it decides when the
# next login happens.
# A line that cannot be read is skipped, and a record that cannot be read never holds a start
# (a start is held only on positive evidence). Nothing derived from a credential is written.
#
# Settings (an invalid value means the default; restart_budget_invalid_settings names them):
#   RESTART_BUDGET               quick failures that exhaust the budget (default 5; 0 = off)
#   RESTART_BUDGET_WINDOW_S      how far back starts count, seconds (default 1800, at least 1)
#   RESTART_BUDGET_MIN_UPTIME_S  a start that lived this long is not a failure (default 600,
#                                at least 1)
# Test hook: RESTART_BUDGET_NOW (epoch seconds used instead of the clock).
# Requires BOOT_ID (the entrypoint exports it). Defines functions only.

# restart_budget_file: print the path of the record.
restart_budget_file() {
  printf '%s' "${LOG_DIR:-/var/log/ibgateway}/state/restart-budget"
}

# restart_budget_now: print the current time in epoch seconds (RESTART_BUDGET_NOW when it is a
# whole number, for the tests).
restart_budget_now() {
  if [[ "${RESTART_BUDGET_NOW:-}" =~ ^[0-9]{1,12}$ ]]; then
    printf '%s' "${RESTART_BUDGET_NOW}"
  else
    printf '%s' "${EPOCHSECONDS}"
  fi
}

# restart_budget_setting NAME DEFAULT MIN: print the setting NAME as a whole number when it is
# one of at most nine digits and at least MIN, else DEFAULT (unset and empty also mean DEFAULT).
restart_budget_setting() {
  local name="$1" default="$2" min="$3" value
  value="${!name:-}"
  if [[ "${value}" =~ ^[0-9]{1,9}$ ]] && [ "$((10#${value}))" -ge "${min}" ]; then
    printf '%s' "$((10#${value}))"
  else
    printf '%s' "${default}"
  fi
}

# restart_budget_invalid_settings: print the names of the settings that are set to something
# other than a valid value (space separated, in a fixed order; empty when all are valid or
# unset). The preflight reports them; the budget itself uses their defaults.
restart_budget_invalid_settings() {
  local out="" spec name min value
  for spec in RESTART_BUDGET:0 RESTART_BUDGET_WINDOW_S:1 RESTART_BUDGET_MIN_UPTIME_S:1; do
    name="${spec%%:*}"
    min="${spec##*:}"
    value="${!name:-}"
    [ -n "${value}" ] || continue
    if ! [[ "${value}" =~ ^[0-9]{1,9}$ ]] || [ "$((10#${value}))" -lt "${min}" ]; then
      out+="${out:+ }${name}"
    fi
  done
  printf '%s' "${out}"
}

# restart_budget_quick_failures: print the number of quick failures (see the rule above) as of
# now. Prints 0 when the record is missing or not a readable file. Always returns 0.
restart_budget_quick_failures() {
  local file now window min_uptime v kind epoch boot extra start life_end
  local -a start_epochs=() start_boots=()
  local -A end_epochs=()
  local -i count=0 i n
  file="$(restart_budget_file)"
  now="$(restart_budget_now)"
  window="$(restart_budget_setting RESTART_BUDGET_WINDOW_S 1800 1)"
  min_uptime="$(restart_budget_setting RESTART_BUDGET_MIN_UPTIME_S 600 1)"
  if [ ! -f "${file}" ] || [ ! -r "${file}" ]; then
    printf '0'
    return 0
  fi
  while read -r v kind epoch boot extra; do
    [ "${v}" = "v1" ] || continue
    [[ "${epoch}" =~ ^[0-9]{1,12}$ ]] || continue
    [[ "${boot}" =~ ^[0-9a-z]{1,32}$ ]] || continue
    case "${kind}:${extra}" in
      start:)
        start_epochs+=("${epoch}")
        start_boots+=("${boot}")
        ;;
      end:requested)
        # Only starts after the last requested stop count.
        start_epochs=()
        start_boots=()
        end_epochs=()
        ;;
      end:ibc | end:liveness | end:preflight)
        end_epochs["${boot}"]="${epoch}"
        ;;
    esac
  done <"${file}" 2>/dev/null
  n="${#start_epochs[@]}"
  for ((i = 0; i < n; i++)); do
    start="${start_epochs[i]}"
    [ "${start}" -ge $((now - window)) ] || continue
    if [ -n "${end_epochs[${start_boots[i]}]:-}" ]; then
      life_end="${end_epochs[${start_boots[i]}]}"
    elif [ $((i + 1)) -lt "${n}" ]; then
      life_end="${start_epochs[i + 1]}"
    else
      life_end="${now}"
    fi
    if [ $((life_end - start)) -lt "${min_uptime}" ]; then count+=1; fi
  done
  printf '%s' "${count}"
}

# restart_budget_exhausted: return 0 when this start must not log in (the quick failures reached
# RESTART_BUDGET), 1 otherwise (including RESTART_BUDGET=0). Sets RESTART_BUDGET_COUNT (the
# quick failures counted) and RESTART_BUDGET_LIMIT (the budget in force) for the entrypoint's
# message.
# shellcheck disable=SC2034  # RESTART_BUDGET_COUNT and RESTART_BUDGET_LIMIT are read by entrypoint.sh
restart_budget_exhausted() {
  RESTART_BUDGET_LIMIT="$(restart_budget_setting RESTART_BUDGET 5 0)"
  RESTART_BUDGET_COUNT=0
  [ "${RESTART_BUDGET_LIMIT}" -gt 0 ] || return 1
  RESTART_BUDGET_COUNT="$(restart_budget_quick_failures)"
  [ "${RESTART_BUDGET_COUNT}" -ge "${RESTART_BUDGET_LIMIT}" ]
}

# restart_budget_append LINE: append LINE to the record, keeping its last 100 lines. Atomic
# (temporary file and rename). Returns 0 when written, 1 otherwise; never fatal to the caller.
restart_budget_append() {
  local file tmp
  file="$(restart_budget_file)"
  tmp="${file}.tmp.${BASHPID}"
  mkdir -p "${file%/*}" 2>/dev/null || true
  # A directory (or anything else) in the record's place is left alone: a rename would move the
  # temporary file into it.
  if [ -e "${file}" ] && [ ! -f "${file}" ]; then return 1; fi
  if {
    if [ -f "${file}" ]; then tail -n 99 -- "${file}"; fi
    printf '%s\n' "$1"
  } >"${tmp}" 2>/dev/null && mv -f "${tmp}" "${file}" 2>/dev/null; then
    return 0
  fi
  rm -f "${tmp}" 2>/dev/null
  return 1
}

# restart_budget_record_start: record that this container start (BOOT_ID) began now.
# Returns 0 when recorded, 1 otherwise.
restart_budget_record_start() {
  restart_budget_append "v1 start $(restart_budget_now) ${BOOT_ID:-unknown}"
}

# restart_budget_record_end KIND: record how this start ended. KIND is requested, ibc, liveness
# or preflight; any other kind writes nothing and returns 1. Returns 0 when recorded.
restart_budget_record_end() {
  case "${1:-}" in
    requested | ibc | liveness | preflight) ;;
    *) return 1 ;;
  esac
  restart_budget_append "v1 end $(restart_budget_now) ${BOOT_ID:-unknown} $1"
}
