#!/usr/bin/env bash
# Launch IBC (which launches IB Gateway) with its output captured to the shared log volume and
# classified into structured events. Sets IBC_PID (the ibcstart.sh process).
#
# ibcstart.sh contract (IBC 3.24): ibcstart <twsVersion> -g --tws-path --tws-settings-path
# --ibc-path --ibc-ini --on2fatimeout. Credentials come from the rendered config.ini, not the
# command line, so `ps` never shows them.
#
# IBC's output goes through rotating-append.sh (the size-capped writer of ibc/ibc.log, see
# LOG_MAX_BYTES and LOG_KEEP) and from there, line by line, into the classifier. The classifier
# gets TWOFA_MAX_PROMPTS as the operator set it and, apart from it, the internal
# BROKERSRE_FIRST_LOGIN_PROMPT_CAP, which carries the prompt cap the entrypoint computed for this
# start (EFFECTIVE_PROMPT_CAP from restart_budget_prompt_cap, empty when unset): the operator's
# cap when TWOFA_MAX_PROMPTS sets one (with TWOFA_MAX_PROMPTS=5 it carries 5, which the
# classifier ignores, as it keeps the operator's cap), else 3 within 24 h after an expiry with
# no requested stop since (the implicit cap, review Y3), else 0. The classifier applies it only
# while TWOFA_MAX_PROMPTS sets no cap and only until the start's first completed login (review
# F1). Always set here, so a value in the container's environment never reaches the classifier:
# it is not a setting.
start_ibc() {
  local -a classify=(env "BROKERSRE_FIRST_LOGIN_PROMPT_CAP=${EFFECTIVE_PROMPT_CAP:-}"
    "${BROKERSRE_LIB:-/usr/local/lib/brokersre}/classify-ibc-log.sh")
  mkdir -p "${LOG_DIR}/ibc"
  set_phase login
  log_event ibc info ibc_starting "IBC ${IBC_VERSION} starting IB Gateway ${IB_GATEWAY_VERSION} (${IB_GATEWAY_CHANNEL}, ${TRADING_MODE}); command server port ${IBC_COMMAND_SERVER_PORT}"
  "${IBC_PATH}/scripts/ibcstart.sh" "${IB_GATEWAY_VERSION}" -g \
    "--tws-path=${TWS_PATH}" \
    "--tws-settings-path=${TWS_SETTINGS_PATH}" \
    "--ibc-path=${IBC_PATH}" \
    "--ibc-ini=${RUN_DIR}/config.ini" \
    "--on2fatimeout=${TWOFA_TIMEOUT_ACTION}" \
    > >("${BROKERSRE_LIB:-/usr/local/lib/brokersre}/rotating-append.sh" "${LOG_DIR}/ibc/ibc.log" --passthrough | "${classify[@]}") 2>&1 &
  # shellcheck disable=SC2034  # read by entrypoint.sh after sourcing
  IBC_PID=$!
}
