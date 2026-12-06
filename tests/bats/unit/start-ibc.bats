#!/usr/bin/env bats
# Unit tests for start-ibc.sh: what the classifier of IBC's output is started with.
#
# Review Y3 and F1 (ADR 0020): every start runs the classifier with the second-factor prompt cap
# the entrypoint computed for it (EFFECTIVE_PROMPT_CAP: the operator's cap when TWOFA_MAX_PROMPTS
# sets one, else the implicit 3 after an expired session, from the restart budget's record, else
# 0), handed over as the internal BROKERSRE_FIRST_LOGIN_PROMPT_CAP; the classifier applies it
# until the start's first completed login, and only when TWOFA_MAX_PROMPTS sets no cap. The
# container's own TWOFA_MAX_PROMPTS reaches the classifier as the operator set it. A copy of the library replaces the classifier with a stand-in that records what it was
# given, and IBC's start script with one that prints lines and ends; one test runs the real
# classifier behind start_ibc.

setup() {
  : "${BROKERSRE_LIB:?set BROKERSRE_LIB to rootfs/usr/local/lib/brokersre}"
  ORIGINAL_LIB="${BROKERSRE_LIB}"
  WORK="$(mktemp -d)"
  export LOG_DIR="${WORK}/logs" RUN_DIR="${WORK}/run" IBC_PATH="${WORK}/ibc"
  mkdir -p "${LOG_DIR}/state" "${RUN_DIR}" "${IBC_PATH}/scripts" "${WORK}/lib"
  cp -R "${BROKERSRE_LIB}/." "${WORK}/lib/"
  printf '%s\n' '#!/usr/bin/env bash' \
    'printf "%s|%s\n" "${TWOFA_MAX_PROMPTS-unset}" "${BROKERSRE_FIRST_LOGIN_PROMPT_CAP-unset}" >"${LOG_DIR}/classifier-cap.tmp"' \
    'cat >/dev/null' \
    'mv "${LOG_DIR}/classifier-cap.tmp" "${LOG_DIR}/classifier-cap"' >"${WORK}/lib/classify-ibc-log.sh"
  printf '%s\n' '#!/bin/sh' 'echo "IBC: a line"' >"${IBC_PATH}/scripts/ibcstart.sh"
  chmod +x "${WORK}/lib/classify-ibc-log.sh" "${IBC_PATH}/scripts/ibcstart.sh"
  export BROKERSRE_LIB="${WORK}/lib" BOOT_ID=0123456789abcdef
  export IBC_VERSION=3.24.2 IB_GATEWAY_VERSION=10.50 IB_GATEWAY_CHANNEL=stable TRADING_MODE=paper
  export IBC_COMMAND_SERVER_PORT=7462 TWS_PATH="${WORK}/tws" TWS_SETTINGS_PATH="${WORK}/settings"
  export TWOFA_TIMEOUT_ACTION=restart
  unset BROKERSRE_FIRST_LOGIN_PROMPT_CAP
}

teardown() {
  rm -rf "${WORK}"
}

# classifier_cap: wait (at most 5 s) for the stand-in classifier to finish, then print what it
# was given: TWOFA_MAX_PROMPTS|BROKERSRE_FIRST_LOGIN_PROMPT_CAP ("unset" for a missing one).
classifier_cap() {
  local i
  for ((i = 0; i < 50; i++)); do
    [ -e "${LOG_DIR}/classifier-cap" ] && break
    sleep 0.1
  done
  cat "${LOG_DIR}/classifier-cap"
}

# start_and_wait SETUP: source the library as the entrypoint does, run SETUP, start IBC, wait for
# its script and print the environment's TWOFA_MAX_PROMPTS afterwards.
start_and_wait() {
  bash -c "source '${BROKERSRE_LIB}/common.sh'; source '${BROKERSRE_LIB}/start-ibc.sh'; $1
    start_ibc >/dev/null; wait \"\${IBC_PID}\"; printf '%s' \"\${TWOFA_MAX_PROMPTS-unset}\""
}

@test "the classifier gets the operator's TWOFA_MAX_PROMPTS and, apart from it, the start's implicit cap" {
  run start_and_wait 'export TWOFA_MAX_PROMPTS=0; EFFECTIVE_PROMPT_CAP=3;'
  [ "${output}" = "0" ]
  [ "$(classifier_cap)" = "0|3" ]
}

@test "without an effective prompt cap the classifier gets no implicit cap, not even one from the environment" {
  run start_and_wait 'export TWOFA_MAX_PROMPTS=5;'
  [ "${output}" = "5" ]
  [ "$(classifier_cap)" = "5|" ]
  rm -f "${LOG_DIR}/classifier-cap"
  run start_and_wait 'unset TWOFA_MAX_PROMPTS; export BROKERSRE_FIRST_LOGIN_PROMPT_CAP=1;'
  [ "$(classifier_cap)" = "unset|" ]
}

# The re-review's probe 2 through the real chain: the start after an expiry (EFFECTIVE_PROMPT_CAP
# 3, TWOFA_MAX_PROMPTS unset) logs in after one prompt; a week later IBKR prompts four times. The
# implicit cap ended at the completed login, so nothing holds the start. A second-factor timeout
# line ends IBC's output and tells the test that the classifier has read everything.
@test "behind start_ibc the implicit cap of a start ends at its first completed login (probe 2)" {
  local prompt='IBC: Second Factor Authentication initiated' i
  cp "${ORIGINAL_LIB}/classify-ibc-log.sh" "${WORK}/lib/classify-ibc-log.sh"
  printf '%s\n' \
    "2026-12-06 07:20:00:000 ${prompt}" \
    '2026-12-06 07:20:30:000 IBC: Login has completed' \
    "2026-12-13 06:00:00:000 ${prompt}" \
    "2026-12-13 06:03:10:000 ${prompt}" \
    "2026-12-13 06:06:20:000 ${prompt}" \
    "2026-12-13 06:09:30:000 ${prompt}" \
    '2026-12-13 06:12:40:000 IBC: Re-login after second factor authentication timeout in 5 second' \
    >"${WORK}/ibc-output"
  printf '%s\n' '#!/bin/sh' "cat '${WORK}/ibc-output'" >"${IBC_PATH}/scripts/ibcstart.sh"
  export IBC_PATTERNS="${BATS_TEST_DIRNAME}/../../../rootfs/etc/brokersre/ibc-patterns.tsv"
  export IBC_KNOWN_WINDOWS="${BATS_TEST_DIRNAME}/../../../rootfs/etc/brokersre/known-windows.txt"
  export IBC_CMD=/bin/true
  run start_and_wait 'unset TWOFA_MAX_PROMPTS; EFFECTIVE_PROMPT_CAP=3;'
  for ((i = 0; i < 50; i++)); do
    grep -q '"event":"twofa_timeout"' "${LOG_DIR}/events/events.jsonl" 2>/dev/null && break
    sleep 0.1
  done
  run jq -r 'select(.event | test("^(twofa_initiated|login_completed|needs_human|twofa_timeout)$")) | .event' \
    "${LOG_DIR}/events/events.jsonl"
  [ "${output}" == $'twofa_initiated\nlogin_completed\ntwofa_initiated\ntwofa_initiated\ntwofa_initiated\ntwofa_initiated\ntwofa_timeout' ]
  [ "$(cat "${LOG_DIR}/state/phase")" != "needs-human" ]
}
