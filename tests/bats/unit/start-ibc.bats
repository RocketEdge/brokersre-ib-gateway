#!/usr/bin/env bats
# Unit tests for start-ibc.sh: what the classifier of IBC's output is started with.
#
# Review Y3 (ADR 0020): a start after an expiry re-login runs the classifier with the effective
# second-factor prompt cap (EFFECTIVE_PROMPT_CAP, set by the entrypoint from the restart budget's
# record), while the container's own TWOFA_MAX_PROMPTS stays as the operator set it. A copy of the
# library replaces the classifier with a stand-in that records the value it was given, and IBC's
# start script with one that prints a line and ends.

setup() {
  : "${BROKERSRE_LIB:?set BROKERSRE_LIB to rootfs/usr/local/lib/brokersre}"
  WORK="$(mktemp -d)"
  export LOG_DIR="${WORK}/logs" RUN_DIR="${WORK}/run" IBC_PATH="${WORK}/ibc"
  mkdir -p "${LOG_DIR}/state" "${RUN_DIR}" "${IBC_PATH}/scripts" "${WORK}/lib"
  cp -R "${BROKERSRE_LIB}/." "${WORK}/lib/"
  printf '%s\n' '#!/usr/bin/env bash' \
    'printf "%s\n" "${TWOFA_MAX_PROMPTS-unset}" >"${LOG_DIR}/classifier-cap.tmp"' \
    'cat >/dev/null' \
    'mv "${LOG_DIR}/classifier-cap.tmp" "${LOG_DIR}/classifier-cap"' >"${WORK}/lib/classify-ibc-log.sh"
  printf '%s\n' '#!/bin/sh' 'echo "IBC: a line"' >"${IBC_PATH}/scripts/ibcstart.sh"
  chmod +x "${WORK}/lib/classify-ibc-log.sh" "${IBC_PATH}/scripts/ibcstart.sh"
  export BROKERSRE_LIB="${WORK}/lib" BOOT_ID=0123456789abcdef
  export IBC_VERSION=3.24.2 IB_GATEWAY_VERSION=10.50 IB_GATEWAY_CHANNEL=stable TRADING_MODE=paper
  export IBC_COMMAND_SERVER_PORT=7462 TWS_PATH="${WORK}/tws" TWS_SETTINGS_PATH="${WORK}/settings"
  export TWOFA_TIMEOUT_ACTION=restart
}

teardown() {
  rm -rf "${WORK}"
}

# classifier_cap: wait (at most 5 s) for the stand-in classifier to finish, then print what it
# was given as TWOFA_MAX_PROMPTS.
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

@test "the classifier runs with the effective prompt cap; the container's setting is unchanged" {
  run start_and_wait 'export TWOFA_MAX_PROMPTS=0; EFFECTIVE_PROMPT_CAP=3;'
  [ "${output}" = "0" ]
  [ "$(classifier_cap)" = "3" ]
}

@test "without an effective prompt cap the classifier gets the operator's TWOFA_MAX_PROMPTS" {
  run start_and_wait 'export TWOFA_MAX_PROMPTS=5;'
  [ "${output}" = "5" ]
  [ "$(classifier_cap)" = "5" ]
  rm -f "${LOG_DIR}/classifier-cap"
  run start_and_wait 'unset TWOFA_MAX_PROMPTS;'
  [ "$(classifier_cap)" = "unset" ]
}
