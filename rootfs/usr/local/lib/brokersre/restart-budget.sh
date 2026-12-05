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
# per fact, oldest first, at most max(100, 2 x RESTART_BUDGET + 10) lines:
#     v1 start <epoch> <boot_id>            written by every start, before anything reaches IBKR
#     v1 end <epoch> <boot_id> <kind>       written by an end the entrypoint sees; kind is
#                                           requested (SIGTERM/SIGINT), ibc (IBC ended unasked),
#                                           liveness (the watchdog stopped a hung Gateway) or
#                                           preflight (the preflight failed). The epoch is when
#                                           the start stopped being useful: the end itself, but
#                                           for liveness the Gateway's last answered handshake
#                                           (the start's own epoch when it never answered), so
#                                           the minutes the watchdog needs to see a hang never
#                                           count as a healthy life.
# A kill (OOM, SIGKILL, a host crash) writes nothing: that start's life ends at the next start.
# Epochs are plain whole numbers without a leading zero.
#
# Rule (a streak): only starts AFTER the last `requested` end count. From the newest start back,
# each one is a quick failure while it lived less than RESTART_BUDGET_MIN_UPTIME_S and began
# within RESTART_BUDGET_WINDOW_S of the start after it (the newest one: of now). The first start
# that lived longer, began earlier, or lies after its successor (or after now, or ended before it
# began: a clock that was stepped back) ends the streak. A start's life ends at its own `end`
# line, else at the next start, else now. The budget is exhausted when the streak reaches
# RESTART_BUDGET. A requested stop therefore gives the next start a fresh budget: holding a
# container ends only that way, so whoever looked at it decides when the next login happens.
# Why a streak, not "the starts within the last WINDOW" (the first version): with a 1800 s
# window and a budget of 5, a failure that recurred more than 360 s apart was never held, and
# every watchdog trip takes longer than that (review of 2026-12-05, C1). In a streak the window
# only bounds the gap between two starts, so a cycle of any length below it is caught.
# A line that cannot be read is skipped, and a record that cannot be read never holds a start
# (a start is held only on positive evidence). Nothing derived from a credential is written.
#
# Settings (an invalid value means the default; restart_budget_invalid_settings names them):
#   RESTART_BUDGET               quick failures in a row that exhaust the budget (default 5;
#                                0 = off)
#   RESTART_BUDGET_WINDOW_S      the longest gap from one start of a streak to the next, and from
#                                the newest to now, seconds (default 1800, at least 1)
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
  if [[ "${RESTART_BUDGET_NOW:-}" =~ ^[1-9][0-9]{0,11}$ ]]; then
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

# restart_budget_quick_failures: print the length of the streak of quick failures (see the rule
# above) as of now. Prints 0 when the record is missing or not a readable file. Always returns 0.
restart_budget_quick_failures() {
  local file now window min_uptime v kind epoch boot extra start life_end next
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
    # No leading zero: bash arithmetic would read it as octal (and print an error to stdout's
    # neighbour, the container output, which must stay JSON).
    [[ "${epoch}" =~ ^[1-9][0-9]{0,11}$ ]] || continue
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
  next="${now}"
  for ((i = n - 1; i >= 0; i--)); do
    start="${start_epochs[i]}"
    # A start after its successor (or after now) means the clock was stepped back: no evidence.
    [ "${start}" -le "${next}" ] || break
    [ $((next - start)) -le "${window}" ] || break
    if [ -n "${end_epochs[${start_boots[i]}]:-}" ]; then
      life_end="${end_epochs[${start_boots[i]}]}"
    elif [ $((i + 1)) -lt "${n}" ]; then
      life_end="${start_epochs[i + 1]}"
    else
      life_end="${now}"
    fi
    [ "${life_end}" -ge "${start}" ] || break
    [ $((life_end - start)) -lt "${min_uptime}" ] || break
    count+=1
    next="${start}"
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

# restart_budget_keep_lines: print how many lines the record keeps: 100, or more when the budget
# needs it (two lines per counted start, plus room), so that any RESTART_BUDGET can be reached.
restart_budget_keep_lines() {
  local limit
  limit="$(restart_budget_setting RESTART_BUDGET 5 0)"
  if [ $((2 * limit + 10)) -gt 100 ]; then printf '%s' $((2 * limit + 10)); else printf '100'; fi
}

# restart_budget_append LINE: append LINE to the record, keeping its last
# restart_budget_keep_lines lines. Atomic (temporary file and rename). Returns 0 when written,
# 1 otherwise; never fatal to the caller.
restart_budget_append() {
  local file tmp keep
  file="$(restart_budget_file)"
  tmp="${file}.tmp.${BASHPID}"
  keep="$(restart_budget_keep_lines)"
  mkdir -p "${file%/*}" 2>/dev/null || true
  # A directory (or anything else) in the record's place is left alone: a rename would move the
  # temporary file into it.
  if [ -e "${file}" ] && [ ! -f "${file}" ]; then return 1; fi
  if {
    if [ -f "${file}" ]; then tail -n $((keep - 1)) -- "${file}"; fi
    printf '%s\n' "$1"
  } >"${tmp}" 2>/dev/null && mv -f "${tmp}" "${file}" 2>/dev/null; then
    return 0
  fi
  rm -f "${tmp}" 2>/dev/null
  return 1
}

# restart_budget_record_start: record that this container start (BOOT_ID) began now, and keep
# that moment in RESTART_BUDGET_STARTED_AT for restart_budget_record_end. Returns 0 when
# recorded, 1 otherwise.
restart_budget_record_start() {
  RESTART_BUDGET_STARTED_AT="$(restart_budget_now)"
  restart_budget_append "v1 start ${RESTART_BUDGET_STARTED_AT} ${BOOT_ID:-unknown}"
}

# restart_budget_record_end KIND [USEFUL_UNTIL]: record how this start ended. KIND is requested,
# ibc, liveness or preflight; any other kind writes nothing and returns 1. USEFUL_UNTIL (epoch
# seconds) is when the start stopped being useful, for the watchdog: its last answered handshake,
# or RESTART_BUDGET_STARTED_AT when the API never answered. It is used only when it is a plain
# whole number between this start (when known) and now; anything else means now, which can only
# make the life longer (fails open: a start is held only on positive evidence). Returns 0 when
# recorded.
restart_budget_record_end() {
  local kind="${1:-}" until="${2:-}" now
  case "${kind}" in
    requested | ibc | liveness | preflight) ;;
    *) return 1 ;;
  esac
  now="$(restart_budget_now)"
  if ! [[ "${until}" =~ ^[1-9][0-9]{0,11}$ ]] || [ "${until}" -gt "${now}" ] \
    || { [[ "${RESTART_BUDGET_STARTED_AT:-}" =~ ^[1-9][0-9]{0,11}$ ]] && [ "${until}" -lt "${RESTART_BUDGET_STARTED_AT}" ]; }; then
    until="${now}"
  fi
  restart_budget_append "v1 end ${until} ${BOOT_ID:-unknown} ${kind}"
}
