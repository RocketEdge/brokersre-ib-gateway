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
# per fact, oldest first, at most max(100, 2 x RESTART_BUDGET + 10, 2 x RESTART_BUDGET_RELOGINS
# + 10) lines (restart_budget_keep_lines):
#     v1 start <epoch> <boot_id>            written by every start, before anything reaches IBKR
#     v1 end <epoch> <boot_id> <kind>       written by an end the entrypoint sees; kind is
#                                           requested (SIGTERM/SIGINT), ibc (IBC ended unasked),
#                                           liveness (the watchdog stopped a hung Gateway),
#                                           preflight (the preflight failed) or session_expired
#                                           (the watchdog ended a Gateway whose session IBKR
#                                           expired, ADR 0020). The epoch is when the start
#                                           stopped being useful: the end itself, but for
#                                           liveness the Gateway's last answered handshake (the
#                                           start's own epoch when it never answered), so the
#                                           minutes the watchdog needs to see a hang never count
#                                           as a healthy life, and for session_expired the
#                                           moment of the watchdog's trip.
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
# Second rule, re-logins (ADR 0020): a session_expired end counts in the streak like any end,
# but a start that lived long before IBKR expired its session ends no streak of quick failures.
# So the session_expired ends after the last requested end and within the last 24 h are counted
# on their own: RESTART_BUDGET_RELOGINS=N allows N automatic re-logins, and the start after the
# (N+1)-th such end holds too (restart_budget_relogins_exhausted). IBKR expires a session once
# a week.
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
#   RESTART_BUDGET_RELOGINS      automatic re-logins after session_expired ends within 24 h after
#                                the last requested end; one more such end holds the next start
#                                (default 2; 0 = off; apart from RESTART_BUDGET)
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

# twofa_max_prompts_setting: print the second-factor prompt cap TWOFA_MAX_PROMPTS sets, as a
# decimal whole number when it is one to nine ASCII digits (leading zeros allowed), else 0 (no
# cap; unset and empty too). The one reading of the setting, for the classifier, the doctor and
# the entrypoint: the classifier accepted any number of digits while the doctor took nine, so
# 0000000001 was a cap of 1 to one and none to the other, and bash's test builtin cannot compare
# a number of 19 or more digits (it printed an error at every prompt).
twofa_max_prompts_setting() {
  local value="${TWOFA_MAX_PROMPTS:-}"
  if [[ "${value}" =~ ^[0-9]{1,9}$ ]]; then
    printf '%s' "$((10#${value}))"
  else
    printf '0'
  fi
}

# restart_budget_invalid_settings: print the names of the settings that are set to something
# other than a valid value (space separated, in a fixed order; empty when all are valid or
# unset). The preflight reports them; the budget itself uses their defaults.
restart_budget_invalid_settings() {
  local out="" spec name min value
  for spec in RESTART_BUDGET:0 RESTART_BUDGET_WINDOW_S:1 RESTART_BUDGET_MIN_UPTIME_S:1 RESTART_BUDGET_RELOGINS:0; do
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
  # `done 2>/dev/null <file`, in that order: bash opens the record before a later 2>/dev/null
  # applies, and a record that became unreadable after the check above printed bash's own error.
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
      end:ibc | end:liveness | end:preflight | end:session_expired)
        end_epochs["${boot}"]="${epoch}"
        ;;
    esac
  done 2>/dev/null <"${file}"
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

# restart_budget_relogins: print how many session_expired ends (H4, ADR 0020: the watchdog ended
# a Gateway whose session IBKR expired) the record holds after its last requested end and within
# the last 86400 s, counting an end exactly 86400 s old. An end recorded after now (a clock that
# was stepped back) does not count. Prints 0 when the record is missing or not a readable file.
# Always returns 0.
restart_budget_relogins() {
  local file now v kind epoch boot extra
  local -i count=0
  file="$(restart_budget_file)"
  now="$(restart_budget_now)"
  if [ ! -f "${file}" ] || [ ! -r "${file}" ]; then
    printf '0'
    return 0
  fi
  # `done 2>/dev/null <file`, in that order, as in restart_budget_quick_failures.
  while read -r v kind epoch boot extra; do
    [ "${v}" = "v1" ] || continue
    [[ "${epoch}" =~ ^[1-9][0-9]{0,11}$ ]] || continue
    [[ "${boot}" =~ ^[0-9a-z]{1,32}$ ]] || continue
    case "${kind}:${extra}" in
      end:requested) count=0 ;;
      end:session_expired)
        if [ "${epoch}" -le "${now}" ] && [ $((now - epoch)) -le 86400 ]; then count+=1; fi
        ;;
    esac
  done 2>/dev/null <"${file}"
  printf '%s' "${count}"
}

# restart_budget_relogins_exhausted: return 0 when this start must not log in because IBKR
# expired the session more often than RESTART_BUDGET_RELOGINS allows re-logins (default 2, 0 =
# off): RESTART_BUDGET_RELOGINS=N lets the starts after N session_expired ends log in, and holds
# the start after the (N+1)-th; 1 otherwise. Each counted end was followed by one start, so the
# count is also the number of the re-login this start would be. Why a cap of its own: each such
# start lived long, so the streak never counts it, yet IBKR expires a session once a week; more
# in a day mean something else (IBKR's maintenance invalidating again, a false match), and every
# re-login of a live account pushes a second factor to a phone. Independent of RESTART_BUDGET
# (which may be 0). Sets RESTART_BUDGET_RELOGIN_COUNT (the session_expired ends counted) and
# RESTART_BUDGET_RELOGIN_LIMIT (the re-logins allowed) for the entrypoint's message.
# shellcheck disable=SC2034  # RESTART_BUDGET_RELOGIN_COUNT and _LIMIT are read by entrypoint.sh
restart_budget_relogins_exhausted() {
  RESTART_BUDGET_RELOGIN_LIMIT="$(restart_budget_setting RESTART_BUDGET_RELOGINS 2 0)"
  RESTART_BUDGET_RELOGIN_COUNT=0
  [ "${RESTART_BUDGET_RELOGIN_LIMIT}" -gt 0 ] || return 1
  RESTART_BUDGET_RELOGIN_COUNT="$(restart_budget_relogins)"
  [ "${RESTART_BUDGET_RELOGIN_COUNT}" -gt "${RESTART_BUDGET_RELOGIN_LIMIT}" ]
}

# restart_budget_prompt_cap: print the second-factor prompt cap the classifier of this start
# begins with (reviews Y3 and F1, ADR 0020): twofa_max_prompts_setting when it sets a cap (above
# 0), else 3 when the record holds a session_expired end within the last 86400 s after its last
# requested end (restart_budget_relogins above 0: this start re-logs in after an expired session,
# or follows one within a day, whatever ended the starts between), else 0, no cap. The implicit 3
# holds only until the start's first completed login: the classifier then applies
# TWOFA_MAX_PROMPTS as set (classify-ibc-log.sh). Why: such a re-login authenticates in full, so
# a live account's phone is asked for a second factor, and with no cap IBC asks again about every
# 190 s without end; nobody asked for this start, so nobody may be there to answer. The weekly
# prompts after that login are the operator's to cap. Why 3: the cap the docs suggest for
# TWOFA_MAX_PROMPTS, about ten minutes of prompts. Apart from RESTART_BUDGET_RELOGINS (which may
# be 0): that cap bounds the re-logins, this one the prompts of each. No variable of its own: the
# operator's TWOFA_MAX_PROMPTS still decides when it is set.
restart_budget_prompt_cap() {
  local setting
  setting="$(twofa_max_prompts_setting)"
  if [ "${setting}" -gt 0 ]; then
    printf '%s' "${setting}"
  elif [ "$(restart_budget_relogins)" -gt 0 ]; then
    printf '3'
  else
    printf '0'
  fi
}

# restart_budget_keep_lines: print how many lines the record keeps: 100, or more when the budget
# or the re-login cap needs it (two lines per counted start, plus room: RESTART_BUDGET starts and
# RESTART_BUDGET_RELOGINS + 1 ends need at most 2 x N + 2 lines). Any RESTART_BUDGET can be
# reached: its streak is unbroken, so no other line sits between its starts. The re-login cap's
# ends are not: every other end that was not requested (a quick failure as well as a start that
# lived longer) adds two lines between them, and enough of them push the day's earliest expiries
# out, so the cap then counts fewer (with the default caps, any 48 such ends between the first
# and the third expiry of a day let the start after the third log in, as long as the restart
# budget does not hold first; re-review N2 and its verification). Not worth a longer record:
# that is 48 failed starts within one day, and the cost is a re-login more, whose prompts the
# implicit cap still bounds.
restart_budget_keep_lines() {
  local limit relogins keep=100
  limit="$(restart_budget_setting RESTART_BUDGET 5 0)"
  relogins="$(restart_budget_setting RESTART_BUDGET_RELOGINS 2 0)"
  if [ $((2 * limit + 10)) -gt "${keep}" ]; then keep=$((2 * limit + 10)); fi
  if [ $((2 * relogins + 10)) -gt "${keep}" ]; then keep=$((2 * relogins + 10)); fi
  printf '%s' "${keep}"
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
  # The outer braces put 2>/dev/null in force before the temporary file's redirect: bash
  # reports a file it cannot open on the stderr in force at that moment (JSON only here).
  if {
    {
      if [ -f "${file}" ]; then tail -n $((keep - 1)) -- "${file}"; fi
      printf '%s\n' "$1"
    } >"${tmp}"
  } 2>/dev/null && mv -f "${tmp}" "${file}" 2>/dev/null; then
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
# ibc, liveness, preflight or session_expired; any other kind writes nothing and returns 1.
# USEFUL_UNTIL (epoch seconds) is when the start stopped being useful, for the watchdog: its last
# answered handshake, or RESTART_BUDGET_STARTED_AT when the API never answered (H3), or the
# moment of its relogin trip (H4). It is used only when it is a plain
# whole number between this start (when known) and now; anything else means now, which can only
# make the life longer (fails open: a start is held only on positive evidence). Returns 0 when
# recorded.
restart_budget_record_end() {
  local kind="${1:-}" until="${2:-}" now
  case "${kind}" in
    requested | ibc | liveness | preflight | session_expired) ;;
    *) return 1 ;;
  esac
  now="$(restart_budget_now)"
  if ! [[ "${until}" =~ ^[1-9][0-9]{0,11}$ ]] || [ "${until}" -gt "${now}" ] \
    || { [[ "${RESTART_BUDGET_STARTED_AT:-}" =~ ^[1-9][0-9]{0,11}$ ]] && [ "${until}" -lt "${RESTART_BUDGET_STARTED_AT}" ]; }; then
    until="${now}"
  fi
  restart_budget_append "v1 end ${until} ${BOOT_ID:-unknown} ${kind}"
}
